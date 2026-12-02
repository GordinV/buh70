'use strict';
const db = require('./../../libs/db');
//const config = require('./../../config/default.json');
const config = require('./../../config/narvalv.json');
const earved = require('./getEarvedFromFinBit');
const checkAsutus = require('./checkAsutusAvailability');
const sendFinBitReport = require('./sendFinBitReport');

const deps = {
    sendFinBitReport: sendFinBitReport
};

const DEFAULT_USER_ID = 2477;
const DEFAULT_REKV_ID = 63;
// flow сохраняется прежним: docs.get_arve_kinnitaja (отчет sendFinBitReport) ищет лог импорта именно по нему
const FLOW_NAME = earved.FLOW_NAME; // 'docs.sp_loe_earved'

/**
 * Express handler для роута POST /task/importEarved/
 * Разбор и сохранение счетов, ранее выкачанных агентом getEarved (лог flow = getEarved).
 * Частичный импорт: счета, контр-агентов которых нет в libs.asutus (список в changes лога getEarved,
 * его заполняет агент check_asutus), пропускаются и попадают в result.skipped; остальные импортируются.
 * Работает асинхронно: создает лог docs.sp_loe_earved, запускает импорт в фоне, сразу возвращает log_id.
 *
 * Параметры: user_id, rekv_id, log_id (необязательный: id лога getEarved; если не указан - последний за 24 часа).
 *
 * Пример: curl.exe -X POST http://localhost:3000/task/importEarved/ -H "Content-Type: application/json" -d "{\"user_id\":11770,\"rekv_id\":63,\"log_id\":8546659}"
 */
exports.main = async (req, res) => {
    const params = Object.assign({}, req.query, req.body, req.params);

    const userId = Number(params.user_id || params.userid_id || params.userId || DEFAULT_USER_ID);
    const rekvId = Number(params.rekv_id || params.rekvid || params.rekvId || DEFAULT_REKV_ID);
    const sourceLogParam = params.log_id || params.logId || null;

    let logId = null;

    try {
        // 1. Создаем запись в ou.logs о старте процесса (flow = docs.sp_loe_earved)
        const logResult = await earved.createLog(rekvId, userId, FLOW_NAME);
        if (logResult && logResult.data && logResult.data[0]) {
            logId = logResult.data[0].id;
        }

        if (!logId) {
            throw new Error('Лог-запись не создана (не удалось получить log_id)');
        }

        // 2. Фоновый импорт БЕЗ ожидания завершения
        runImportInBackground(logId, userId, sourceLogParam, rekvId);

        // 3. Сразу возвращаем log_id для отслеживания
        return res.status(200).send({
            status: 200,
            result: 1,
            log_id: logId,
            data: {
                action: 'importEarved',
                status: 'STARTED',
                log_id: logId,
                result: {
                    doc_id: logId,
                    error_code: 0,
                    error_message: null,
                    tulemused: 'STARTED'
                }
            },
            error_message: null
        });
    } catch (error) {
        console.error('Error starting importEarved task:', error);

        if (logId) {
            try {
                await earved.endLog(logId, 'failed', error.message);
            } catch (logErr) {
                console.error('Failed to update log on startup error:', logErr);
            }
        }

        return res.status(500).send({
            status: 500,
            result: 0,
            log_id: logId,
            data: null,
            error_message: `Start import failed: ${error.message}`
        });
    }
};

/**
 * Ошибки, которые не лечатся повторным запуском (нет прав, неверные входные данные)
 */
function isNonRetryableError(error) {
    const msg = error && error.message ? String(error.message) : '';
    return msg.indexOf('Puudub õigused') !== -1;
}

