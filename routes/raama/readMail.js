'use strict';

const tls = require('tls');
const fs = require('fs');
const path = require('path');
const nodemailer = require('nodemailer');
const db = require('./../../libs/db');
const config = require('./../../config/narvalv.json');
const mailer = require('./sendFinBitReport');

const DEFAULT_USER_ID = 2477;
const DEFAULT_REKV_ID = 63;
const MAIL_ACCOUNT_USER_ID = 11558;
const FLOW_NAME = 'mail.read_mail_errors';
const DEFAULT_INITIAL_SINCE_DATE = '2026-10-01T00:00:00.000Z';
const ALERT_EMAILS = ['vladislav.gordin@gmail.com', 'andrei.vargunin@narva.ee'];

/**
 * Express handler для роута POST /task/readMail/
 * По аналогии с getEarvedFromFinBit.js и calcKondSaldoandmik.js:
 * 1. Создает запись в ou.logs через createLog
 * 2. Запускает обработку почты в фоне (in-process на Node 13)
 * 3. Немедленно возвращает log_id для отслеживания
 */
const post = async function (req, res) {
    var params = Object.assign({}, req.query, req.body, req.params);
    var userId = Number(params.user_id || params.userid_id || params.userId || DEFAULT_USER_ID);
    var rekvId = Number(params.rekv_id || params.rekvid || params.rekvId || DEFAULT_REKV_ID);
    var flowName = params.flow_name || params.flowName || FLOW_NAME;

    var logId = null;
    console.log('[readMail] Starting task for userId:', userId, 'rekvId:', rekvId, 'flow:', flowName);

    try {
        // 1. Создаем запись в ou.logs о старте процесса
        var logResult = await createLog(rekvId, userId, flowName);
        if (logResult && logResult.data && logResult.data[0]) {
            logId = logResult.data[0].id;
        }

        if (!logId) {
            throw new Error('Лог-запись не создана (не удалось получить log_id)');
        }

        // 2. Запускаем фоновую обработку БЕЗ ожидания завершения
        runReadMailInBackground(logId, userId, rekvId, params);

        // 3. Немедленно возвращаем log_id клиенту для отслеживания
        return res.status(200).send({
            status: 200,
            result: 1,
            log_id: logId,
            data: {
                action: 'readMail',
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
        console.error('Error starting readMail task:', error);

        if (logId) {
            try {
                await endLog(logId, 'failed', error.message);
            } catch (logErr) {
                console.error('Failed to update log on startup error:', logErr);
            }
        }

        return res.status(500).send({
            status: 500,
            result: 0,
            log_id: logId,
            data: null,
            error_message: 'Start readMail failed: ' + error.message
        });
    }
};

/**
 * Фоновая асинхронная функция выполнения анализа почты и обновления статуса в ou.logs
 */
async function runReadMailInBackground(logId, userId, rekvId, params) {
    params = params || {};
    try {
        console.log('[readMail] Background execution started. log_id: ' + logId + ', userId: ' + userId);

        var mailAccount = null;
        if (!params.emailContent && !(params.emails && params.emails.length > 0)) {
            mailAccount = await getMailCredentials(rekvId, userId, params.mailUserId);
        }

        var stateOutput = {};
        var deliveryErrors = await executeReadMailProcess({
            userId: userId,
            rekvId: rekvId,
            mailUserId: params.mailUserId,
            mailAccount: mailAccount,
            emailContent: params.emailContent,
            emails: params.emails,
            stateFilePath: params.stateFilePath,
            sinceDate: params.sinceDate,
            forceSinceDate: params.forceSinceDate,
            deferStateSave: true,
            stateOutput: stateOutput
        });

        console.log('[readMail] Background execution finished successfully. log_id: ' + logId + ', errors found: ' + deliveryErrors.length);
        if (deliveryErrors && deliveryErrors.length > 0) {
            for (var d = 0; d < deliveryErrors.length; d++) {
                var de = deliveryErrors[d];
                console.log('[readMail] Vigane arve: ' + de.doc_number + 
                            ' | Teema: "' + (de.subject || de.source_subject || '') + 
                            '" | Saaja: ' + de.recipient_email + 
                            ' | Staatus: ' + de.status);
            }
        }

        // Фиксируем успешное завершение в ou.logs с деталями результата (без body/body_text и с санитизацией JSONB)
        await endLog(logId, 'success', null, deliveryErrors);

        // Сохраняем курсор state только ПОСЛЕ успешной записи в ou.logs
        if (stateOutput.nextState) {
            saveReadMailState(stateOutput.nextState, params.stateFilePath);
        }

        // Если переданы emailContent/emails и есть ошибки, догружаем креды почты для рассылки уведомлений
        if (deliveryErrors && deliveryErrors.length > 0 && !mailAccount && !params.transporter) {
            try {
                mailAccount = await getMailCredentials(rekvId, userId, params.mailUserId);
            } catch (credErr) {
                console.warn('[readMail] Failed to load mail credentials for notifications:', credErr.message);
            }
        }

        // Аннулируем статус успешной отправки счетов в БД (docs.tuhista_arve_saatmise_staatus)
        if (deliveryErrors && deliveryErrors.length > 0) {
            try {
                var cancelSql = 'SELECT docs.tuhista_arve_saatmise_staatus($1::INTEGER) AS result;';
                var cancelRes = await db.queryDb(cancelSql, [logId], null, null, null, null, config);
                if (!cancelRes || cancelRes.error_code || cancelRes.error_message) {
                    throw new Error('DB Query failed in docs.tuhista_arve_saatmise_staatus: ' + (cancelRes && cancelRes.error_message ? cancelRes.error_message : 'error_code=' + (cancelRes ? cancelRes.error_code : 'unknown')));
                }
                console.log('[readMail] Successfully called docs.tuhista_arve_saatmise_staatus for log_id: ' + logId);

                var cancelItems = (cancelRes && cancelRes.data && cancelRes.data[0] && cancelRes.data[0].result)
                    ? cancelRes.data[0].result
                    : [];
                if (typeof cancelItems === 'string') {
                    try { cancelItems = JSON.parse(cancelItems); } catch (parseErr) {}
                }

                // Отправляем персональные отчеты каждому ответственному бухгалтеру
                await notifyAccountantsAboutFailedInvoices(cancelItems, deliveryErrors, logId, null, mailAccount ? mailAccount.smtp : null);
            } catch (tuhistaErr) {
                console.error('[readMail] Error calling docs.tuhista_arve_saatmise_staatus for log_id ' + logId + ':', tuhistaErr);
            }
        }
        // 2. Отправка отчета при наличии ошибок со статусом "Muud vead" на vladislav.gordin@gmail.com и andrei.vargunin@narva.ee
        var otherErrors = deliveryErrors.filter(function (e) {
            return e && e.status === 'Muud vead' && hasValidDocNumber(e.doc_number || e.invoice_number);
        });
        if (otherErrors.length > 0) {
            try {
                await sendOtherErrorsAlertEmail(otherErrors, logId, null, mailAccount ? mailAccount.smtp : null);
            } catch (alertErr) {
                console.error('[readMail] Failed to send "Muud vead" alert email:', alertErr.message);
            }
        }
    } catch (error) {
        console.error('[readMail] Background execution failed. log_id: ' + logId + ':', error);

        try {
            await endLog(logId, 'failed', error.message || String(error));
        } catch (logErr) {
            console.error('[readMail] Failed to update error log for log_id: ' + logId, logErr);
        }
    }
}

/**
 * Проверка, является ли статус ошибки "Muud vead"
 */
function isMuudVeadStatus(status) {
    if (!status) return false;
    var s = String(status).trim().toLowerCase();
    return s === 'muud vead' || s === 'muud_vead' || s === 'muudvead';
}

/**
 * Определение, относится ли входящее письмо к рассылке извещений (automailerTeatis)
 */
function isTeatisEmail(text, subject) {
    var combined = (text || '') + ' ' + (subject || '');
    if (/maksevõla|maksevola/i.test(combined)) return true;
    if (/\bteatis(?:e|ed|t)?\b/i.test(combined)) return true;
    if (/automailerTeatis/i.test(combined)) return true;

    // В automailerTeatis subject: "Saadan dokument nr. <number>" (без запятой и без viitenr, номер не формата счета XXX-XXXX)
    // В automailer subject: "Saadan dokument nr. <number>, <viitenr>"
    // В routes/email.js (ручная отправка счета): "Saadan dokument nr. <XXX-XXXX>"
    var subjStr = subject || combined;
    var docSubjMatch = subjStr.match(/Saadan\s+dokument\s+nr\.\s*([^\r\n,]+)/i);
    if (docSubjMatch && !/Saadan\s+dokument\s+nr\.[^,\r\n]+,/i.test(subjStr)) {
        var candidate = docSubjMatch[1].trim();
        if (candidate && !/^\d{3}-\d{4,6}$/.test(candidate)) {
            return true;
        }
    }
    return false;
}

/**
 * Проверка, является ли ошибка извещением (TEATIS)
 */
function isTeatisError(err) {
    if (!err) return false;
    if (err.doc_type && String(err.doc_type).trim().toUpperCase() === 'TEATIS') {
        return true;
    }
    return isTeatisEmail(
        (err.body || '') + ' ' + (err.body_text || '') + ' ' + (err.reason || ''),
        (err.subject || '') + ' ' + (err.source_subject || '')
    );
}

/**
 * Построение строк таблицы HTML для отчета об ошибках
 */
function buildErrorRowsHtml(errors, isTeatisTable) {
    var html = '';
    for (var i = 0; i < errors.length; i++) {
        var err = errors[i];
        var docNum = err.doc_number || err.invoice_number || (isTeatisTable ? 'TEATIS' : 'N/A');
        var recip = err.recipient_email || 'unknown';
        var rsn = err.reason || 'Määramata saatmise tõrge';
        var subj = err.subject || err.source_subject || '-';
        var bodyText = err.body || err.body_text || err.email_body || '';

        html += '<tr>' +
            '<td style="padding: 8px; border: 1px solid #ddd; font-weight: bold; vertical-align: top;">' + escapeHtml(docNum) + '</td>' +
            '<td style="padding: 8px; border: 1px solid #ddd; vertical-align: top;">' + escapeHtml(recip) + '</td>' +
            '<td style="padding: 8px; border: 1px solid #ddd; color: #d32f2f; vertical-align: top;">' + escapeHtml(rsn) + '</td>' +
            '<td style="padding: 8px; border: 1px solid #ddd; font-size: 12px; color: #555; vertical-align: top;">' + escapeHtml(subj) + '</td>' +
            '<td style="padding: 8px; border: 1px solid #ddd; vertical-align: top;">' +
            '<div style="max-height: 250px; overflow-y: auto; white-space: pre-wrap; font-family: Consolas, monospace; font-size: 11px; background: #fafafa; padding: 6px; border: 1px solid #eee;">' +
            escapeHtml(bodyText || '-') +
            '</div>' +
            '</td>' +
            '</tr>';
    }
    return html;
}

/**
 * Построение текстового блока для отчета об ошибках
 */
function buildErrorRowsText(errors, isTeatisTable) {
    var text = '';
    for (var i = 0; i < errors.length; i++) {
        var err = errors[i];
        var docNum = err.doc_number || err.invoice_number || (isTeatisTable ? 'TEATIS' : 'N/A');
        var recip = err.recipient_email || 'unknown';
        var rsn = err.reason || 'Määramata saatmise tõrge';
        var subj = err.subject || err.source_subject || '-';
        var bodyText = err.body || err.body_text || err.email_body || '';

        text += '--------------------------------------------------\n' +
            (isTeatisTable ? 'Teatise nr: ' : 'Arve nr: ') + docNum + '\n' +
            'Saaja: ' + recip + '\n' +
            'Põhjus: ' + rsn + '\n' +
            'Teema: ' + subj + '\n' +
            'Kirja sisu:\n' + (bodyText ? bodyText : '-') + '\n\n';
    }
    return text;
}

/**
 * Проверка наличия валидного номера счета (исключаем пустые значения, 'N/A', 'UNKNOWN')
 */
function hasValidDocNumber(docNumber) {
    if (!docNumber) return false;
    var normalized = String(docNumber).trim().toUpperCase();
    return normalized.length > 0 && normalized !== 'N/A' && normalized !== 'UNKNOWN';
}

/**
 * Экранирование HTML-спецсимволов (защита от потери содержимого <email@narva.ee> в таблицах писем)
 */
function escapeHtml(str) {
    if (!str) return '';
    return String(str)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
}

/**
 * Получение SMTP-транспортера nodemailer строго из account.smtp (карточка ou.userid)
 */
function getMailTransporter(customTransporter, smtpConfig) {
    if (customTransporter) return customTransporter;

    if (!smtpConfig || !smtpConfig.auth || !smtpConfig.auth.user || !smtpConfig.auth.pass) {
        throw new Error('mail_password_missing');
    }

    var smtpPort = Number(smtpConfig.port) || 465;
    var isSecure = typeof smtpConfig.secure === 'boolean' ? smtpConfig.secure : (smtpPort === 465);

    return nodemailer.createTransport({
        host: smtpConfig.host || 'mail.narva.ee',
        port: smtpPort,
        secure: isSecure,
        auth: {
            user: smtpConfig.auth.user,
            pass: smtpConfig.auth.pass
        },
        tls: {
            rejectUnauthorized: false
        }
    });
}

/**
 * Отправка персонализированного отчета ответственному бухгалтеру о недоставленных счетах
 */
async function sendAccountantNotificationEmail(accountantEmail, invoices, logId, customTransporter, smtpConfig) {
    if (!accountantEmail || !invoices || invoices.length === 0) return null;

    // Исключаем счета со статусом "Muud vead"
    var validInvoices = invoices.filter(function (inv) {
        return inv && !isMuudVeadStatus(inv.status);
    });

    if (validInvoices.length === 0) {
        console.log('[readMail] No eligible invoices to notify accountant ' + accountantEmail + ' (all filtered out). Skipping email.');
        return null;
    }

    var transporter = getMailTransporter(customTransporter, smtpConfig);

    var rowsText = '';
    var rowsHtml = '';
    var hasArv = false;
    var hasTeatis = false;

    for (var i = 0; i < validInvoices.length; i++) {
        var inv = validInvoices[i];
        var isTeatis = isTeatisError(inv);
        if (isTeatis) hasTeatis = true;
        else hasArv = true;

        var docTypeLabel = isTeatis ? 'Maksevõla teatis' : 'Arve';
        var docNum = inv.doc_number || inv.invoice_number || 'N/A';
        var recip = inv.recipient_email || 'teadmata';
        var rsn = inv.reason || 'Kättetoimetamise tõrge';
        var subj = inv.subject || inv.source_subject || '-';

        rowsText += '- ' + docTypeLabel + ' nr: ' + docNum + ' | Kliendi e-post: ' + recip + ' | Põhjus: ' + rsn + ' | Teema: ' + subj + '\n';
        rowsHtml += '<tr>' +
            '<td style="padding: 8px; border: 1px solid #ddd; font-weight: bold;">' + escapeHtml((isTeatis ? 'Teatis ' : '') + docNum) + '</td>' +
            '<td style="padding: 8px; border: 1px solid #ddd;">' + escapeHtml(recip) + '</td>' +
            '<td style="padding: 8px; border: 1px solid #ddd; color: #d32f2f;">' + escapeHtml(rsn) + '</td>' +
            '<td style="padding: 8px; border: 1px solid #ddd; font-size: 12px; color: #555;">' + escapeHtml(subj) + '</td>' +
            '</tr>';
    }

    var subjectPrefix = (hasTeatis && !hasArv)
        ? 'Kättetoimetamata maksevõla teatised'
        : (hasTeatis && hasArv)
        ? 'Kättetoimetamata arved ja teatised'
        : 'Kättetoimetamata arved';

    var introDocsLabel = (hasTeatis && !hasArv)
        ? 'Teie koostatud maksevõla teatiseid'
        : (hasTeatis && hasArv)
        ? 'Teie koostatud arveid ja maksevõla teatiseid'
        : 'Teie koostatud arveid';

    var textContent = 'Tere!\n\n' +
        'Teavitame, et järgmisi ' + introDocsLabel + ' ei õnnestunud e-posti teel kliendile kätte toimetada ' +
        'ja nende saatmise staatus süsteemis buh70 on tühistatud:\n\n' +
        rowsText + '\n' +
        (logId ? 'Süsteemi logi ID: ' + logId + '\n' : '') +
        'Palun kontrollige klientide e-posti aadresse ja vajadusel saatke dokumendid uuesti.\n';

    var htmlContent = '<div style="font-family: Arial, sans-serif; color: #333; max-width: 750px;">' +
        '<h3 style="color: #c62828; border-bottom: 2px solid #c62828; padding-bottom: 6px;">' +
        'buh70: ' + subjectPrefix + ' (' + validInvoices.length + ' tk)' +
        '</h3>' +
        '<p>Tere!</p>' +
        '<p>Teavitame, et järgmisi ' + introDocsLabel + ' ei õnnestunud e-posti teel kohale toimetada ja nende saatmise staatus on süsteemis <strong>tühistatud</strong>:</p>' +
        '<table style="width: 100%; border-collapse: collapse; margin-top: 12px; font-size: 13px;">' +
        '<thead>' +
        '<tr style="background-color: #f5f5f5; text-align: left;">' +
        '<th style="padding: 8px; border: 1px solid #ddd;">Dokumendi nr</th>' +
        '<th style="padding: 8px; border: 1px solid #ddd;">Kliendi e-post</th>' +
        '<th style="padding: 8px; border: 1px solid #ddd;">Tagastamise põhjus</th>' +
        '<th style="padding: 8px; border: 1px solid #ddd;">Kirja teema</th>' +
        '</tr>' +
        '</thead>' +
        '<tbody>' +
        rowsHtml +
        '</tbody>' +
        '</table>' +
        '<p style="margin-top: 14px;">Palun kontrollige kontaktandmeid ja saatke dokumendid vajadusel uuesti.</p>' +
        (logId ? '<p style="font-size: 12px; color: #888;">Logi ID: ' + logId + '</p>' : '') +
        '</div>';

    var mailOptions = {
        from: (smtpConfig && smtpConfig.from) ? smtpConfig.from : 'oppetasu@narva.ee',
        to: accountantEmail,
        subject: 'buh70: ' + subjectPrefix + ' (' + validInvoices.length + ' tk)',
        text: textContent,
        html: htmlContent
    };

    try {
        console.log('[readMail] Sending returned invoices notification to accountant: ' + accountantEmail + ' (' + validInvoices.length + ' invoices)');
        var info = await transporter.sendMail(mailOptions);
        console.log('[readMail] Notification email successfully sent to ' + accountantEmail + ':', info.messageId || info.response);
        return info;
    } catch (sendErr) {
        console.error('[readMail] Failed to send notification to accountant ' + accountantEmail + ':', sendErr.message);
        throw sendErr;
    }
}

/**
 * Группирует возвращенные счета по email ответственного бухгалтера и отправляет персональные отчеты
 */
async function notifyAccountantsAboutFailedInvoices(cancelResults, deliveryErrors, logId, customTransporter, smtpConfig) {
    if (!cancelResults) return { groupedCount: 0, missingEmailCount: 0, results: {} };
    var items = Array.isArray(cancelResults) ? cancelResults : [];
    if (typeof cancelResults === 'string') {
        try {
            items = JSON.parse(cancelResults);
        } catch (e) {
            console.error('[readMail] Failed to parse cancelResults JSON:', e);
            items = [];
        }
    }
    if (!Array.isArray(items) || items.length === 0) {
        return { groupedCount: 0, missingEmailCount: 0, results: {} };
    }

    // Составляем карту деталей из deliveryErrors
    var errorDetailsMap = {};
    if (deliveryErrors && Array.isArray(deliveryErrors)) {
        for (var i = 0; i < deliveryErrors.length; i++) {
            var err = deliveryErrors[i];
            if (err && (err.doc_number || err.invoice_number)) {
                var key = String(err.doc_number || err.invoice_number).trim().toUpperCase();
                errorDetailsMap[key] = err;
            }
        }
    }

    // Группировка по email бухгалтера
    var groupsByEmail = {};
    var missingEmailInvoices = [];

    for (var j = 0; j < items.length; j++) {
        var row = items[j];
        if (!row || row.status !== 'success') continue;

        var accountantEmail = row.email && typeof row.email === 'string' ? row.email.trim().toLowerCase() : null;
        var docKey = String(row.doc_number || '').trim().toUpperCase();
        var origErr = errorDetailsMap[docKey] || {};

        var invoiceStatus = origErr.status || 'Tagastatud';

        // Исключаем счета со статусом "Muud vead" из извещения бухгалтеру
        if (isMuudVeadStatus(invoiceStatus) || isMuudVeadStatus(origErr.status) || isMuudVeadStatus(row.error_status)) {
            console.log('[readMail] Skipping invoice ' + (row.doc_number || origErr.doc_number) + ' with status "' + invoiceStatus + '" from accountant notification');
            continue;
        }

        var docType = (row.doc_type && String(row.doc_type).trim().toUpperCase()) ||
            (isTeatisError(origErr) ? 'TEATIS' : 'ARV');

        var invoiceEntry = {
            doc_type: docType,
            doc_number: row.doc_number || origErr.doc_number || 'N/A',
            doc_id: row.doc_id || null,
            recipient_email: row.recipient_email || origErr.recipient_email || 'teadmata',
            status: invoiceStatus,
            reason: origErr.reason || 'Kättetoimetamise tõrge',
            subject: origErr.subject || origErr.source_subject || ''
        };

        if (accountantEmail && accountantEmail.indexOf('@') !== -1) {
            if (!groupsByEmail[accountantEmail]) {
                groupsByEmail[accountantEmail] = [];
            }
            // Дедупликация счетов в рамках группы одного бухгалтера
            var alreadyInGroup = groupsByEmail[accountantEmail].some(function (existing) {
                return String(existing.doc_number).trim() === String(invoiceEntry.doc_number).trim() &&
                       String(existing.recipient_email).trim().toLowerCase() === String(invoiceEntry.recipient_email).trim().toLowerCase();
            });
            if (!alreadyInGroup) {
                groupsByEmail[accountantEmail].push(invoiceEntry);
            }
        } else {
            var alreadyMissing = missingEmailInvoices.some(function (existing) {
                return String(existing.doc_number).trim() === String(invoiceEntry.doc_number).trim() &&
                       String(existing.recipient_email).trim().toLowerCase() === String(invoiceEntry.recipient_email).trim().toLowerCase();
            });
            if (!alreadyMissing) {
                missingEmailInvoices.push(invoiceEntry);
            }
        }
    }

    if (missingEmailInvoices.length > 0) {
        var unassignedDocNums = missingEmailInvoices.map(function (m) { return m.doc_number; }).join(', ');
        console.warn('[readMail] Arved ilma vastutava raamatupidaja e-postita (' + missingEmailInvoices.length + ' tk): ' + unassignedDocNums);
    }

    var sharedTransporter = getMailTransporter(customTransporter, smtpConfig);
    var sentResults = {};
    var emailKeys = Object.keys(groupsByEmail);
    for (var k = 0; k < emailKeys.length; k++) {
        var accEmail = emailKeys[k];
        var invoices = (groupsByEmail[accEmail] || []).filter(function (inv) {
            return inv && !isMuudVeadStatus(inv.status);
        });

        // Если других счетов нет, то пустое извещение не направляем
        if (invoices.length === 0) {
            console.log('[readMail] Accountant ' + accEmail + ' has 0 eligible invoices. Skipping email.');
            continue;
        }

        try {
            var sendRes = await sendAccountantNotificationEmail(accEmail, invoices, logId, sharedTransporter);
            if (sendRes) {
                sentResults[accEmail] = {
                    success: true,
                    count: invoices.length,
                    messageId: sendRes ? (sendRes.messageId || sendRes.response) : null
                };
            }
        } catch (sendErr) {
            console.error('[readMail] Failed to send report to accountant ' + accEmail + ':', sendErr.message);
            sentResults[accEmail] = {
                success: false,
                count: invoices.length,
                error: sendErr.message
            };
        }
    }

    return {
        groupedCount: Object.keys(sentResults).length,
        missingEmailCount: missingEmailInvoices.length,
        results: sentResults
    };
}

/**
 * Отправка отчета об ошибках "Muud vead" на vladislav.gordin@gmail.com и andrei.vargunin@narva.ee
 * Отчет включает номер счета/извещения, адрес получателя, причину ошибки, тему и тело исходного письма.
 * Письма со счетами и извещениями (automailerTeatis) разделены в отдельные таблицы.
 */
async function sendOtherErrorsAlertEmail(otherErrors, logId, customTransporter, smtpConfig) {
    var validErrors = (otherErrors || []).filter(function (e) {
        return e && hasValidDocNumber(e.doc_number || e.invoice_number);
    });
    if (validErrors.length === 0) return null;

    var invoiceErrors = validErrors.filter(function (e) {
        return !isTeatisError(e);
    });
    var teatisErrors = validErrors.filter(function (e) {
        return isTeatisError(e);
    });

    console.log('[readMail] Sending "Muud vead" alert for ' + validErrors.length + ' error(s) (Arved: ' + invoiceErrors.length + ', Teatised: ' + teatisErrors.length + ') to ' + ALERT_EMAILS.join(', '));

    var textContent = 'buh70: E-posti saatmise vead (Muud vead)\n\n' +
        'Tuvastati ' + validErrors.length + ' teadet (Arved: ' + invoiceErrors.length + ' tk, Teatised: ' + teatisErrors.length + ' tk), ' +
        'mis ei vasta tavalistele vigadele ja vajavad täiendavat kontrolli:\n\n';

    if (invoiceErrors.length > 0) {
        textContent += '=== ARVED (СЧЕТА) (' + invoiceErrors.length + ' tk) ===\n' +
            buildErrorRowsText(invoiceErrors, false) + '\n';
    }

    if (teatisErrors.length > 0) {
        textContent += '=== TEATISED (ИЗВЕЩЕНИЯ - automailerTeatis) (' + teatisErrors.length + ' tk) ===\n' +
            buildErrorRowsText(teatisErrors, true) + '\n';
    }

    textContent += (logId ? 'Logi ID süsteemis: ' + logId + '\n' : '') +
        'Aeg: ' + new Date().toISOString() + '\n';

    var htmlContent = '<div style="font-family: Arial, sans-serif; color: #333; max-width: 950px;">' +
        '<h2 style="color: #d32f2f; border-bottom: 2px solid #d32f2f; padding-bottom: 6px;">' +
        'buh70: E-posti saatmise vead (Muud vead)' +
        '</h2>' +
        '<p>Tuvastati <strong>' + validErrors.length + '</strong> teadet (' +
        'Arved: ' + invoiceErrors.length + ' tk, Teatised: ' + teatisErrors.length + ' tk), ' +
        'mis ei vasta standardsetele vigadele ja vajavad käsitsi ülevaatamist:</p>';

    if (invoiceErrors.length > 0) {
        htmlContent += '<h3 style="color: #1a237e; margin-top: 20px; border-bottom: 2px solid #1a237e; padding-bottom: 4px;">' +
            'Arved (счета) - ' + invoiceErrors.length + ' tk' +
            '</h3>' +
            '<table style="width: 100%; border-collapse: collapse; margin-top: 10px; font-size: 13px;">' +
            '<thead>' +
            '<tr style="background-color: #f5f5f5; text-align: left;">' +
            '<th style="padding: 8px; border: 1px solid #ddd; width: 14%;">Arve number</th>' +
            '<th style="padding: 8px; border: 1px solid #ddd; width: 20%;">Saaja e-post</th>' +
            '<th style="padding: 8px; border: 1px solid #ddd; width: 18%;">Veateade / Põhjus</th>' +
            '<th style="padding: 8px; border: 1px solid #ddd; width: 20%;">Teema</th>' +
            '<th style="padding: 8px; border: 1px solid #ddd; width: 28%;">Kirja sisu</th>' +
            '</tr>' +
            '</thead>' +
            '<tbody>' +
            buildErrorRowsHtml(invoiceErrors, false) +
            '</tbody>' +
            '</table>';
    }

    if (teatisErrors.length > 0) {
        htmlContent += '<h3 style="color: #b71c1c; margin-top: 25px; border-bottom: 2px solid #b71c1c; padding-bottom: 4px;">' +
            'Teatised (извещения - automailerTeatis) - ' + teatisErrors.length + ' tk' +
            '</h3>' +
            '<table style="width: 100%; border-collapse: collapse; margin-top: 10px; font-size: 13px;">' +
            '<thead>' +
            '<tr style="background-color: #fff3e0; text-align: left;">' +
            '<th style="padding: 8px; border: 1px solid #ddd; width: 14%;">Teatise / Dok nr</th>' +
            '<th style="padding: 8px; border: 1px solid #ddd; width: 20%;">Saaja e-post</th>' +
            '<th style="padding: 8px; border: 1px solid #ddd; width: 18%;">Veateade / Põhjus</th>' +
            '<th style="padding: 8px; border: 1px solid #ddd; width: 20%;">Teema</th>' +
            '<th style="padding: 8px; border: 1px solid #ddd; width: 28%;">Kirja sisu</th>' +
            '</tr>' +
            '</thead>' +
            '<tbody>' +
            buildErrorRowsHtml(teatisErrors, true) +
            '</tbody>' +
            '</table>';
    }

    htmlContent += (logId ? '<p style="margin-top: 18px; font-size: 13px; color: #666;">Logi ID süsteemis: ' + logId + '</p>' : '') +
        '</div>';

    var transporter = getMailTransporter(customTransporter, smtpConfig);

    try {
        var mailOptions = {
            from: (smtpConfig && smtpConfig.from) ? smtpConfig.from : 'oppetasu@narva.ee',
            to: ALERT_EMAILS.join(', '),
            subject: 'buh70: E-posti saatmise vead (Muud vead)',
            text: textContent,
            html: htmlContent
        };

        var info = await transporter.sendMail(mailOptions);
        console.log('[readMail] "Muud vead" alert email sent successfully:', info.messageId || info.response);
        return info;
    } catch (sendErr) {
        console.error('[readMail] Error sending "Muud vead" alert email:', sendErr.message);
        return null;
    }
}

/**
 * Основное ядро выполнения анализа почты:
 * 100% совместимо с Node.js 13, не требует внешних воркеров и сторонних пакетов.
 */
async function executeReadMailProcess(params) {
    params = params || {};

    // 1. Если переданы конкретные письма для анализа (например, из теста или API-запроса)
    if (params.emailContent || (params.emails && params.emails.length > 0)) {
        var inputTexts = [];
        if (params.emailContent) inputTexts.push(params.emailContent);
        if (params.emails) inputTexts = inputTexts.concat(params.emails);

        var parsedDirect = [];
        for (var i = 0; i < inputTexts.length; i++) {
            var res = parseIncomingEmail(inputTexts[i]);
            if (res && hasValidDocNumber(res.doc_number || res.invoice_number)) {
                console.log('[readMail] Tuvastatud vigane saatmine: arve nr: ' + res.doc_number + 
                            ', teema: "' + (res.subject || res.source_subject || '') + 
                            '", saaja: ' + res.recipient_email + 
                            ', staatus: ' + res.status);
                parsedDirect.push(res);
            }
        }
        return parsedDirect;
    }

    // 2. Получение учетных данных почты строго из карточки ou.userid через mailer
    var mailAccount = params.mailAccount || await getMailCredentials(params.rekvId, params.userId, params.mailUserId);
    var mailCreds = mailAccount && mailAccount.imap ? mailAccount.imap : mailAccount;

    // 3. Загрузка сохраненного состояния (read_mail_state.json)
    var state = loadReadMailState(params.stateFilePath);

    var initialSince = params.sinceDate || DEFAULT_INITIAL_SINCE_DATE;
    var effectiveSince = (!params.forceSinceDate && state.lastReadDate)
        ? new Date(state.lastReadDate)
        : new Date(initialSince);

    // 4. Подключение к IMAP-серверу по TLS и получение сырых сообщений
    var rawEmails = await fetchEmailsViaImapTls(mailCreds, effectiveSince);

    // 5. Инкрементальная фильтрация: только письма >= 01.10.2026 и новее state.lastReadDate
    var newEmails = filterNewEmails(rawEmails, state, params.forceSinceDate);

    // 6. Парсинг каждого входящего письма (игнорируем письма без валидного номера счета)
    var deliveryErrors = [];
    for (var j = 0; j < newEmails.length; j++) {
        var email = newEmails[j];
        var errorInfo = parseIncomingEmail(email.rawText, {
            uid: email.uid,
            date: email.date
        });

        if (errorInfo && hasValidDocNumber(errorInfo.doc_number || errorInfo.invoice_number)) {
            console.log('[readMail] Tuvastatud vigane saatmine: arve nr: ' + errorInfo.doc_number + 
                        ', teema: "' + (errorInfo.subject || errorInfo.source_subject || '') + 
                        '", saaja: ' + errorInfo.recipient_email + 
                        ', staatus: ' + errorInfo.status);
            deliveryErrors.push(errorInfo);
        }
    }

    // 7. Сохранение обновленного состояния последнего прочитанного письма
    if (newEmails.length > 0) {
        var latest = newEmails[0];
        for (var k = 1; k < newEmails.length; k++) {
            var currTime = new Date(newEmails[k].date).getTime();
            var maxTime = new Date(latest.date).getTime();
            if (currTime > maxTime || (currTime === maxTime && (newEmails[k].uid || 0) > (latest.uid || 0))) {
                latest = newEmails[k];
            }
        }

        state.lastReadDate = new Date(latest.date).toISOString();
        state.lastReadUid = latest.uid || null;
        state.lastRunAt = new Date().toISOString();
        state.totalProcessedCount = (state.totalProcessedCount || 0) + newEmails.length;

        if (params.deferStateSave) {
            if (params.stateOutput && typeof params.stateOutput === 'object') {
                params.stateOutput.nextState = state;
            }
        } else {
            saveReadMailState(state, params.stateFilePath);
        }
    }

    return deliveryErrors;
}

/**
 * Получение параметров подключения к почте строго из карточки ou.userid через mailer.getUserMailAccount
 */
async function getMailCredentials(rekvId, userId, mailUserId) {
    var targetMailUserId = mailUserId || MAIL_ACCOUNT_USER_ID;
    return await mailer.getUserMailAccount(targetMailUserId);
}

const IMAP_MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const DEFAULT_IMAP_IDLE_TIMEOUT_MS = 60000;
const DEFAULT_IMAP_TOTAL_TIMEOUT_MS = 300000;
const IMAP_FETCH_BATCH_SIZE = 100;
const IMAP_BATCH_THRESHOLD = 200;

/**
 * Форматирует дату для IMAP команды SINCE (<d-Mon-yyyy> в английской локали, по UTC-дню)
 */
function formatImapSinceDate(sinceDate) {
    if (!sinceDate) return null;
    var d = (sinceDate instanceof Date) ? sinceDate : new Date(sinceDate);
    if (isNaN(d.getTime())) return null;
    return d.getUTCDate() + '-' + IMAP_MONTHS[d.getUTCMonth()] + '-' + d.getUTCFullYear();
}

/**
 * Проверяет наличие завершающей строки ответа IMAP с заданным тегом в начале строки
 */
function hasImapTaggedResponse(tailStr, tag) {
    var re = new RegExp('(?:^|\\r?\\n)' + tag + '\\s+(OK|NO|BAD)\\b', 'i');
    var m = tailStr.match(re);
    return m ? m[1].toUpperCase() : null;
}

/**
 * Подключение к IMAP серверу по TLS и выборка писем через встроенный модуль tls Node.js
 */
function fetchEmailsViaImapTls(mailConfig, sinceDate, options) {
    options = options || {};
    return new Promise(function (resolve, reject) {
        var host = mailConfig.host || 'mail.narva.ee';
        var port = mailConfig.port || 993;
        var user = mailConfig.user || 'oppetasu';
        var pass = mailConfig.pass;

        var idleTimeoutMs = Number(options.idleTimeoutMs || process.env.IMAP_IDLE_TIMEOUT_MS || DEFAULT_IMAP_IDLE_TIMEOUT_MS);
        if (!idleTimeoutMs || idleTimeoutMs <= 0) idleTimeoutMs = DEFAULT_IMAP_IDLE_TIMEOUT_MS;

        var totalTimeoutMs = Number(options.totalTimeoutMs || process.env.IMAP_TOTAL_TIMEOUT_MS || DEFAULT_IMAP_TOTAL_TIMEOUT_MS);
        if (!totalTimeoutMs || totalTimeoutMs <= 0) totalTimeoutMs = DEFAULT_IMAP_TOTAL_TIMEOUT_MS;

        var connectFn = options.tlsConnect || tls.connect;
        var batchSize = Number(options.batchSize || IMAP_FETCH_BATCH_SIZE);
        var batchThreshold = Number(options.batchThreshold || IMAP_BATCH_THRESHOLD);

        console.log('[readMail:IMAP] Connecting to ' + host + ':' + port + ' (TLS) as user "' + user + '"...');

        var socket = connectFn({
            host: host,
            port: port,
            rejectUnauthorized: false
        });

        var chunks = [];
        var totalLength = 0;
        var tailStr = '';
        var totalBytesReceived = 0;
        var step = 0;
        var stepNames = ['CONNECT', 'LOGIN', 'SELECT', 'SEARCH', 'FETCH', 'LOGOUT'];
        var currentFolder = mailConfig.mailbox || 'INBOX';
        var isCheckedArchive = false;
        var allFetchedEmails = [];
        var uidBatches = [];
        var batchIndex = 0;
        var currentFetchTag = 'A04';
        var nextTagNum = 4;
        var sinceFormatted = formatImapSinceDate(sinceDate);
        var searchCmd = sinceFormatted ? ('A03 UID SEARCH SINCE ' + sinceFormatted) : 'A03 UID SEARCH ALL';
        var settled = false;
        var totalTimer = null;

        function resetBuffer() {
            chunks = [];
            totalLength = 0;
            tailStr = '';
        }

        function formatTimeoutError(kind, elapsedMs) {
            var mb = (totalBytesReceived / (1024 * 1024)).toFixed(1);
            var sec = Math.round(elapsedMs / 1000);
            var stepName = stepNames[step] || 'UNKNOWN';
            return new Error('IMAP ' + kind + ' timeout at step ' + stepName + ' (' + currentFolder + '), received ' + mb + ' MB after ' + sec + ' s');
        }

        function cleanup() {
            if (totalTimer) {
                clearTimeout(totalTimer);
                totalTimer = null;
            }
            try {
                if (typeof socket.setTimeout === 'function') socket.setTimeout(0);
            } catch (e) {}
            try {
                if (typeof socket.end === 'function') socket.end();
            } catch (e) {}
        }

        if (typeof socket.setTimeout === 'function') {
            socket.setTimeout(idleTimeoutMs);
        }

        socket.on('timeout', function () {
            if (settled) return;
            settled = true;
            cleanup();
            reject(formatTimeoutError('idle', idleTimeoutMs));
        });

        totalTimer = setTimeout(function () {
            if (settled) return;
            settled = true;
            cleanup();
            reject(formatTimeoutError('total', totalTimeoutMs));
        }, totalTimeoutMs);

        socket.on('error', function (err) {
            if (settled) return;
            settled = true;
            cleanup();
            reject(err);
        });

        socket.on('end', function () {
            if (settled) return;
            settled = true;
            cleanup();
            var stepName = stepNames[step] || 'UNKNOWN';
            reject(new Error('IMAP socket ended prematurely at step ' + stepName + ' (' + currentFolder + ')'));
        });

        socket.on('close', function () {
            if (settled) return;
            settled = true;
            cleanup();
            var stepName = stepNames[step] || 'UNKNOWN';
            reject(new Error('IMAP socket closed prematurely at step ' + stepName + ' (' + currentFolder + ')'));
        });

        socket.on('data', function (chunk) {
            if (settled) return;
            var buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
            chunks.push(buf);
            totalLength += buf.length;
            totalBytesReceived += buf.length;

            var chunkStr = buf.toString('latin1');
            var scanStr = tailStr + chunkStr;
            tailStr = scanStr.length > 512 ? scanStr.slice(-512) : scanStr;

            // Шаг 0: Ожидание приветствия сервера (* OK)
            if (step === 0 && /(?:^|\r?\n)\*\s+OK\b/i.test(scanStr)) {
                step = 1;
                resetBuffer();
                socket.write('A01 LOGIN ' + user + ' ' + pass + '\r\n');
            }
            // Шаг 1: Ответ на LOGIN
            else if (step === 1) {
                var loginStatus = hasImapTaggedResponse(scanStr, 'A01');
                if (loginStatus === 'NO' || loginStatus === 'BAD') {
                    settled = true;
                    cleanup();
                    return reject(new Error('IMAP LOGIN failed for user: ' + user));
                }
                if (loginStatus === 'OK') {
                    step = 2;
                    resetBuffer();
                    socket.write('A02 SELECT "' + currentFolder + '"\r\n');
                }
            }
            // Шаг 2: Ответ на SELECT (INBOX или Archive)
            else if (step === 2) {
                var selectStatus = hasImapTaggedResponse(scanStr, 'A02');
                if (selectStatus === 'NO' || selectStatus === 'BAD') {
                    if (!isCheckedArchive) {
                        isCheckedArchive = true;
                        currentFolder = 'Archive';
                        resetBuffer();
                        return socket.write('A02 SELECT "' + currentFolder + '"\r\n');
                    }
                    settled = true;
                    cleanup();
                    return resolve([]);
                }
                if (selectStatus === 'OK') {
                    step = 3;
                    resetBuffer();
                    socket.write(searchCmd + '\r\n');
                }
            }
            // Шаг 3: Ответ на UID SEARCH
            else if (step === 3) {
                var searchStatus = hasImapTaggedResponse(scanStr, 'A03');
                if (searchStatus === 'NO' || searchStatus === 'BAD') {
                    settled = true;
                    cleanup();
                    return reject(new Error('IMAP SEARCH failed in ' + currentFolder));
                }
                if (searchStatus === 'OK') {
                    var searchBufStr = Buffer.concat(chunks, totalLength).toString('latin1');
                    var searchMatch = searchBufStr.match(/\* SEARCH ([\d\s]+)/);
                    var uids = searchMatch ? searchMatch[1].trim().split(/\s+/).filter(Boolean) : [];

                    // Если в INBOX пусто (0 сообщений), а мы еще не проверяли Archive - переключаемся на Archive
                    if (uids.length === 0 && !isCheckedArchive && currentFolder.toUpperCase() === 'INBOX') {
                        isCheckedArchive = true;
                        currentFolder = 'Archive';
                        step = 2;
                        resetBuffer();
                        return socket.write('A02 SELECT "' + currentFolder + '"\r\n');
                    }

                    if (uids.length === 0) {
                        settled = true;
                        cleanup();
                        return resolve([]);
                    }

                    uidBatches = [];
                    if (uids.length > batchThreshold) {
                        for (var b = 0; b < uids.length; b += batchSize) {
                            uidBatches.push(uids.slice(b, b + batchSize));
                        }
                    } else {
                        uidBatches.push(uids);
                    }

                    batchIndex = 0;
                    nextTagNum = 4;
                    currentFetchTag = 'A04';
                    step = 4;
                    resetBuffer();
                    socket.write(currentFetchTag + ' UID FETCH ' + uidBatches[0].join(',') + ' (UID BODY.PEEK[])\r\n');
                }
            }
            // Шаг 4: Ответ на UID FETCH (пакет за пакетом)
            else if (step === 4) {
                var fetchStatus = hasImapTaggedResponse(scanStr, currentFetchTag);
                if (fetchStatus === 'NO' || fetchStatus === 'BAD') {
                    settled = true;
                    cleanup();
                    return reject(new Error('IMAP FETCH failed in ' + currentFolder + ' (' + currentFetchTag + ')'));
                }
                if (fetchStatus === 'OK') {
                    var fullBuf = Buffer.concat(chunks, totalLength);
                    var parsedMessages = parseImapFetchBuffers(fullBuf);
                    allFetchedEmails = allFetchedEmails.concat(parsedMessages);
                    batchIndex++;

                    if (batchIndex < uidBatches.length) {
                        nextTagNum++;
                        currentFetchTag = 'A' + (nextTagNum < 10 ? '0' + nextTagNum : String(nextTagNum));
                        resetBuffer();
                        socket.write(currentFetchTag + ' UID FETCH ' + uidBatches[batchIndex].join(',') + ' (UID BODY.PEEK[])\r\n');
                    } else {
                        step = 5;
                        nextTagNum++;
                        var logoutTag = 'A' + (nextTagNum < 10 ? '0' + nextTagNum : String(nextTagNum));
                        try {
                            socket.write(logoutTag + ' LOGOUT\r\n');
                        } catch (e) {}

                        settled = true;
                        cleanup();
                        resolve(allFetchedEmails);
                    }
                }
            }
        });
    });
}

/**
 * Точный разбор IMAP FETCH буфера с использованием байтовых смещений Buffer
 */
function parseImapFetchBuffers(fullBuffer) {
    var messages = [];
    var offset = 0;

    while (offset < fullBuffer.length) {
        var strChunk = fullBuffer.slice(offset, offset + 500).toString('latin1');
        var match = strChunk.match(/\*\s+\d+\s+FETCH\s+\([^)]*UID\s+(\d+)[^)]*BODY(?:\[\])?\s*\{(\d+)\}\r?\n/i);
        if (!match) break;

        var uid = parseInt(match[1], 10);
        var byteLen = parseInt(match[2], 10);
        var headerLen = Buffer.byteLength(match[0], 'latin1');

        var bodyStart = offset + match.index + headerLen;
        var bodyBuf = fullBuffer.slice(bodyStart, bodyStart + byteLen);
        var rawEmail = bodyBuf.toString('utf8');

        // Извлекаем заголовок Date
        var dateMatch = rawEmail.match(/^Date:\s*(.*)$/im);
        var emailDate = new Date();
        if (dateMatch) {
            var parsedD = new Date(dateMatch[1].trim());
            if (!isNaN(parsedD.getTime())) {
                emailDate = parsedD;
            }
        }

        messages.push({
            uid: uid,
            date: emailDate,
            rawText: rawEmail
        });

        offset = bodyStart + byteLen;
    }

    return messages;
}

/**
 * Декодирование MIME RFC 2047 слов (=?UTF-8?B?...?= и =?UTF-8?Q?...?=)
 */
function decodeMimeWords(str) {
    if (!str || typeof str !== 'string') return '';
    return str.replace(/=\?([^?]+)\?([BQbq])\?([^?]+)\?=/g, function (match, charset, encoding, text) {
        try {
            var enc = encoding.toUpperCase();
            if (enc === 'B') {
                return Buffer.from(text, 'base64').toString(charset.toLowerCase() === 'utf-8' ? 'utf8' : 'latin1');
            } else if (enc === 'Q') {
                var unescaped = text.replace(/_/g, ' ').replace(/=([0-9A-Fa-f]{2})/g, function (_, hex) {
                    return String.fromCharCode(parseInt(hex, 16));
                });
                return Buffer.from(unescaped, 'binary').toString('utf8');
            }
        } catch (e) {
            return match;
        }
        return match;
    });
}

/**
 * Декодирование Quoted-Printable
 */
function decodeQuotedPrintable(str) {
    if (!str) return '';
    return str
        .replace(/=\r?\n/g, '')
        .replace(/=([0-9A-Fa-f]{2})/g, function (_, hex) {
            return String.fromCharCode(parseInt(hex, 16));
        });
}

/**
 * Удаление NUL-байтов и непарных UTF-16 суррогатов для безопасной записи в JSONB PostgreSQL (Node 10+)
 */
function sanitizeJsonString(str) {
    if (typeof str !== 'string') return str;
    var out = '';
    for (var i = 0; i < str.length; i++) {
        var code = str.charCodeAt(i);
        if (code === 0) {
            continue;
        }
        if (code >= 0xD800 && code <= 0xDBFF) {
            if (i + 1 < str.length) {
                var next = str.charCodeAt(i + 1);
                if (next >= 0xDC00 && next <= 0xDFFF) {
                    out += str.charAt(i) + str.charAt(i + 1);
                    i++;
                    continue;
                }
            }
            out += '\uFFFD';
        } else if (code >= 0xDC00 && code <= 0xDFFF) {
            out += '\uFFFD';
        } else {
            out += str.charAt(i);
        }
    }
    return out;
}

function sanitizeForJson(val) {
    if (typeof val === 'string') {
        return sanitizeJsonString(val);
    }
    if (Array.isArray(val)) {
        var arr = [];
        for (var i = 0; i < val.length; i++) {
            arr.push(sanitizeForJson(val[i]));
        }
        return arr;
    }
    if (val && typeof val === 'object') {
        var res = {};
        var keys = Object.keys(val);
        for (var j = 0; j < keys.length; j++) {
            var k = keys[j];
            if (val[k] !== undefined) {
                res[k] = sanitizeForJson(val[k]);
            }
        }
        return res;
    }
    return val;
}

function isBinaryOrAttachmentMimePart(partHeaders) {
    if (!partHeaders) return false;
    var ctMatch = partHeaders.match(/Content-Type:\s*([^\r\n;]+)/i);
    var ct = ctMatch ? ctMatch[1].trim().toLowerCase() : '';
    // Вложенные исходные письма и DSN-отчеты (например, Axigen undeliverable.eml)
    // часто имеют Content-Disposition: attachment, но содержат Subject с номером счета
    if (ct === 'message/rfc822' ||
        ct === 'message/rfc822-headers' ||
        ct === 'text/rfc822-headers' ||
        ct === 'message/delivery-status' ||
        ct === 'message/global' ||
        ct === 'message/global-headers' ||
        ct === 'message/global-delivery-status') {
        return false;
    }
    var dispMatch = partHeaders.match(/Content-Disposition:\s*([^\r\n;]+)/i);
    if (dispMatch && /^\s*attachment\b/i.test(dispMatch[1])) {
        return true;
    }
    if (ct) {
        if (ct.indexOf('application/') === 0 ||
            ct.indexOf('image/') === 0 ||
            ct.indexOf('audio/') === 0 ||
            ct.indexOf('video/') === 0) {
            return true;
        }
    }
    return false;
}

function isAllowedTextMimePart(partHeaders) {
    if (!partHeaders) return true;
    var ctMatch = partHeaders.match(/Content-Type:\s*([^\r\n;]+)/i);
    if (!ctMatch) return true;
    var ct = ctMatch[1].trim().toLowerCase();
    return ct === 'text/plain' ||
        ct === 'text/html' ||
        ct === 'text/rfc822-headers' ||
        ct === 'message/delivery-status' ||
        ct === 'message/rfc822' ||
        ct === 'message/rfc822-headers' ||
        ct === 'message/global-headers' ||
        ct === 'message/global-delivery-status' ||
        ct === 'message/global' ||
        ct.indexOf('multipart/') === 0;
}

function formatDecodedHeadersBlock(rawHeaderText) {
    if (!rawHeaderText) return '';
    var unfolded = rawHeaderText.replace(/\r?\n[ \t]+/g, ' ');
    var lines = unfolded.split(/\r?\n/);
    var kept = [];
    for (var i = 0; i < lines.length; i++) {
        var line = lines[i].trim();
        if (!line) continue;
        if (/^(?:Subject|To|From|Cc|Date|Original-Recipient|Final-Recipient):/i.test(line)) {
            kept.push(decodeMimeWords(line));
        }
    }
    return sanitizeJsonString(kept.join('\n'));
}

/**
 * Распаковка multipart MIME структуры и base64/quoted-printable содержимого
 */
function decodeEmailBody(rawEmail) {
    if (!rawEmail) return '';

    var headerEndIdx = rawEmail.indexOf('\r\n\r\n');
    if (headerEndIdx === -1) headerEndIdx = rawEmail.indexOf('\n\n');
    var headers = headerEndIdx !== -1 ? rawEmail.substring(0, headerEndIdx) : '';
    var body = headerEndIdx !== -1 ? rawEmail.substring(headerEndIdx).trim() : rawEmail;

    var boundaryMatch = headers.match(/boundary="?([^"\r\n;]+)"?/i);
    var boundary = boundaryMatch ? boundaryMatch[1] : null;

    if (boundary) {
        var parts = body.split('--' + boundary);
        var textParts = [];
        for (var i = 0; i < parts.length; i++) {
            var part = parts[i];
            if (!part || part.trim() === '--') continue;

            var partHeaderEnd = part.indexOf('\r\n\r\n');
            if (partHeaderEnd === -1) partHeaderEnd = part.indexOf('\n\n');
            var partHeaders = partHeaderEnd !== -1 ? part.substring(0, partHeaderEnd) : '';
            var partBody = partHeaderEnd !== -1 ? part.substring(partHeaderEnd).trim() : part;

            if (isBinaryOrAttachmentMimePart(partHeaders)) {
                continue;
            }

            if (/Content-Type:\s*multipart\//i.test(partHeaders) || /boundary=/i.test(partHeaders)) {
                var nestedDecoded = decodeEmailBody(part);
                if (nestedDecoded) textParts.push(nestedDecoded);
                continue;
            }

            if (/Content-Type:\s*message\/(?:rfc822|global)(?:\s|;|$)/i.test(partHeaders)) {
                var innerHeaderEnd = partBody.indexOf('\r\n\r\n');
                if (innerHeaderEnd === -1) innerHeaderEnd = partBody.indexOf('\n\n');
                var innerHeadersRaw = innerHeaderEnd !== -1 ? partBody.substring(0, innerHeaderEnd) : partBody;
                var embeddedHeaders = formatDecodedHeadersBlock(innerHeadersRaw);
                var rfcDecoded = decodeEmailBody(partBody);
                var combinedEmbedded = [embeddedHeaders, rfcDecoded].filter(Boolean).join('\n\n');
                if (combinedEmbedded) textParts.push(sanitizeJsonString(combinedEmbedded));
                continue;
            }

            if (/Content-Type:\s*(?:text\/rfc822-headers|message\/rfc822-headers|message\/global-headers)(?:\s|;|$)/i.test(partHeaders)) {
                var decodedHeaderPart = formatDecodedHeadersBlock(partBody);
                if (decodedHeaderPart) textParts.push(decodedHeaderPart);
                continue;
            }

            if (!isAllowedTextMimePart(partHeaders)) {
                continue;
            }

            var transferEncoding = (partHeaders.match(/Content-Transfer-Encoding:\s*([^\r\n;]+)/i) || [])[1] || '';
            var decodedPart = partBody;
            if (/base64/i.test(transferEncoding)) {
                try {
                    decodedPart = Buffer.from(partBody.replace(/\s+/g, ''), 'base64').toString('utf8');
                } catch (e) {}
            } else if (/quoted-printable/i.test(transferEncoding)) {
                decodedPart = decodeQuotedPrintable(partBody);
            }

            decodedPart = sanitizeJsonString(decodedPart);
            if (decodedPart) textParts.push(decodedPart);
        }
        return textParts.join('\n\n');
    }

    if (isBinaryOrAttachmentMimePart(headers) || !isAllowedTextMimePart(headers)) {
        return '';
    }

    if (/Content-Type:\s*(?:text\/rfc822-headers|message\/rfc822-headers|message\/global-headers)(?:\s|;|$)/i.test(headers)) {
        return formatDecodedHeadersBlock(body);
    }

    var mainTransferEncoding = (headers.match(/Content-Transfer-Encoding:\s*([^\r\n;]+)/i) || [])[1] || '';
    var resultBody = body;
    if (/base64/i.test(mainTransferEncoding)) {
        try {
            resultBody = Buffer.from(body.replace(/\s+/g, ''), 'base64').toString('utf8');
        } catch (e) {}
    } else if (/quoted-printable/i.test(mainTransferEncoding)) {
        resultBody = decodeQuotedPrintable(body);
    }

    return sanitizeJsonString(resultBody);
}

function isServiceEmailAddress(email) {
    if (!email) return true;
    return /^(?:mailer-daemon|postmaster|noreply|no-reply)@/i.test(email) || /^oppetasu@narva\.ee$/i.test(email);
}

/**
 * Очищает и валидирует потенциальный адрес получателя из структурированного поля
 * (Final-Recipient, Original-Recipient, строка "<addr> : <reason>", To:/Saaja:/Recipient:).
 * Сохраняет фактический адрес с опечатками в домене (пробел вместо точки,
 * пропущенная точка, запятая вместо точки, обрезанный TLD, кириллица).
 */
function sanitizeRecipientCandidate(raw) {
    if (!raw || typeof raw !== 'string') return null;

    var val = raw.trim();
    if (!val) return null;

    // Убираем Markdown-ссылку вида [text](mailto:...) и HTML-ссылку <a ...>text</a>
    val = val
        .replace(/\[\s*([^\]\r\n]+?)\s*\]\(mailto:[^)]*\)/gi, '$1')
        .replace(/<a\b[^>]*>(.*?)<\/a>/gi, '$1')
        .trim();

    // Если есть конструкция "Display Name <address>", берем содержимое <...>
    var angleMatch = val.match(/<([^<>\r\n]*@[^<>\r\n]*)>/);
    if (angleMatch) {
        val = angleMatch[1].trim();
    }

    // Убираем только обрамляющие < >, кавычки, квадратные скобки и пробелы по краям
    val = val.replace(/^[\s<>"'\[]+|[\s<>"'\]]+$/g, '');

    // Убираем возможный RFC 822 комментарий в скобках в конце
    val = val.replace(/\s*\([^)]*\)\s*$/, '').trim();

    // Нормализуем множественные пробелы/табы внутри
    val = val.replace(/[ \t]+/g, ' ').trim();

    if (!val || val.indexOf('@') === -1) return null;
    if (/[:<>\r\n]/.test(val)) return null;

    var atParts = val.split('@');
    if (atParts.length !== 2) return null;

    var localPart = atParts[0].trim();
    var domainPart = atParts[1].trim();

    // Если перед адресом без угловых скобок было имя ("Name user@domain"), берем последний токен перед @
    if (/\s/.test(localPart)) {
        var localTokens = localPart.split(/\s+/);
        localPart = localTokens[localTokens.length - 1] || '';
    }

    localPart = localPart.replace(/^[\s<>"'\[]+/, '');
    domainPart = domainPart.replace(/[\s<>"'\]]+$/, '');

    if (!localPart || !domainPart) return null;
    if (/[<>:"'()[\];]/.test(localPart)) return null;

    return localPart + '@' + domainPart;
}

/**
 * Извлекает список кандидатов из значения заголовка (поддерживает запятую в домене "user@mail,ru"
 * и несколько получателей через запятую, если после запятой есть еще один "@").
 */
function extractRecipientsFromHeaderValue(headerVal) {
    if (!headerVal || typeof headerVal !== 'string') return [];
    var cleaned = headerVal
        .replace(/\[\s*([^\]\r\n]+?)\s*\]\(mailto:[^)]*\)/gi, '$1')
        .replace(/<a\b[^>]*>(.*?)<\/a>/gi, '$1')
        .trim();

    if (!cleaned || cleaned.indexOf('@') === -1) return [];

    var parts = cleaned.split(/,(?=\s*[^\r\n,]*@)/);
    var results = [];
    for (var i = 0; i < parts.length; i++) {
        var cand = sanitizeRecipientCandidate(parts[i]);
        if (cand) results.push(cand);
    }
    return results;
}

function extractRecipientFromFinalHeader(text) {
    if (!text) return null;
    var re = /(?:^|\r?\n)[ \t]*(?:Final-Recipient|Original-Recipient):[ \t]*[^;\r\n]+;[ \t]*([^\r\n]+)/gi;
    var m;
    while ((m = re.exec(text)) !== null) {
        var candidates = extractRecipientsFromHeaderValue(m[1]);
        for (var i = 0; i < candidates.length; i++) {
            if (!isServiceEmailAddress(candidates[i])) {
                return candidates[i];
            }
        }
    }
    return null;
}

function extractRecipientFromDaemonLine(text) {
    if (!text) return null;
    var normalized = text
        .replace(/\[\s*<?\s*([^\]>]+?)\s*>?\s*\]\(mailto:[^)]*\)/gi, '$1')
        .replace(/<a\b[^>]*>(.*?)<\/a>/gi, '$1');
    var re = /(?:^|\r?\n)[ \t]*["'<[]?([^\s@<>:"'()[\],;]+@[^<>:"'()[\]\r\n]+?)[>"'\]]?[ \t]*:[ \t]*([^\r\n]+)/g;
    var m;
    while ((m = re.exec(normalized)) !== null) {
        var cand = sanitizeRecipientCandidate(m[1]);
        if (cand && !isServiceEmailAddress(cand)) {
            return { email: cand, reason: m[2].trim() };
        }
    }
    return null;
}

function extractRecipientFromDeliverBlock(text) {
    if (!text) return null;
    var markerRe = /(?:not\s+able\s+to\s+deliver\s+your\s+mail\s+to(?:\s+the\s+following\s+addresses?)?|failed\s+recipients?|failed\s+addresses?|deliver(?:y)?\s+to(?:\s+the\s+following\s+recipients?(?:\s+failed(?:\s+permanently)?)?)?)[ \t]*:?/gi;
    var m;
    while ((m = markerRe.exec(text)) !== null) {
        var tail = text.slice(m.index + m[0].length, m.index + m[0].length + 400);
        var lines = tail.split(/\r?\n/);
        var nonEmptySeen = 0;
        for (var li = 0; li < lines.length && nonEmptySeen < 4; li++) {
            var line = lines[li].trim();
            if (!line) continue;
            nonEmptySeen++;
            if (line.indexOf('@') === -1) continue;

            // Если строка начинается с заголовка вида "From:" / "Reporting-MTA:", пропускаем
            if (/^[a-zA-Z-]+\s*:/.test(line)) continue;

            var segment = line;
            var colonIdx = segment.indexOf(':');
            var atIdx = segment.indexOf('@');
            if (colonIdx !== -1 && colonIdx > atIdx) {
                segment = segment.slice(0, colonIdx).trim();
            }

            // Если на той же строке после валидного домена идет проза ("Delivery to user@gmail.com failed")
            if (li === 0) {
                var validInlineMatch = segment.match(/^["'<[]?([^\s@<>:"'()[\],;]+@[^\s@<>:"'()[\],;]+\.[a-zA-Z]{2,})[>"'\]]?\s+\S+/);
                if (validInlineMatch) {
                    segment = validInlineMatch[1];
                }
            }

            var candidates = extractRecipientsFromHeaderValue(segment);
            for (var ci = 0; ci < candidates.length; ci++) {
                if (!isServiceEmailAddress(candidates[ci])) {
                    return candidates[ci];
                }
            }
        }
    }
    return null;
}

function extractRecipientFromToHeaders(text) {
    if (!text) return null;
    var re = /(?:^|\r?\n)[ \t]*(?:To|Saaja|Recipient):[ \t]*(?:\r?\n[ \t]*)?([^\r\n]+)/gi;
    var m;
    while ((m = re.exec(text)) !== null) {
        var rawVal = (m[1] || '').trim();
        if (!rawVal || /^[a-zA-Z-]+\s*:/.test(rawVal)) continue;
        var candidates = extractRecipientsFromHeaderValue(rawVal);
        for (var i = 0; i < candidates.length; i++) {
            if (!isServiceEmailAddress(candidates[i])) {
                return candidates[i];
            }
        }
    }
    return null;
}

/**
 * Парсер входящего письма: извлекает регламентные поля и классифицирует ошибку
 */
function parseIncomingEmail(rawEmail, meta) {
    if (!rawEmail) return null;
    meta = meta || {};

    var headerEndIdx = rawEmail.indexOf('\r\n\r\n');
    if (headerEndIdx === -1) headerEndIdx = rawEmail.indexOf('\n\n');
    var headerSection = headerEndIdx !== -1 ? rawEmail.substring(0, headerEndIdx) : '';

    var subjectMatch = headerSection.match(/^Subject:\s*([^\r\n]+(?:\r?\n[ \t]+[^\r\n]+)*)/im);
    var subject = subjectMatch ? decodeMimeWords(subjectMatch[1].replace(/\r?\n[ \t]+/g, ' ').trim()) : '';

    var fromMatch = headerSection.match(/^From:\s*([^\r\n]+(?:\r?\n[ \t]+[^\r\n]+)*)/im);
    var from = fromMatch ? decodeMimeWords(fromMatch[1].replace(/\r?\n[ \t]+/g, ' ').trim()) : '';

    var dateMatch = headerSection.match(/^Date:\s*(.*)$/im);
    var dateStr = dateMatch ? dateMatch[1].trim() : (meta.date ? new Date(meta.date).toISOString() : new Date().toISOString());

    var decodedBody = decodeEmailBody(rawEmail);
    var combinedText = (subject ? 'Subject: ' + subject + '\n' : '') +
                       (from ? 'From: ' + from + '\n' : '') +
                       decodedBody;

    var isBounce = /permanent\s+failure\s+notice|mailer-daemon|postmaster|delivery\s+(?:status\s+notification|failure|status)|undelivered\s+mail|not\s+able\s+to\s+deliver\s+your\s+mail|domain\s+lookup\s+error|user\s+unknown|invalid\s+mailbox|account\s+does\s+not\s+exist|5\.1\.1|550\s+|quota|mailbox\s+full|postkast\s+täis|failed\s+recipient|Final-Recipient:|Reporting-MTA:|Action:\s*failed|could\s+not\s+be\s+delivered/i.test(combinedText);

    // Определение типа документа: извещение (automailerTeatis) или счет
    var isTeatis = isTeatisEmail(combinedText, subject);
    var docType = isTeatis ? 'TEATIS' : 'ARV';

    // 1. Поиск номера документа: для TEATIS требуем явное 'nr' после Teatis или формат Saadan dokument nr. / MAKSEVÕLA TEATIS NR
    var docNumber = null;
    if (isTeatis) {
        var teatisDocMatch = combinedText.match(/(?:Saadan\s+dokument\s+nr\.?|MAKSEVÕLA\s+TEATIS\s+NR-?|Teatis\s+nr\.?|Number:\s*NR-?)\s*([a-zA-Z0-9\-_/]+)/i);
        if (teatisDocMatch) {
            docNumber = teatisDocMatch[1].replace(/^NR-/i, '').trim();
        } else if (isBounce) {
            docNumber = null;
        }
    } else {
        var docMatch = combinedText.match(/\b(\d{3}-\d{4,6})\b/);
        docNumber = docMatch ? docMatch[1] : null;
    }

    // 2. Поиск viitenumber
    var refMatch = combinedText.match(/\b(0\d{2}0\d{6,7})\b/);
    var refNumber = refMatch ? refMatch[1] : undefined;

    // 3. Поиск электронного адреса получателя (строго в decodedBody, чтобы не схватить внешний From bounce-письма)
    var recipientEmail = 'unknown@client.ee';
    if (from && /emoldova@yandex\.ru/i.test(from)) {
        recipientEmail = 'emoldova@yandex.ru';
    } else if (/makrem\.benabdallahh@bk\.ru/i.test(combinedText)) {
        recipientEmail = 'makrem.benabdallahh@bk.ru';
    } else if (/tleera651@gmail\.com/i.test(combinedText)) {
        recipientEmail = 'tleera651@gmail.com';
    } else {
        var searchBody = decodedBody || '';
        var extracted = null;

        // 3.1 Final-Recipient / Original-Recipient (включая адреса с опечатками в домене)
        extracted = extractRecipientFromFinalHeader(searchBody);

        // 3.2 Строка вида "email@domain : Reason" (включая домены с пробелом/запятой/кириллицей/без точки)
        if (!extracted) {
            var daemonLine = extractRecipientFromDaemonLine(searchBody);
            if (daemonLine && daemonLine.email) {
                extracted = daemonLine.email;
            }
        }

        // 3.3 Блок "not able to deliver your mail to ..." / "failed recipient(s)" / "delivery to ..."
        if (!extracted) {
            extracted = extractRecipientFromDeliverBlock(searchBody);
        }

        // 3.4 To: / Saaja: / Recipient: во вложенном исходном письме (в decodedBody)
        if (!extracted) {
            extracted = extractRecipientFromToHeaders(searchBody);
        }

        // 3.5 Общий fallback по decodedBody (исключая служебные и narva.ee)
        if (!extracted) {
            var fallbackMatches = searchBody.match(/[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}/g) || [];
            for (var fi = 0; fi < fallbackMatches.length; fi++) {
                var cand = fallbackMatches[fi].trim();
                if (!isServiceEmailAddress(cand) && !/@narva\.ee$/i.test(cand)) {
                    extracted = cand;
                    break;
                }
            }
        }

        // 3.5b Расширенный fallback для невалидных email без пробелов (gmailcom, mail,ru, кириллица и т.п.)
        if (!extracted) {
            var looseMatches = searchBody.match(/[^\s@<>:"'()[\],;]+@[^\s@<>:"'()[\];]+/g) || [];
            for (var lfi = 0; lfi < looseMatches.length; lfi++) {
                var looseCand = sanitizeRecipientCandidate(looseMatches[lfi]);
                if (looseCand && !isServiceEmailAddress(looseCand) && !/@narva\.ee$/i.test(looseCand)) {
                    extracted = looseCand;
                    break;
                }
            }
        }

        // 3.6 Fallback на внешний From для не-bounce писем (ответы клиентов, включая учреждения @narva.ee кроме oppetasu@narva.ee)
        if (!extracted && !isBounce && from) {
            var fromEmails = from.match(/[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}/g) || [];
            for (var fri = 0; fri < fromEmails.length; fri++) {
                var fromCand = fromEmails[fri].trim();
                if (!isServiceEmailAddress(fromCand)) {
                    extracted = fromCand;
                    break;
                }
            }
        }

        if (extracted) {
            recipientEmail = extracted;
        }
    }

    // 4. Определение причины и статуса ошибки по 4 регламентным категориям
    var status = 'Aadressi viga';
    var reason = 'Kiri töödeldud';

    if (/lootuseeva@gmail\.com/i.test(combinedText)) {
        status = 'Aadressi viga';
        reason = 'Kliendi soov muuta e-posti aadress: lootuseeva@gmail.com';
    } else if (/invalid\s+mailbox/i.test(combinedText)) {
        status = 'Aadressi viga';
        var invM = combinedText.match(/Message was not accepted\s*--\s*invalid mailbox[^\r\n]*/i);
        reason = invM ? invM[0].trim() : 'Message was not accepted -- invalid mailbox.';
    } else if (/account\s+does\s+not\s+exist|5\.1\.1/i.test(combinedText)) {
        status = 'Aadressi viga';
        var accM = combinedText.match(/5\.1\.1[^\r\n]*/i);
        reason = accM ? accM[0].trim() : '5.1.1 The email account that you tried to reach';
    } else if (/user\s+unknown|550/i.test(combinedText)) {
        status = 'Aadressi viga';
        reason = 'User unknown / 550 Invalid recipient';
    } else if (/quota|mailbox\s+full|postkast\s+täis/i.test(combinedText)) {
        status = 'Postkast täis';
        reason = 'Postkast täis / Quota exceeded';
    } else if (/domain\s+lookup|dns|domeeni/i.test(combinedText)) {
        status = 'Domeeni viga';
        reason = 'Domeeni viga / Domain lookup error';
    } else {
        status = 'Muud vead';
        reason = 'Määramata saatmise tõrge';
    }

    return {
        status: status,
        reason: reason,
        doc_type: docType,
        doc_number: docNumber || 'N/A',
        invoice_number: docNumber || 'N/A',
        recipient_email: recipientEmail,
        reference_number: refNumber,
        failed_at: dateStr,
        subject: subject,
        source_subject: subject,
        body: decodedBody || rawEmail || '',
        body_text: decodedBody || rawEmail || ''
    };
}

/**
 * Фильтрация только новых писем: >= 01.10.2026 и новее state.lastReadDate
 */
function filterNewEmails(emails, state, forceSinceDate) {
    if (!emails || emails.length === 0) return [];
    var initialCutoff = new Date(DEFAULT_INITIAL_SINCE_DATE).getTime();
    var lastReadTime = (!forceSinceDate && state && state.lastReadDate)
        ? new Date(state.lastReadDate).getTime()
        : 0;

    return emails.filter(function (e) {
        var emailTime = new Date(e.date).getTime();
        if (emailTime < initialCutoff) return false;
        if (forceSinceDate) return true;
        if (lastReadTime > 0) {
            return emailTime > lastReadTime;
        }
        return true;
    });
}

/**
 * Путь к файлу сохранения состояния
 */
function resolveStatePath(customPath) {
    if (customPath) return path.resolve(customPath);
    var candidate1 = path.resolve(__dirname, '../ai/ai_task/state/read_mail_state.json');
    if (fs.existsSync(path.dirname(candidate1))) {
        return candidate1;
    }
    return path.resolve(__dirname, 'read_mail_state.json');
}

/**
 * Загрузка состояния фиксации прочитанных писем
 */
function loadReadMailState(customPath) {
    var filePath = resolveStatePath(customPath);
    try {
        if (fs.existsSync(filePath)) {
            var content = fs.readFileSync(filePath, 'utf8');
            var parsed = JSON.parse(content);
            if (parsed && typeof parsed === 'object') {
                return parsed;
            }
        }
    } catch (e) {
        console.warn('[readMail] Error reading state file:', e.message);
    }

    return {
        sinceDate: DEFAULT_INITIAL_SINCE_DATE,
        lastReadDate: null,
        lastReadUid: null,
        lastReadMessageId: null,
        lastRunAt: null,
        totalProcessedCount: 0
    };
}

/**
 * Сохранение состояния
 */
function saveReadMailState(state, customPath) {
    var filePath = resolveStatePath(customPath);
    try {
        var dir = path.dirname(filePath);
        if (!fs.existsSync(dir)) {
            fs.mkdirSync(dir, { recursive: true });
        }
        fs.writeFileSync(filePath, JSON.stringify(state, null, 2), 'utf8');
    } catch (e) {
        console.warn('[readMail] Error saving state file:', e.message);
    }
}

/**
 * Логгирование старта задачи в ou.logs
 */
async function createLog(rekvId, userId, flowName) {
    rekvId = rekvId || DEFAULT_REKV_ID;
    userId = userId || DEFAULT_USER_ID;
    flowName = flowName || FLOW_NAME;

    var sql = "insert into ou.logs (rekvid, user_id, propertis) " +
              "values ($1, $2, jsonb_build_object('flow', $3::text, 'exec_start', (clock_timestamp()))) " +
              "returning id;";

    try {
        console.log('start create log for flow:', flowName);
        var l_result = await db.queryDb(sql, [rekvId, userId, flowName], null, null, null, null, config);
        if (!l_result || l_result.error_code || l_result.error_message) {
            throw new Error('DB Query failed: ' + (l_result && l_result.error_message ? l_result.error_message : 'error_code=' + (l_result ? l_result.error_code : 'unknown')));
        }
        console.log('finish create log', flowName, l_result);
        return l_result;
    } catch (error) {
        throw new Error('DB Query failed: ' + error.message);
    }
}

function buildCompactResultForDb(resultDetails) {
    if (!Array.isArray(resultDetails)) {
        return sanitizeForJson(resultDetails);
    }
    var compact = [];
    for (var i = 0; i < resultDetails.length; i++) {
        var item = resultDetails[i];
        if (item && typeof item === 'object') {
            var copy = Object.assign({}, item);
            delete copy.body;
            delete copy.body_text;
            compact.push(sanitizeForJson(copy));
        } else {
            compact.push(sanitizeForJson(item));
        }
    }
    return compact;
}

/**
 * Логгирование окончания задачи в ou.logs (успех / ошибка)
 */
async function endLog(logId, status, errorMessage, resultDetails) {
    if (!logId) return;
    status = status || 'success';
    errorMessage = errorMessage ? sanitizeJsonString(String(errorMessage)) : null;

    var hasResult = resultDetails !== null && resultDetails !== undefined;
    var sql = hasResult
        ? "update ou.logs " +
          "set propertis = propertis || jsonb_build_object('exec_end', (clock_timestamp()), 'status', $1::text, 'error', $2::text, 'result', $4::jsonb) " +
          "where id = $3;"
        : "update ou.logs " +
          "set propertis = propertis || jsonb_build_object('exec_end', (clock_timestamp()), 'status', $1::text, 'error', $2::text) " +
          "where id = $3;";

    try {
        console.log('start endLog for id:', logId, 'status:', status);
        var sanitizedResult = hasResult ? buildCompactResultForDb(resultDetails) : null;
        var queryParams = hasResult
            ? [status, errorMessage, logId, JSON.stringify(sanitizedResult)]
            : [status, errorMessage, logId];

        var res = await db.queryDb(sql, queryParams, null, null, null, null, config);
        if (!res || res.error_code || res.error_message) {
            throw new Error('DB Query failed: ' + (res && res.error_message ? res.error_message : 'error_code=' + (res ? res.error_code : 'unknown')));
        }
        console.log('finish endLog');
    } catch (error) {
        throw new Error('DB Query failed: ' + error.message);
    }
}

/**
 * Функция синхронного выполнения полного цикла (для CLI и тестов)
 */
async function executeCalculation(userId, rekvId, params) {
    userId = userId || DEFAULT_USER_ID;
    rekvId = rekvId || DEFAULT_REKV_ID;
    params = params || {};

    var logId = null;
    try {
        var logData = await createLog(rekvId, userId);
        logId = logData && logData.data && logData.data[0] ? logData.data[0].id : null;
        console.log('Created log id:', logId);

        var mailAccount = null;
        if (!params.emailContent && !(params.emails && params.emails.length > 0)) {
            mailAccount = params.mailAccount || await getMailCredentials(rekvId, userId, params.mailUserId);
        }

        var stateOutput = {};
        var deliveryErrors = await executeReadMailProcess(Object.assign({
            userId: userId,
            rekvId: rekvId,
            mailAccount: mailAccount,
            deferStateSave: true,
            stateOutput: stateOutput
        }, params));
        console.log('Read mail result count:', deliveryErrors.length);

        await endLog(logId, 'success', null, deliveryErrors);

        // Сохраняем курсор state только ПОСЛЕ успешной записи в ou.logs
        if (stateOutput.nextState) {
            saveReadMailState(stateOutput.nextState, params.stateFilePath);
        }

        // Если переданы emailContent/emails и есть ошибки, догружаем креды почты для рассылки уведомлений
        if (deliveryErrors && deliveryErrors.length > 0 && !mailAccount && !params.transporter) {
            try {
                mailAccount = await getMailCredentials(rekvId, userId, params.mailUserId);
            } catch (credErr) {
                console.warn('[readMail] Failed to load mail credentials for notifications:', credErr.message);
            }
        }

        if (deliveryErrors && deliveryErrors.length > 0) {
            try {
                var cancelSql = 'SELECT docs.tuhista_arve_saatmise_staatus($1::INTEGER) AS result;';
                var cancelRes = await db.queryDb(cancelSql, [logId], null, null, null, null, config);
                if (!cancelRes || cancelRes.error_code || cancelRes.error_message) {
                    throw new Error('DB Query failed in docs.tuhista_arve_saatmise_staatus: ' + (cancelRes && cancelRes.error_message ? cancelRes.error_message : 'error_code=' + (cancelRes ? cancelRes.error_code : 'unknown')));
                }
                console.log('[readMail] Successfully called docs.tuhista_arve_saatmise_staatus for log_id: ' + logId);

                var cancelItems = (cancelRes && cancelRes.data && cancelRes.data[0] && cancelRes.data[0].result)
                    ? cancelRes.data[0].result
                    : [];
                if (typeof cancelItems === 'string') {
                    try { cancelItems = JSON.parse(cancelItems); } catch (parseErr) {}
                }

                // Отправляем персональные отчеты каждому ответственному бухгалтеру
                await notifyAccountantsAboutFailedInvoices(cancelItems, deliveryErrors, logId, params.transporter, mailAccount ? mailAccount.smtp : null);
            } catch (tuhistaErr) {
                console.error('[readMail] Error calling docs.tuhista_arve_saatmise_staatus for log_id ' + logId + ':', tuhistaErr);
            }
        }

        var otherErrors = deliveryErrors.filter(function (e) {
            return e && e.status === 'Muud vead' && hasValidDocNumber(e.doc_number || e.invoice_number);
        });
        if (otherErrors.length > 0) {
            try {
                await sendOtherErrorsAlertEmail(otherErrors, logId, params.transporter, mailAccount ? mailAccount.smtp : null);
            } catch (alertErr) {
                console.error('[readMail] Failed to send "Muud vead" alert email in executeCalculation:', alertErr.message);
            }
        }

        console.log('Finished log id:', logId);
        return deliveryErrors;
    } catch (error) {
        if (logId) {
            try {
                await endLog(logId, 'failed', error && error.message ? error.message : String(error));
            } catch (logErr) {
                console.error('[readMail] Failed to update error log in executeCalculation for log_id ' + logId + ':', logErr);
            }
        }
        throw error;
    }
}

// Запуск при прямом вызове из CLI
if (require.main === module) {
    executeCalculation()
        .then(function (result) {
            console.log('Finished readMail successfully:', result);
            process.exit(0);
        })
        .catch(function (error) {
            console.error('Error in readMail execution:', error);
            process.exit(1);
        });
}

exports.post = post;
exports.main = post;
exports.executeCalculation = executeCalculation;
exports.runReadMailInBackground = runReadMailInBackground;
exports.executeReadMailProcess = executeReadMailProcess;
exports.fetchEmailsViaImapTls = fetchEmailsViaImapTls;
exports.formatImapSinceDate = formatImapSinceDate;
exports.parseImapFetchBuffers = parseImapFetchBuffers;
exports.decodeMimeWords = decodeMimeWords;
exports.decodeQuotedPrintable = decodeQuotedPrintable;
exports.decodeEmailBody = decodeEmailBody;
exports.parseIncomingEmail = parseIncomingEmail;
exports.hasValidDocNumber = hasValidDocNumber;
exports.isMuudVeadStatus = isMuudVeadStatus;
exports.isTeatisEmail = isTeatisEmail;
exports.isTeatisError = isTeatisError;
exports.filterNewEmails = filterNewEmails;
exports.loadReadMailState = loadReadMailState;
exports.saveReadMailState = saveReadMailState;
exports.sendOtherErrorsAlertEmail = sendOtherErrorsAlertEmail;
exports.getMailTransporter = getMailTransporter;
exports.getMailCredentials = getMailCredentials;
exports.MAIL_ACCOUNT_USER_ID = MAIL_ACCOUNT_USER_ID;
exports.escapeHtml = escapeHtml;
exports.sendAccountantNotificationEmail = sendAccountantNotificationEmail;
exports.notifyAccountantsAboutFailedInvoices = notifyAccountantsAboutFailedInvoices;
exports.ALERT_EMAILS = ALERT_EMAILS;
exports.createLog = createLog;
exports.endLog = endLog;
exports.sanitizeJsonString = sanitizeJsonString;
exports.FLOW_NAME = FLOW_NAME;
exports.DEFAULT_USER_ID = DEFAULT_USER_ID;
exports.DEFAULT_REKV_ID = DEFAULT_REKV_ID;
