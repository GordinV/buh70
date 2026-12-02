'use strict';

const db = require('../libs/db');
db.queryDb = jest.fn();

const importEarved = require('../routes/raama/importEarved');

const mockMailer = {
    escapeHtml: importEarved.deps.sendFinBitReport.escapeHtml,
    BLOCKED_EMAILS: importEarved.deps.sendFinBitReport.BLOCKED_EMAILS,
    isBlockedEmail: importEarved.deps.sendFinBitReport.isBlockedEmail,
    getUserMailAccount: jest.fn(),
    getRobotSmtpConfig: jest.fn(),
    sendHtmlEmail: jest.fn()
};
importEarved.deps.sendFinBitReport = mockMailer;

const makeRes = () => ({
    send: jest.fn().mockReturnThis(),
    status: jest.fn().mockReturnThis()
});

const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const inv = (number, asutusid, bpm) => ({
    id: 0,
    data: Object.assign(
        {number: number, asutusid: asutusid},
        bpm ? {bpm: bpm} : {}
    )
});

describe('importEarved unit tests', () => {
    beforeEach(() => {
        jest.clearAllMocks();
        db.queryDb.mockReset();
        mockMailer.getUserMailAccount.mockReset();
        mockMailer.getRobotSmtpConfig.mockReset();
        mockMailer.sendHtmlEmail.mockReset();
    });

    test('Частичный импорт: счета с отсутствующим контр-агентом пропускаются, остальные уходят в docs.sp_loe_earved', async () => {
        const req = {query: {}, body: {user_id: 11770, rekv_id: 63, log_id: 400}, params: {}};
        const res = makeRes();

        db.queryDb
            // 0. createLog (flow = docs.sp_loe_earved)
            .mockReturnValueOnce(Promise.resolve({data: [{id: 600}]}))
            // 1. findSourceLogId по log_id (лог getEarved)
            .mockReturnValueOnce(Promise.resolve({data: [{id: 400, flow: 'getEarved', source_log_id: null}]}))
            // 2. readSourceLog: счета и список отсутствующих контр-агентов (changes)
            .mockReturnValueOnce(Promise.resolve({
                data: [{
                    arved: [{rekvId: 63, userId: 11770, count: 2, arved: [inv('N1', 111), inv('N2', 222)]}],
                    changes: [{puuduvad_asutused: '222', vastutav_isik: 'x', email: 'a@b.ee'}]
                }]
            }))
            // 3. docs.sp_loe_earved для батча
            .mockReturnValueOnce(Promise.resolve({
                data: [{error_code: 0, result: 1, error_message: 'Arve nr.N1 importeeritud (id: 55)'}]
            }))
            // 4. endLog
            .mockReturnValueOnce(Promise.resolve({data: []}));

        await importEarved.main(req, res);

        expect(res.status).toHaveBeenCalledWith(200);
        expect(res.send).toHaveBeenCalledWith(
            expect.objectContaining({
                status: 200,
                result: 1,
                log_id: 600,
                data: expect.objectContaining({action: 'importEarved', status: 'STARTED', log_id: 600})
            })
        );

        await wait(50);

        // flow лога импорта сохранен прежним (используется docs.get_arve_kinnitaja)
        expect(db.queryDb.mock.calls[0][1]).toEqual([63, 11770, 'docs.sp_loe_earved']);

        // в процедуру ушел только счет N1 (контр-агент 222 пропущен)
        expect(db.queryDb.mock.calls[3][0]).toContain('docs.sp_loe_earved');
        expect(db.queryDb.mock.calls[3][1][0]).toBe(11770);
        expect(db.queryDb.mock.calls[3][1][1]).toContain('N1');
        expect(db.queryDb.mock.calls[3][1][1]).not.toContain('N2');

        // endLog: success, пропущенные счета и рег.коды в result, сообщение содержит id документов (для get_arve_kinnitaja)
        expect(db.queryDb.mock.calls[4][1][0]).toBe('success');
        const resultJson = JSON.parse(db.queryDb.mock.calls[4][1][2]);
        expect(resultJson.totalFetched).toBe(2);
        expect(resultJson.totalImported).toBe(1);
        expect(resultJson.totalSkipped).toBe(1);
        expect(resultJson.skipped).toEqual([{number: 'N2', asutusid: '222', rekvId: 63}]);
        expect(resultJson.missing).toEqual(['222']);
        expect(resultJson.invoiceNumbers).toEqual(['N1']);
        expect(resultJson.source_log_id).toBe(400);
        expect(db.queryDb.mock.calls[4][1][3]).toContain('(id: 55)');
        expect(db.queryDb.mock.calls[4][1][3]).toContain('Vahele jäetud 1 arvet');
        expect(db.queryDb.mock.calls[4][1][4]).toBe(600);
    });

    test('Все контр-агенты отсутствуют: процедура не вызывается, лог закрывается success с 0 импортированных', async () => {
        const req = {query: {}, body: {user_id: 11770, log_id: 400}, params: {}};
        const res = makeRes();

        db.queryDb
            .mockReturnValueOnce(Promise.resolve({data: [{id: 601}]})) // createLog
            .mockReturnValueOnce(Promise.resolve({data: [{id: 400, flow: 'getEarved', source_log_id: null}]}))
            .mockReturnValueOnce(Promise.resolve({
                data: [{
                    arved: [{rekvId: 63, userId: 11770, count: 1, arved: [inv('N2', 222)]}],
                    changes: [{puuduvad_asutused: '222'}]
                }]
            }))
            .mockReturnValueOnce(Promise.resolve({data: []})); // endLog

        await importEarved.main(req, res);
        await wait(50);

        expect(db.queryDb).toHaveBeenCalledTimes(4);
        expect(db.queryDb.mock.calls[3][1][0]).toBe('success');
        const resultJson = JSON.parse(db.queryDb.mock.calls[3][1][2]);
        expect(resultJson.totalImported).toBe(0);
        expect(resultJson.totalSkipped).toBe(1);
        expect(resultJson.missing).toEqual(['222']);
    });

    test('Нет лога getEarved: штатный успех, процедура не вызывается', async () => {
        const req = {query: {}, body: {user_id: 11770}, params: {}};
        const res = makeRes();

        db.queryDb
            .mockReturnValueOnce(Promise.resolve({data: [{id: 602}]})) // createLog
            .mockReturnValueOnce(Promise.resolve({data: []})) // поиск последнего лога getEarved
            .mockReturnValueOnce(Promise.resolve({data: []})); // endLog

        await importEarved.main(req, res);
        await wait(50);

        expect(db.queryDb).toHaveBeenCalledTimes(3);
        expect(db.queryDb.mock.calls[2][1][0]).toBe('success');
        const resultJson = JSON.parse(db.queryDb.mock.calls[2][1][2]);
        expect(resultJson.totalImported).toBe(0);
        expect(resultJson.source_log_id).toBeNull();
    });

    test('Ошибка docs.sp_loe_earved: лог закрывается failed', async () => {
        const req = {query: {}, body: {user_id: 11770, log_id: 400}, params: {}};
        const res = makeRes();

        db.queryDb
            .mockReturnValueOnce(Promise.resolve({data: [{id: 603}]})) // createLog
            .mockReturnValueOnce(Promise.resolve({data: [{id: 400, flow: 'getEarved', source_log_id: null}]}))
            .mockReturnValueOnce(Promise.resolve({
                data: [{
                    arved: [{rekvId: 63, userId: 11770, count: 1, arved: [inv('N1', 111)]}],
                    changes: []
                }]
            }))
            .mockReturnValueOnce(Promise.resolve({data: [{error_code: 1, result: 0, error_message: 'Viga: test'}]}))
            .mockReturnValueOnce(Promise.resolve({data: []})); // endLog failed

        await importEarved.main(req, res);
        await wait(50);

        expect(db.queryDb.mock.calls[4][1][0]).toBe('failed');
        expect(db.queryDb.mock.calls[4][1][1]).toContain('Viga: test');
    });

    const runWithProcedureRow = async (row, logId, recipientRows, sourceInvoices) => {
        const req = {query: {}, body: {user_id: 11770, log_id: 400}, params: {}};
        const res = makeRes();
        const arvedList = sourceInvoices || [inv('N1', 111), inv('N2', 112)];
        const hasErrors = row && Number(row.error_code || 0) === 0 && Array.isArray(row.errors) && row.errors.length > 0;

        db.queryDb
            .mockReturnValueOnce(Promise.resolve({data: [{id: logId}]})) // 0: createLog
            .mockReturnValueOnce(Promise.resolve({data: [{id: 400, flow: 'getEarved', source_log_id: null}]})) // 1: findSourceLogId
            .mockReturnValueOnce(Promise.resolve({
                data: [{
                    arved: [{rekvId: 63, userId: 11770, count: arvedList.length, arved: arvedList}],
                    changes: []
                }]
            })) // 2: readSourceLog
            .mockReturnValueOnce(Promise.resolve({data: [row]})); // 3: docs.sp_loe_earved

        if (hasErrors) {
            // 4: resolveImportErrorRecipients
            db.queryDb.mockReturnValueOnce(Promise.resolve({data: recipientRows || []}));
        }
        // endLog (4 без ошибок, 5 при наличии ошибок)
        db.queryDb.mockReturnValueOnce(Promise.resolve({data: []}));

        await importEarved.main(req, res);
        await wait(50);
        const lastCallIdx = db.queryDb.mock.calls.length - 1;
        return db.queryDb.mock.calls[lastCallIdx][1];
    };

    test('Частичный успех: один счет с ошибкой, другой импортирован -> success, imported и errors в result', async () => {
        const params = await runWithProcedureRow({
            error_code: 0,
            result: 1,
            error_message: 'Arve nr.N1 importeeritud (id: 55); Arve nr.N2 viga: asutus ei leidnud; ',
            imported: [{doc_id: 55, number: 'N1', rekv_id: 63}],
            errors: [{number: 'N2', asutusid: '112', error: 'Viga: asutus ei leidnud'}]
        }, 610);

        expect(params[0]).toBe('success');
        const resultJson = JSON.parse(params[2]);
        expect(resultJson.totalImported).toBe(1);
        expect(resultJson.totalFailed).toBe(1);
        expect(resultJson.imported).toEqual([{doc_id: 55, number: 'N1', rekv_id: 63}]);
        expect(resultJson.errors[0].number).toBe('N2');
        expect(params[5]).toBeNull(); // retryable не пишется при success
    });

    test('Все счета с ошибкой (0 импортированных) -> failed, retryable=false', async () => {
        const params = await runWithProcedureRow({
            error_code: 0,
            result: 0,
            error_message: 'viga',
            imported: [],
            errors: [{number: 'N1', error: 'x'}, {number: 'N2', error: 'y'}]
        }, 611);

        expect(params[0]).toBe('failed');
        expect(params[1]).toContain('vigu: 2');
        expect(JSON.parse(params[2]).totalFailed).toBe(2);
        expect(JSON.parse(params[5])).toEqual({retryable: false});
    });

    test('Исключение (БД недоступна) -> failed, retryable=true; Puudub õigused -> retryable=false', async () => {
        const params = await runWithProcedureRow({error_code: 5, result: 0, error_message: 'connection reset'}, 612);
        expect(params[0]).toBe('failed');
        expect(JSON.parse(params[5])).toEqual({retryable: true});

        db.queryDb.mockReset();
        const params2 = await runWithProcedureRow({error_code: 4, result: 0, error_message: 'Puudub õigused'}, 613);
        expect(params2[0]).toBe('failed');
        expect(JSON.parse(params2[5])).toEqual({retryable: false});
    });

    describe('Уведомления об ошибках импорта акцептанту FinBit (агентский путь)', () => {
        const smtpStub = {
            host: 'mail.narva.ee',
            port: 25,
            secure: false,
            auth: {user: 'palk', pass: 'secret'},
            from: 'palk@narva.ee'
        };

        test('Частичный импорт (7 ок, 1 с ошибкой 10577940): отправляет письмо акцептанту из BPM и фиксирует error_notifications в result', async () => {
            mockMailer.getUserMailAccount.mockReturnValueOnce(Promise.resolve({smtp: smtpStub}));
            mockMailer.sendHtmlEmail.mockReturnValueOnce(Promise.resolve({
                messageId: '<err-10577940@narva.ee>',
                response: '250 2.0.0 Ok'
            }));

            const sourceInvoices = [
                inv('10577939', 10137319),
                inv('10577940', 10137319, [
                    {kpv: '2026-12-01', isik: 'NATALJA NETŠAJEVA', rolli: 'creator'},
                    {kpv: '2026-12-01 11:00:00', isik: 'ANNA ZUBOVA', rolli: 'VERIFIED'},
                    {kpv: '2026-12-01 14:20:00', isik: 'JELENA VEREŠTŠAGINA', rolli: 'VERIFIED'}
                ])
            ];

            // Даже если SQL вернул ошибку без raamatupidaja, loeEarved обогащает её из BPM исходного батча
            const params = await runWithProcedureRow(
                {
                    error_code: 0,
                    result: 1,
                    error_message: 'Arve nr.10577939 importeeritud (id: 901); Arve nr.10577940 viga: Viga Db:550000 Kr:201000 puudub eelarve koodid: Eelarve; ',
                    imported: [{doc_id: 901, number: '10577939', rekv_id: 106}],
                    errors: [{
                        number: '10577940',
                        asutusid: '10137319',
                        error: 'Viga Db:550000 Kr:201000 puudub eelarve koodid: Eelarve'
                    }]
                },
                620,
                [{
                    idx: 0,
                    email: 'jelena.verestsagina@narva.ee',
                    matched_isik: 'JELENA VEREŠTŠAGINA',
                    asutus_nimetus: 'Narva Kesklinna Kool',
                    hankija_nimetus: 'Infotark AS'
                }],
                sourceInvoices
            );

            // Проверяем SQL-запрос поиска получателя (CTE + LEFT JOIN LATERAL + список кандидатов BPM + фильтр BLOCKED_EMAILS)
            const recipientSql = db.queryDb.mock.calls[4][0];
            const recipientSqlParams = db.queryDb.mock.calls[4][1];
            expect(recipientSql).toContain('LEFT JOIN LATERAL');
            expect(recipientSql).toContain("translate(upper(btrim(u.ametnik)), 'ŠŽÕÄÖÜšžõäöü', 'SZOAOUSZOAOU')");
            expect(recipientSqlParams[1]).toEqual(['vigane@narva.ee']);
            const passedItems = JSON.parse(recipientSqlParams[0]);
            expect(passedItems[0].candidates).toEqual([
                'JELENA VEREŠTŠAGINA',
                'ANNA ZUBOVA',
                'NATALJA NETŠAJEVA'
            ]);

            // Письмо ушло акцептанту с деталями ошибки
            expect(mockMailer.sendHtmlEmail).toHaveBeenCalledTimes(1);
            const mailCall = mockMailer.sendHtmlEmail.mock.calls[0];
            expect(mailCall[0]).toBe('jelena.verestsagina@narva.ee');
            expect(mailCall[1]).toBe('Teavitus: e-arvete impordi viga (1 tk)');
            expect(mailCall[2]).toContain('10577940');
            expect(mailCall[2]).toContain('Infotark AS (10137319)');
            expect(mailCall[2]).toContain('Narva Kesklinna Kool');
            expect(mailCall[2]).toContain('Viga Db:550000 Kr:201000 puudub eelarve koodid: Eelarve');
            expect(mailCall[3]).toContain('10577940');
            expect(mailCall[4]).toBe(smtpStub);

            // В result лога docs.sp_loe_earved сохранены error_notifications
            expect(params[0]).toBe('success');
            const resultJson = JSON.parse(params[2]);
            expect(resultJson.error_notifications).toEqual([
                expect.objectContaining({
                    email: 'jelena.verestsagina@narva.ee',
                    raamatupidaja: 'JELENA VEREŠTŠAGINA',
                    invoicesCount: 1,
                    numbers: ['10577940'],
                    success: true,
                    messageId: '<err-10577940@narva.ee>'
                })
            ]);
        });

        test('0 импортированных + 2 ошибки у разных бухгалтеров разных учреждений -> персональные письма каждому и failed лог', async () => {
            mockMailer.getUserMailAccount.mockReturnValueOnce(Promise.reject(new Error('mail_password_missing')));
            mockMailer.getRobotSmtpConfig.mockReturnValueOnce(Promise.resolve(smtpStub));
            mockMailer.sendHtmlEmail
                .mockReturnValueOnce(Promise.resolve({messageId: '<m-1>', response: '250 OK'}))
                .mockReturnValueOnce(Promise.resolve({messageId: '<m-2>', response: '250 OK'}));

            const params = await runWithProcedureRow(
                {
                    error_code: 0,
                    result: 0,
                    error_message: 'viga',
                    imported: [],
                    errors: [
                        {number: 'INV-A', asutusid: '111', rekv_id: 106, raamatupidaja: 'Jelena V', error: 'Puudub eelarve'},
                        {number: 'INV-B', asutusid: '222', rekv_id: 72, raamatupidaja: 'Mari M', error: 'TP kood ei ole kehtiv'}
                    ]
                },
                621,
                [
                    {idx: 0, email: 'jelena@narva.ee', matched_isik: 'Jelena V', asutus_nimetus: 'Kool A', hankija_nimetus: 'Firma 1'},
                    {idx: 1, email: 'mari@narva.ee', matched_isik: 'Mari M', asutus_nimetus: 'Kool B', hankija_nimetus: 'Firma 2'}
                ],
                [inv('INV-A', 111), inv('INV-B', 222)]
            );

            // Fallback SMTP на робота при отсутствии пароля у userId
            expect(mockMailer.getRobotSmtpConfig).toHaveBeenCalledWith(106);

            // Два отдельных письма: каждый получает ТОЛЬКО свой счет
            expect(mockMailer.sendHtmlEmail).toHaveBeenCalledTimes(2);
            expect(mockMailer.sendHtmlEmail.mock.calls[0][0]).toBe('jelena@narva.ee');
            expect(mockMailer.sendHtmlEmail.mock.calls[0][2]).toContain('INV-A');
            expect(mockMailer.sendHtmlEmail.mock.calls[0][2]).not.toContain('INV-B');

            expect(mockMailer.sendHtmlEmail.mock.calls[1][0]).toBe('mari@narva.ee');
            expect(mockMailer.sendHtmlEmail.mock.calls[1][2]).toContain('INV-B');
            expect(mockMailer.sendHtmlEmail.mock.calls[1][2]).not.toContain('INV-A');

            // Лог закрыт как failed (retryable=false), но уведомления уже отправлены!
            expect(params[0]).toBe('failed');
            expect(JSON.parse(params[5])).toEqual({retryable: false});
            const resultJson = JSON.parse(params[2]);
            expect(resultJson.error_notifications).toHaveLength(2);
            expect(resultJson.error_notifications.every((n) => n.success === true)).toBe(true);
        });

        test('Адрес-заглушка vigane@narva.ee и сбой SMTP не роняют runImportInBackground', async () => {
            mockMailer.getUserMailAccount.mockReturnValueOnce(Promise.resolve({smtp: smtpStub}));
            mockMailer.sendHtmlEmail.mockReturnValueOnce(Promise.reject(new Error('connect ETIMEDOUT')));

            const params = await runWithProcedureRow(
                {
                    error_code: 0,
                    result: 1,
                    error_message: 'ok + err',
                    imported: [{doc_id: 10, number: 'OK-1', rekv_id: 63}],
                    errors: [
                        {number: 'BLOCKED-1', asutusid: '111', rekv_id: 63, error: 'Err 1'},
                        {number: 'FAIL-SMTP-2', asutusid: '222', rekv_id: 63, error: 'Err 2'}
                    ]
                },
                622,
                [
                    {idx: 0, email: 'vigane@narva.ee', matched_isik: null, asutus_nimetus: 'LK', hankija_nimetus: 'F1'},
                    {idx: 1, email: 'real@narva.ee', matched_isik: 'Real User', asutus_nimetus: 'LK', hankija_nimetus: 'F2'}
                ],
                [inv('OK-1', 100), inv('BLOCKED-1', 111), inv('FAIL-SMTP-2', 222)]
            );

            // На vigane@narva.ee отправка не вызывается, вызывается только для real@narva.ee
            expect(mockMailer.sendHtmlEmail).toHaveBeenCalledTimes(1);
            expect(mockMailer.sendHtmlEmail.mock.calls[0][0]).toBe('real@narva.ee');

            // Лог импорта успешно закрыт, ошибки отправки зафиксированы в error_notifications
            expect(params[0]).toBe('success');
            const resultJson = JSON.parse(params[2]);
            expect(resultJson.error_notifications).toEqual([
                expect.objectContaining({email: null, numbers: ['BLOCKED-1'], success: false, error: 'Recipient email is missing'}),
                expect.objectContaining({email: 'real@narva.ee', numbers: ['FAIL-SMTP-2'], success: false, error: 'connect ETIMEDOUT'})
            ]);
        });
    });

    test('splitByMissingAsutus делит счета по всем батчам и обрабатывает пустой asutusid', () => {
        const split = importEarved.splitByMissingAsutus(
            [
                {rekvId: 63, userId: 1, arved: [inv('A', 111), inv('B', 222)]},
                {rekvId: 119, userId: 2, arved: [inv('C', 222), inv('D', '')]}
            ],
            {'222': true}
        );
        expect(split.totalFetched).toBe(4);
        expect(split.skipped.map((s) => s.number)).toEqual(['B', 'C']);
        expect(split.batches).toHaveLength(2);
        expect(split.batches[0].json.map((i) => i.data.number)).toEqual(['A']);
        expect(split.batches[1].json.map((i) => i.data.number)).toEqual(['D']);
    });
});