/**
 * Определяет получателей уведомлений по массиву счетов с ошибками импорта (result.errors от docs.sp_loe_earved).
 * Приоритет получателя для каждого счета:
 *  1) акцептант из BPM FinBit (raamatupidaja / bpm_candidates) в ou.userid (status < 3, валидный email,
 *     без адресов-заглушек BLOCKED_EMAILS, нормализация эстонской диакритики ŠŽÕÄÖÜ -> SZOAOU,
 *     приоритет прямого порядка "Имя Фамилия", затем "Фамилия Имя" из 2 слов, затем rekvid счета);
 *  2) резерв — email учреждения счета из ou.rekv.properties->>'email'.
 * Заодно подтягивает наименование поставщика (libs.asutus, staatus < 3) и наименование учреждения (ou.rekv).
 * @param {Array} errors
 * @param {number|null} defaultRekvId
 * @returns {Promise<{groups: Array, unassigned: Array}>}
 */
async function resolveImportErrorRecipients(errors, defaultRekvId) {
    const errList = Array.isArray(errors) ? errors : [];
    if (!errList.length) {
        return {groups: [], unassigned: []};
    }

    const blockedEmails = (deps.sendFinBitReport && Array.isArray(deps.sendFinBitReport.BLOCKED_EMAILS))
        ? deps.sendFinBitReport.BLOCKED_EMAILS
        : ['vigane@narva.ee'];
    const isBlocked = (deps.sendFinBitReport && typeof deps.sendFinBitReport.isBlockedEmail === 'function')
        ? deps.sendFinBitReport.isBlockedEmail
        : function (e) {
            return !!e && blockedEmails.indexOf(String(e).trim().toLowerCase()) !== -1;
        };

    const queryItems = errList.map(function (item, idx) {
        const candidates = [];
        const seen = {};
        const addCandidate = function (val) {
            const clean = (val !== undefined && val !== null) ? String(val).trim() : '';
            if (!clean) return;
            const key = clean.toUpperCase();
            if (!seen[key]) {
                seen[key] = true;
                candidates.push(clean);
            }
        };

        if (item) {
            addCandidate(item.raamatupidaja);
            if (Array.isArray(item.bpm_candidates)) {
                item.bpm_candidates.forEach(addCandidate);
            }
        }

        const itemRekvId = (item && item.rekv_id)
            ? Number(item.rekv_id)
            : (defaultRekvId ? Number(defaultRekvId) : null);
        const asutusid = (item && item.asutusid !== undefined && item.asutusid !== null)
            ? String(item.asutusid).trim()
            : '';

        return {
            idx: idx,
            rekv_id: itemRekvId || null,
            asutusid: asutusid,
            candidates: candidates
        };
    });

    const norm = function (expr) {
        return "regexp_replace(translate(upper(btrim(" + expr + ")), 'ŠŽÕÄÖÜšžõäöü', 'SZOAOUSZOAOU'), '\\s+', ' ', 'g')";
    };

    const sql = 'WITH items AS (' +
        'SELECT x.idx, x.rekv_id, nullif(btrim(x.asutusid), \'\') AS regkood, ' +
        'CASE WHEN jsonb_typeof(x.candidates) = \'array\' THEN x.candidates ELSE \'[]\'::jsonb END AS candidates ' +
        'FROM jsonb_to_recordset($1::jsonb) AS x(idx integer, rekv_id integer, asutusid text, candidates jsonb)' +
        ') ' +
        'SELECT ' +
        'i.idx, ' +
        'coalesce(matched_user.email, rekv_info.rekv_email) AS email, ' +
        'matched_user.matched_isik AS matched_isik, ' +
        'rekv_info.nimetus AS asutus_nimetus, ' +
        'supplier.nimetus AS hankija_nimetus ' +
        'FROM items i ' +
        'LEFT JOIN LATERAL (' +
        'SELECT nullif(btrim(r.nimetus), \'\') AS nimetus, ' +
        'CASE WHEN coalesce(btrim(r.properties ->> \'email\'), \'\') <> \'\' ' +
        'AND position(\'@\' in (r.properties ->> \'email\')) > 1 ' +
        'AND lower(btrim(r.properties ->> \'email\')) <> ALL ($2::text[]) ' +
        'THEN btrim(r.properties ->> \'email\') ELSE NULL END AS rekv_email ' +
        'FROM ou.rekv r WHERE r.id = i.rekv_id LIMIT 1' +
        ') rekv_info ON TRUE ' +
        'LEFT JOIN LATERAL (' +
        'SELECT nullif(btrim(a.nimetus), \'\') AS nimetus ' +
        'FROM libs.asutus a ' +
        'WHERE i.regkood IS NOT NULL AND btrim(a.regkood) = i.regkood AND a.staatus < 3 ' +
        'ORDER BY a.id DESC LIMIT 1' +
        ') supplier ON TRUE ' +
        'LEFT JOIN LATERAL (' +
        'SELECT btrim(u.properties ->> \'email\') AS email, c.isik AS matched_isik ' +
        'FROM jsonb_array_elements_text(i.candidates) WITH ORDINALITY AS c(isik, ord) ' +
        'INNER JOIN ou.userid u ON (' +
        norm('u.ametnik') + ' = ' + norm('c.isik') + ' ' +
        'OR (array_length(regexp_split_to_array(btrim(c.isik), \'\\s+\'), 1) = 2 AND ' +
        norm('u.ametnik') + ' = ' + norm("split_part(regexp_replace(btrim(c.isik), '\\s+', ' ', 'g'), ' ', 2) || ' ' || split_part(regexp_replace(btrim(c.isik), '\\s+', ' ', 'g'), ' ', 1)") + ')' +
        ') ' +
        'WHERE coalesce(btrim(c.isik), \'\') <> \'\' ' +
        'AND u.status < 3 ' +
        'AND coalesce(btrim(u.properties ->> \'email\'), \'\') <> \'\' ' +
        'AND position(\'@\' in (u.properties ->> \'email\')) > 1 ' +
        'AND lower(btrim(u.properties ->> \'email\')) <> ALL ($2::text[]) ' +
        'ORDER BY c.ord ASC, ' +
        '(CASE WHEN ' + norm('u.ametnik') + ' = ' + norm('c.isik') + ' THEN 1 ELSE 2 END) ASC, ' +
        '(CASE WHEN u.rekvid = i.rekv_id THEN 1 ELSE 2 END) ASC, ' +
        'u.id DESC ' +
        'LIMIT 1' +
        ') matched_user ON TRUE ' +
        'ORDER BY i.idx ASC';

    const res = await db.queryDb(sql, [JSON.stringify(queryItems), blockedEmails], null, null, null, null, config);
    const rowsByIdx = {};
    if (res && Array.isArray(res.data)) {
        res.data.forEach(function (row) {
            if (row && row.idx !== undefined && row.idx !== null) {
                rowsByIdx[Number(row.idx)] = row;
            }
        });
    }

    const groupsByEmail = {};
    const groupOrder = [];
    const unassigned = [];

    errList.forEach(function (errItem, idx) {
        const meta = rowsByIdx[idx] || {};
        const rawEmail = meta.email ? String(meta.email).trim() : '';
        const email = (rawEmail && rawEmail.indexOf('@') > 0 && !isBlocked(rawEmail)) ? rawEmail : '';
        const sellerCode = (errItem && errItem.asutusid !== undefined && errItem.asutusid !== null)
            ? String(errItem.asutusid).trim()
            : '';
        const sellerName = meta.hankija_nimetus ? String(meta.hankija_nimetus).trim() : '';
        const hankijaDisplay = (sellerName && sellerCode)
            ? (sellerName + ' (' + sellerCode + ')')
            : (sellerName || sellerCode || '-');
        const rekvIdVal = (errItem && errItem.rekv_id) ? Number(errItem.rekv_id) : (defaultRekvId ? Number(defaultRekvId) : null);
        const asutusDisplay = meta.asutus_nimetus
            ? String(meta.asutus_nimetus).trim()
            : (errItem && errItem.asutus ? String(errItem.asutus).trim() : (rekvIdVal ? ('rekv ' + rekvIdVal) : '-'));

        const formattedItem = {
            number: (errItem && errItem.number) ? String(errItem.number).trim() : '-',
            hankija: hankijaDisplay,
            asutus: asutusDisplay,
            rekv_id: rekvIdVal,
            raamatupidaja: meta.matched_isik || (errItem && errItem.raamatupidaja ? String(errItem.raamatupidaja).trim() : null),
            error: (errItem && errItem.error) ? String(errItem.error).trim() : 'Tundmatu viga'
        };

        if (!email) {
            unassigned.push(formattedItem);
            return;
        }

        const key = email.toLowerCase();
        if (!groupsByEmail[key]) {
            groupsByEmail[key] = {
                email: email,
                rekvId: rekvIdVal,
                raamatupidaja: formattedItem.raamatupidaja,
                items: []
            };
            groupOrder.push(key);
        }
        groupsByEmail[key].items.push(formattedItem);
    });

    const groups = groupOrder.map(function (k) {
        return groupsByEmail[k];
    });

    return {groups: groups, unassigned: unassigned};
}

/**
 * Форматирует текстовое и HTML письмо получателю со списком его счетов FinBit, не прошедших импорт (на эстонском языке)
 * @param {number|null} logId id лога docs.sp_loe_earved
 * @param {Array} items счета с ошибкой данного получателя
 * @returns {{subject: string, text: string, html: string}}
 */
function formatAgentImportErrorEmail(logId, items) {
    const list = Array.isArray(items) ? items : [];
    const escapeHtml = (deps.sendFinBitReport && typeof deps.sendFinBitReport.escapeHtml === 'function')
        ? deps.sendFinBitReport.escapeHtml
        : function (s) { return s ? String(s) : ''; };

    const subject = 'Teavitus: e-arvete impordi viga (' + list.length + ' tk)';
    const logLabel = logId ? (' (logi #' + logId + ')') : '';

    let text = 'Tere!\n\n';
    text += 'FinBit e-arvete automaatsel impordil ilmnes viga' + logLabel + '.\n';
    text += 'Järgmisi e-arveid ei õnnestunud süsteemi importida:\n\n';
    list.forEach(function (item, idx) {
        const nr = (item && item.number) ? item.number : '-';
        const hankija = (item && item.hankija) ? item.hankija : '-';
        const asutus = (item && item.asutus) ? item.asutus : '-';
        const errMsg = (item && item.error) ? item.error : 'Tundmatu viga';
        text += (idx + 1) + '. Arve nr: ' + nr + ' | Hankija: ' + hankija + ' | Asutus: ' + asutus + ' | Viga: ' + errMsg + '\n';
    });
    text += '\nPalun kontrollige arve konteeringut ja eelarve klassifikaatoreid.\n';
    text += '\nLugupidamisega,\nBuh70';

    const rowsHtml = list.map(function (item, idx) {
        const nr = escapeHtml((item && item.number) ? item.number : '-');
        const hankija = escapeHtml((item && item.hankija) ? item.hankija : '-');
        const asutus = escapeHtml((item && item.asutus) ? item.asutus : '-');
        const errMsg = escapeHtml((item && item.error) ? item.error : 'Tundmatu viga');
        return '<tr>' +
            '<td style="border: 1px solid #ddd; padding: 8px; text-align: center;">' + (idx + 1) + '</td>' +
            '<td style="border: 1px solid #ddd; padding: 8px;">' + nr + '</td>' +
            '<td style="border: 1px solid #ddd; padding: 8px;">' + hankija + '</td>' +
            '<td style="border: 1px solid #ddd; padding: 8px;">' + asutus + '</td>' +
            '<td style="border: 1px solid #ddd; padding: 8px; color: #b00020;">' + errMsg + '</td>' +
            '</tr>';
    }).join('\n');

    const html = '<!DOCTYPE html>\n<html>\n<head>\n<meta charset="utf-8">\n</head>\n' +
        '<body style="font-family: Arial, sans-serif; font-size: 14px; color: #333; line-height: 1.5;">\n' +
        '<p>Tere!</p>\n' +
        '<p>' + escapeHtml('FinBit e-arvete automaatsel impordil ilmnes viga' + logLabel + '. Järgmisi e-arveid ei õnnestunud süsteemi importida:') + '</p>\n' +
        '<table style="border-collapse: collapse; width: 100%; max-width: 800px; margin: 15px 0;">\n' +
        '<thead><tr style="background-color: #f2f4f8;">' +
        '<th style="border: 1px solid #ddd; padding: 8px; text-align: center; width: 40px;">#</th>' +
        '<th style="border: 1px solid #ddd; padding: 8px; text-align: left;">Arve number</th>' +
        '<th style="border: 1px solid #ddd; padding: 8px; text-align: left;">Hankija</th>' +
        '<th style="border: 1px solid #ddd; padding: 8px; text-align: left;">Asutus</th>' +
        '<th style="border: 1px solid #ddd; padding: 8px; text-align: left;">Viga</th>' +
        '</tr></thead>\n<tbody>\n' + rowsHtml + '\n</tbody>\n</table>\n' +
        '<p>Palun kontrollige arve konteeringut ja eelarve klassifikaatoreid.</p>\n' +
        '<p style="margin-top: 20px; color: #555;">Lugupidamisega,<br><strong>Buh70</strong></p>\n' +
        '</body>\n</html>';

    return {subject: subject, text: text, html: html};
}

/**
 * Получает SMTP-конфигурацию строго из карточки ou.userid (сначала пользователь, затем робот учреждения).
 * Переменные окружения (.env) и зашитые пароли не используются.
 */
async function getImportSmtpConfig(userId, rekvId) {
    const mailer = deps.sendFinBitReport;
    if (mailer && typeof mailer.getUserMailAccount === 'function') {
        try {
            const acc = await mailer.getUserMailAccount(userId);
            if (acc && acc.smtp) {
                return acc.smtp;
            }
        } catch (userAccErr) {
            console.warn('[importEarved] User SMTP account unavailable for userId ' + userId + ': ' + (userAccErr.message || userAccErr));
        }
    }
    if (mailer && typeof mailer.getRobotSmtpConfig === 'function') {
        return await mailer.getRobotSmtpConfig(rekvId);
    }
    throw new Error('smtp_config_not_found');
}

/**
 * Рассылает персональные уведомления об ошибках импорта пользователям, акцептовавшим соответствующие счета в FinBit
 * (резерв — email учреждения). Сбой SMTP или отсутствие адреса фиксируется в возвращаемом массиве и не роняет импорт.
 * @param {number|null} logId
 * @param {number} userId
 * @param {number} rekvId
 * @param {Array} errors
 * @returns {Promise<Array>} массив результатов отправки для сохранения в result.error_notifications
 */
async function notifyImportErrors(logId, userId, rekvId, errors) {
    const errList = Array.isArray(errors) ? errors : [];
    if (!errList.length) {
        return [];
    }

    const resolved = await resolveImportErrorRecipients(errList, rekvId || DEFAULT_REKV_ID);
    const notifications = [];

    if (resolved.unassigned.length > 0) {
        const missingNums = resolved.unassigned.map(function (it) { return it.number; });
        console.warn('[importEarved] Cannot send error mail for invoices (' + missingNums.join(', ') + '): recipient email not found');
        notifications.push({
            email: null,
            invoicesCount: resolved.unassigned.length,
            numbers: missingNums,
            success: false,
            error: 'Recipient email is missing'
        });
    }

    if (!resolved.groups.length) {
        return notifications;
    }

    let cachedSmtpConfig = null;
    for (let i = 0; i < resolved.groups.length; i++) {
        const group = resolved.groups[i];
        const numbers = group.items.map(function (it) { return it.number; });
        try {
            if (!cachedSmtpConfig) {
                cachedSmtpConfig = await getImportSmtpConfig(userId, group.rekvId || rekvId || DEFAULT_REKV_ID);
            }
            const mail = formatAgentImportErrorEmail(logId, group.items);
            const info = await deps.sendFinBitReport.sendHtmlEmail(
                group.email,
                mail.subject,
                mail.text,
                mail.html,
                cachedSmtpConfig
            );
            notifications.push({
                email: group.email,
                raamatupidaja: group.raamatupidaja || null,
                invoicesCount: group.items.length,
                numbers: numbers,
                success: true,
                messageId: (info && info.messageId) ? info.messageId : null,
                response: (info && info.response) ? info.response : '250 OK'
            });
        } catch (mailErr) {
            const errMsg = (mailErr && mailErr.message) ? mailErr.message : String(mailErr);
            console.error('[importEarved] Failed to send import error notification to ' + group.email + ':', errMsg);
            notifications.push({
                email: group.email,
                raamatupidaja: group.raamatupidaja || null,
                invoicesCount: group.items.length,
                numbers: numbers,
                success: false,
                error: errMsg
            });
        }
    }

    return notifications;
}

/**
 * Фоновая функция: выполняет импорт, рассылает уведомления по счетам с ошибками и фиксирует результат в ou.logs
 */
async function runImportInBackground(logId, userId, sourceLogParam, rekvId) {
    const effectiveRekvId = rekvId || DEFAULT_REKV_ID;
    try {
        console.log(`[importEarved] Background import started. log_id: ${logId}, userId: ${userId}`);
        const importResult = await importEarved(userId, sourceLogParam);
        console.log(`[importEarved] Background import finished. log_id: ${logId}`, importResult);

        const totalImported = Number(importResult.totalImported) || 0;
        const totalFailed = Number(importResult.totalFailed) || 0;

        if (totalFailed > 0 && Array.isArray(importResult.errors) && importResult.errors.length > 0) {
            try {
                importResult.error_notifications = await notifyImportErrors(
                    logId,
                    userId,
                    effectiveRekvId,
                    importResult.errors
                );
            } catch (notifyErr) {
                const notifyMsg = (notifyErr && notifyErr.message) ? notifyErr.message : String(notifyErr);
                console.error(`[importEarved] Failed to process error notifications for log_id: ${logId}:`, notifyMsg);
                importResult.error_notifications = [{
                    email: null,
                    invoicesCount: importResult.errors.length,
                    numbers: importResult.errors.map(function (e) { return e && e.number ? String(e.number) : '-'; }),
                    success: false,
                    error: notifyMsg
                }];
            }
        }

        if (totalImported === 0 && totalFailed > 0) {
            // ни один счет не импортирован, все с ошибкой: повтор с теми же данными ничего не изменит
            const failedMsg = `Ühtegi arvet ei imporditud, vigu: ${totalFailed}`;
            await earved.endLog(logId, 'failed', failedMsg, importResult, {retryable: false});
        } else {
            // частичный успех (часть счетов с ошибкой) - success, ошибки перечислены в result.errors
            await earved.endLog(logId, 'success', null, importResult);
        }
    } catch (error) {
        console.error(`[importEarved] Background import failed. log_id: ${logId}`, error);

        try {
            // права и ошибки справочников повтором не лечатся; недоступность БД и т.п. - временная ошибка
            const retryable = !isNonRetryableError(error);
            await earved.endLog(logId, 'failed', error.message, null, {retryable: retryable});
        } catch (logErr) {
            console.error(`[importEarved] Failed to update error log for log_id: ${logId}`, logErr);
        }
    }
}

/**
 * Читает массив счетов (propertis.arved) и список отсутствующих контр-агентов (changes) из лога getEarved
 */
async function readSourceLog(sourceLogId) {
    const sql = `select propertis -> 'arved' as arved, changes
                 from ou.logs
                 where id = $1`;
    const r = await db.queryDb(sql, [sourceLogId], null, null, null, null, config);
    const row = r && Array.isArray(r.data) && r.data[0] ? r.data[0] : null;
    return {
        batches: row && Array.isArray(row.arved) ? row.arved : [],
        changes: row && Array.isArray(row.changes) ? row.changes : []
    };
}

/**
 * Делит счета каждого батча на импортируемые и пропущенные (контр-агента нет в libs.asutus).
 * @returns {{batches: Array, skipped: Array, totalFetched: number}}
 */
function splitByMissingAsutus(sourceBatches, missingSet) {
    const batches = [];
    const skipped = [];
    let totalFetched = 0;

    sourceBatches.forEach(function (b) {
        const invoices = Array.isArray(b.arved) ? b.arved : [];
        const importable = [];

        invoices.forEach(function (inv) {
            totalFetched++;
            const data = inv && inv.data ? inv.data : (inv || {});
            const regkood = data.asutusid !== undefined && data.asutusid !== null ? String(data.asutusid).trim() : '';
            if (regkood !== '' && missingSet[regkood]) {
                skipped.push({
                    number: data.number !== undefined && data.number !== null ? String(data.number).trim() : '',
                    asutusid: regkood,
                    rekvId: b.rekvId
                });
            } else {
                importable.push(inv);
            }
        });

        if (importable.length > 0) {
            batches.push({rekvId: b.rekvId, userId: b.userId, json: importable});
        }
    });

    return {batches: batches, skipped: skipped, totalFetched: totalFetched};
}

/**
 * Частичный импорт счетов из лога getEarved
 * @returns {Promise<Object>} результат в формате loeEarved + totalSkipped, skipped, missing, source_log_id
 */
async function importEarved(userId, sourceLogParam) {
    const sourceLogId = await checkAsutus.findSourceLogId(sourceLogParam);

    if (!sourceLogId) {
        // штатная ситуация: за период не было получения счетов из FinBit
        return {
            error_code: 0,
            result: 0,
            totalFetched: 0,
            totalImported: 0,
            totalFailed: 0,
            totalSkipped: 0,
            imported: [],
            errors: [],
            skipped: [],
            missing: [],
            invoiceNumbers: [],
            batches: [],
            source_log_id: null,
            error_message: 'Arveid ei leitud (getEarved logi puudub)'
        };
    }

    const source = await readSourceLog(sourceLogId);

    // рег.коды контр-агентов, которых нет в базе (заполняет check_asutus -> libs.check_asutus_availibility)
    const missingSet = {};
    const missing = [];
    source.changes.forEach(function (c) {
        const regkood = c && c.puuduvad_asutused ? String(c.puuduvad_asutused).trim() : '';
        if (regkood !== '' && !missingSet[regkood]) {
            missingSet[regkood] = true;
            missing.push(regkood);
        }
    });

    const split = splitByMissingAsutus(source.batches, missingSet);

    let base;
    if (split.batches.length > 0) {
        base = await earved.loeEarved(userId, split.batches);
    } else {
        base = {
            error_code: 0,
            result: 0,
            totalFetched: split.totalFetched,
            totalImported: 0,
            totalFailed: 0,
            imported: [],
            errors: [],
            invoiceNumbers: [],
            error_message: `Imporditud 0 arvet (leitud: ${split.totalFetched})`,
            batches: [],
            data: []
        };
    }

    const skippedNote = split.skipped.length > 0
        ? ` Vahele jäetud ${split.skipped.length} arvet (puuduvad asutused: ${missing.join(', ')}).`
        : '';

    return Object.assign({}, base, {
        // totalFetched - все счета из лога getEarved (включая пропущенные)
        totalFetched: split.totalFetched,
        totalSkipped: split.skipped.length,
        skipped: split.skipped,
        missing: missing,
        source_log_id: sourceLogId,
        error_message: `${base.error_message || ''}${skippedNote}`.trim()
    });
}

exports.importEarved = importEarved;
exports.splitByMissingAsutus = splitByMissingAsutus;
exports.readSourceLog = readSourceLog;
exports.runImportInBackground = runImportInBackground;
exports.resolveImportErrorRecipients = resolveImportErrorRecipients;
exports.formatAgentImportErrorEmail = formatAgentImportErrorEmail;
exports.notifyImportErrors = notifyImportErrors;
exports.isNonRetryableError = isNonRetryableError;
exports.FLOW_NAME = FLOW_NAME;
exports.deps = deps;
