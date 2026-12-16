DROP FUNCTION IF EXISTS palk.sp_salvesta_palk_oper(JSON, INTEGER, INTEGER);

CREATE OR REPLACE FUNCTION palk.sp_salvesta_palk_oper(data JSON,
                                                      userid INTEGER,
                                                      user_rekvid INTEGER)
    RETURNS INTEGER AS
$BODY$

DECLARE
    oper_id                INTEGER;
    userName               TEXT;
    doc_id                 INTEGER = data ->> 'id';
    doc_data               JSON    = data ->> 'data';
    kas_lausend            BOOLEAN = coalesce((doc_data ->> 'kas_lausend') :: BOOLEAN, FALSE);
    doc_type_kood          TEXT    = 'PALK_OPER';
    doc_type_id            INTEGER = (
                                         SELECT
                                             id
                                         FROM
                                             libs.library
                                         WHERE
                                               ltrim(rtrim(upper(kood))) = ltrim(rtrim(upper(doc_type_kood)))
                                           AND library = 'DOK'
                                         LIMIT 1
                                     );
    doc_libid              INTEGER = doc_data ->> 'libid';
    doc_lepingid           INTEGER = doc_data ->> 'lepingid';
    doc_kpv                DATE    = doc_data ->> 'kpv';
    doc_summa              NUMERIC = doc_data ->> 'summa';
    doc_dokpropid          INTEGER = doc_data ->> 'dokpropid';
    doc_kood1              TEXT    = doc_data ->> 'kood1';
    doc_kood2              TEXT    = doc_data ->> 'kood2';
    doc_kood3              TEXT    = doc_data ->> 'kood3';
    doc_kood4              TEXT    = doc_data ->> 'kood4';
    doc_kood5              TEXT    = doc_data ->> 'kood5';
    doc_konto              TEXT    = doc_data ->> 'konto';
    doc_tp                 TEXT    = doc_data ->> 'tp';
    doc_tunnus             TEXT    = doc_data ->> 'tunnus';
    doc_tunnus_id          INTEGER = doc_data ->> 'tunnusid';
    doc_proj               TEXT    = doc_data ->> 'proj';
    doc_objekt             TEXT    = doc_data ->> 'objekt';
    doc_tulumaks           NUMERIC = doc_data ->> 'tulumaks';
    doc_sotsmaks           NUMERIC = doc_data ->> 'sotsmaks';
    doc_tootumaks          NUMERIC = doc_data ->> 'tootumaks';
    doc_pensmaks           NUMERIC = doc_data ->> 'pensmaks';
    doc_tulubaas           NUMERIC = doc_data ->> 'tulubaas';
    doc_tka                NUMERIC = doc_data ->> 'tka';
    doc_period             DATE    = doc_data ->> 'period';
    doc_pohjus             TEXT    = doc_data ->> 'pohjus';
    doc_pohjus_selg        TEXT    = doc_data ->> 'pohjus_selg'; -- пояснение к причине корректировки
    doc_paranduse_kpv      date    = doc_data ->> 'paranduse_kpv'; -- Корректирова (перерасчет , информация для расчета среднего)
    doc_tululiik           TEXT    = doc_data ->> 'tululiik';
    doc_muud               TEXT    = doc_data ->> 'muud';
    kas_arvesta_saldo      BOOLEAN = doc_data ->> 'kas_arvesta_saldo';
    kas_kontrollida_period BOOLEAN = doc_data ->> 'kas_kontrollida_period';
    doc_maksekpv_text      TEXT    = CASE
                                         WHEN (trim(doc_data ->> 'maksekpv')::TEXT)::TEXT = '' THEN null::TEXT
                                         ELSE ((doc_data ->> 'maksekpv')::TEXT) END;
    doc_maksekpv           DATE    = doc_maksekpv_text::DATE; -- дата декларирования , если выплаты будут в ином от начислений периоде
    doc_puudumise_id       integer = doc_data ->> 'puudumise_id'; -- ссылка на запись в регистре отсутствий
    doc_kas_ettemaks       boolean = coalesce((doc_data ->> 'kas_ettemaks')::boolean, false); -- для учета предоплат отпускных
    doc_ettemaksu_periood  date    = doc_data ->> 'ettemaksu_periood';
    doc_kohustuse_kpv      date    = doc_data ->> 'kohustuse_kpv'; -- дата наступления обязательсва. сохраним для проводок
    doc_ettemaksu_oper_ids jsonb   = doc_data -> 'ettemaksu_oper_ids';
    doc_alus_oper_ids      jsonb   = doc_data -> 'alus_oper_ids';
    doc_kas_eri_arvestus   boolean = doc_data ->> 'kas_eri_arvestus'; -- для разделения расчета налогов
    doc_lisa_selg          text    = doc_data ->> 'lisa_selg';
    new_history            JSONB;
    docs                   INTEGER[];
    l_params               JSON;
    l_result               INTEGER;
    is_import              BOOLEAN = data ->> 'import';
    l_props                JSONB;
    kas_arvestus           BOOLEAN = FALSE;
    v_palk_oper            RECORD;
    l_leping_ids           INTEGER[];
    l_lib_ids              INTEGER[]; -- для перерасчета налогов
    l_lib_id               INTEGER;
    l_taabel_id            integer; -- ссылка на табель, если такая есть
    l_umb_kpv              date; -- дата перерасчета
BEGIN

    SELECT
        kasutaja
    INTO userName
    FROM
        ou.userid u
    WHERE
          u.rekvid = user_rekvid
      AND u.id = userId;

    IF is_import IS NULL AND userName IS NULL
    THEN
        RAISE exception 'User not found %', user;
    END IF;


    IF (doc_id IS NULL)
    THEN
        doc_id = doc_data ->> 'id';
    END IF;

    IF doc_tunnus IS NULL AND doc_tunnus_id IS NOT NULL
    THEN
        -- передан ид признака
        doc_tunnus = (
                         SELECT
                             kood
                         FROM
                             libs.library
                         WHERE
                             id = doc_tunnus_id
                     );
    END IF;


    -- проверка на срок или статус признака
    if not exists
    (
        select id from libs.library where kood = doc_tunnus and rekvid = user_rekvid and status < 3
    ) then
        doc_tunnus = '';
    end if;

    if empty(doc_tunnus) and user_rekvid in (
                                                select
                                                    id
                                                from
                                                    ou.rekv
                                                where
                                                     id = 119
                                                  or parentid = 119
                                            ) then
        -- для отдела культуры только. проставим признак учреждения
        doc_tunnus = (
                         select
                             left(nimetus, 8) as tunnus
                         from
                             ou.rekv
                         where
                             id = user_rekvid
                         limit 1
                     );
    end if;


    IF doc_pohjus IS NOT NULL AND NOT empty(doc_pohjus) AND doc_summa > 0
    THEN
        -- корректировка
        RAISE EXCEPTION 'Korrigeerimised summa ainult < 0';
    END IF;

    -- контроль периода для модуля
    IF coalesce(kas_kontrollida_period, true) and
       NOT (ou.fnc_aasta_palk_kontrol(user_rekvid, doc_kpv, 'sp_salvesta_palk_oper'))
    THEN
        RAISE EXCEPTION 'Viga, periodi kontrol. palk kinni';
    END IF;

    IF doc_tululiik IS NULL AND doc_libid IN (
                                                 SELECT
                                                     id
                                                 FROM
                                                     com_palklib
                                                 WHERE
                                                       liik = 1
                                                   AND rekvid = user_rekvid
                                             )
    THEN
        -- не проставлен вид дохода
        doc_tululiik = (
                           SELECT
                               properties::JSONB ->> 'tululiik'
                           FROM
                               libs.library
                           WHERE
                                 rekvid = user_rekvid
                             AND id = doc_libid
                           LIMIT 1
                       );

    END IF;

    -- доп. данные
    IF doc_period IS NULL
    THEN
        -- нет периода корректировки , то не нужено и описание
        doc_pohjus_selg = NULL;
        doc_pohjus = NULL;
    END IF;

    if doc_maksekpv is not null then
        -- проверим на соответствие периода
        doc_maksekpv = case
                           when date(year(doc_maksekpv), month(doc_maksekpv), 1) =
                                date(year(doc_kpv), month(doc_kpv), 1) then null::date
                           else doc_maksekpv end;
    end if;


    -- kas ettemaks
    if coalesce(doc_id, 0) > 0 then
        select
            (properties ->> 'kas_ettemaks'):: boolean as kas_ettemaks
        into doc_kas_ettemaks
        from
            palk.palk_oper
        where
            parentid = doc_id;
    end if;

    l_props = (
                  SELECT
                      row_to_json(row)
                  FROM
                      (
                          SELECT
                              doc_pohjus_selg        AS pohjus_selg,
                              doc_objekt             as objekt,
                              doc_paranduse_kpv      as paranduse_kpv,
                              doc_maksekpv           as maksekpv,
                              doc_puudumise_id       as puudumise_id,
                              doc_kas_ettemaks       as kas_ettemaks,
                              doc_kohustuse_kpv      as kohustuse_kpv,
                              doc_ettemaksu_periood  as ettemaksu_periood,
                              doc_ettemaksu_oper_ids as ettemaksu_oper_ids,
                              doc_alus_oper_ids      as alus_oper_ids,
                              doc_kas_eri_arvestus   as kas_eri_arvestus,
                              doc_lisa_selg          as lisa_selg
                      ) row
              );


    -- вставка или апдейт docs.doc
    IF doc_id IS NULL OR doc_id = 0
    THEN

        IF (doc_summa = 0 AND doc_tulumaks = 0 AND doc_sotsmaks = 0 AND doc_tootumaks = 0 AND doc_pensmaks = 0 AND
            doc_tulubaas = 0 AND doc_tka = 0 or doc_kpv is null)
        THEN
            -- нулевая операция, нет смысла
--            RAISE NOTICE 'Kõik summad = 0';
            RETURN 0;
        END IF;

        SELECT
            row_to_json(row)
        INTO new_history
        FROM
            (
                SELECT
                    now()    AS created,
                    userName AS user
            ) row;

        INSERT INTO docs.doc (doc_type_id, history, rekvid, status)
        VALUES (doc_type_id, '[]' :: JSONB || new_history, user_rekvid, 1);
--        RETURNING id  INTO doc_id;

        SELECT currval('docs.doc_id_seq') INTO doc_id;

        INSERT INTO
            palk.palk_oper (parentid, rekvid, libid, lepingid, kpv, summa, doklausid,
                            kood1, kood2, kood3, kood4, kood5, konto, tp, tunnus, proj,
                            tulumaks, sotsmaks, tootumaks, pensmaks, tulubaas, tka, period, pohjus, tululiik,
                            ajalugu, muud, properties)

        VALUES
            (doc_id, user_rekvid, doc_libid, doc_lepingid, doc_kpv, doc_summa, doc_dokpropid,
             doc_kood1, doc_kood2, doc_kood3, doc_kood4, doc_kood5, doc_konto, doc_tp, doc_tunnus, doc_proj,
             doc_tulumaks, doc_sotsmaks, doc_tootumaks, doc_pensmaks,
             doc_tulubaas, doc_tka, doc_period, doc_pohjus, doc_tululiik,
             new_history, doc_muud, l_props)
        RETURNING id INTO oper_id;

    ELSE
        -- определим , это начисление или ?
        IF ((doc_tululiik IS NOT NULL AND NOT empty(doc_tululiik)) OR exists
        (
            SELECT
                id
            FROM
                com_palklib
            WHERE
                  liik = 1
              AND id = doc_libid
              AND rekvid = user_rekvid
        )
            )
        THEN
            -- делаем копию
            SELECT * INTO v_palk_oper FROM palk.palk_oper po WHERE po.parentid = doc_id LIMIT 1;
            IF exists
            (
                SELECT
                    id
                FROM
                    com_palklib
                WHERE
                      liik = 1
                  AND id = doc_libid
                  AND rekvid = user_rekvid
            )
            THEN
                -- проверяем были ли изменения на налогах
                -- tm
                IF v_palk_oper.tulumaks <> doc_tulumaks
                THEN
                    kas_arvestus = TRUE;

                    -- была правка ТМ
                    -- надо найти в карте ПН
                    l_lib_id = (
                                   SELECT
                                       pk.libid
                                   FROM
                                       palk.palk_kaart pk
                                   WHERE
                                         lepingid = doc_lepingid
                                     AND libid IN (
                                                      SELECT
                                                          id
                                                      FROM
                                                          libs.library l
                                                      WHERE
                                                            (l.properties::JSONB ->> 'liik')::INTEGER = 4
                                                        AND l.library = 'PALK'
                                                        AND l.rekvid = user_rekvid
                                                        AND l.status = 1
                                                      --id = 149054
                                                  )
                                     AND status = 1
                                   LIMIT 1
                               );

                    IF l_lib_id IS NOT NULL
                    THEN
                        l_lib_ids = array_append(l_lib_ids, l_lib_id);
                    END IF;
                END IF;

                --sm
                IF v_palk_oper.sotsmaks <> doc_sotsmaks
                THEN
                    kas_arvestus = TRUE;

                    -- была правка ТМ
                    -- надо найти в карте ПН
                    l_lib_id = (
                                   SELECT
                                       pk.libid
                                   FROM
                                       palk.palk_kaart pk
                                   WHERE
                                         lepingid = doc_lepingid
                                     AND libid IN (
                                                      SELECT
                                                          id
                                                      FROM
                                                          libs.library l
                                                      WHERE
                                                            (l.properties::JSONB ->> 'liik')::INTEGER = 5 -- sm
                                                        AND l.library = 'PALK'
                                                        AND l.rekvid = user_rekvid
                                                        AND l.status = 1
                                                      --id = 149054
                                                  )
                                     AND status = 1
                                   LIMIT 1
                               );

                    IF l_lib_id IS NOT NULL
                    THEN
                        l_lib_ids = array_append(l_lib_ids, l_lib_id);
                    END IF;
                END IF;

                --tki
                IF v_palk_oper.tootumaks <> doc_tootumaks
                THEN
                    kas_arvestus = TRUE;

                    -- была правка ТKI
                    -- надо найти в карте ПН
                    l_lib_id = (
                                   SELECT
                                       pk.libid
                                   FROM
                                       palk.palk_kaart pk
                                   WHERE
                                         lepingid = doc_lepingid
                                     AND libid IN (
                                                      SELECT
                                                          id
                                                      FROM
                                                          libs.library l
                                                      WHERE
                                                            (l.properties::JSONB ->> 'liik')::INTEGER = 7 -- tk
                                                        AND (l.properties::JSONB ->> 'asutusest')::INTEGER = 0 -- tki
                                                        AND l.library = 'PALK'
                                                        AND l.rekvid = user_rekvid
                                                        AND l.status = 1
                                                      --id = 149054
                                                  )
                                     AND status = 1
                                   LIMIT 1
                               );

                    IF l_lib_id IS NOT NULL
                    THEN
                        l_lib_ids = array_append(l_lib_ids, l_lib_id);
                    END IF;
                END IF;

                --tka

                IF v_palk_oper.tka <> doc_tka
                THEN
                    kas_arvestus = TRUE;

                    -- была правка ТKA
                    -- надо найти в карте ПН
                    l_lib_id = (
                                   SELECT
                                       pk.libid
                                   FROM
                                       palk.palk_kaart pk
                                   WHERE
                                         lepingid = doc_lepingid
                                     AND libid IN (
                                                      SELECT
                                                          id
                                                      FROM
                                                          libs.library l
                                                      WHERE
                                                            (l.properties::JSONB ->> 'liik')::INTEGER = 7 -- tk
                                                        AND (l.properties::JSONB ->> 'asutusest')::INTEGER = 1 -- tka
                                                        AND l.library = 'PALK'
                                                        AND l.rekvid = user_rekvid
                                                        AND l.status = 1
                                                      --id = 149054
                                                  )
                                     AND status = 1
                                   LIMIT 1
                               );

                    IF l_lib_id IS NOT NULL
                    THEN
                        l_lib_ids = array_append(l_lib_ids, l_lib_id);
                    END IF;
                END IF;


                --PM
                IF v_palk_oper.pensmaks <> doc_pensmaks
                THEN
                    kas_arvestus = TRUE;

                    -- была правка PM
                    -- надо найти в карте ПН
                    l_lib_id = (
                                   SELECT
                                       pk.libid
                                   FROM
                                       palk.palk_kaart pk
                                   WHERE
                                         lepingid = doc_lepingid
                                     AND libid IN (
                                                      SELECT
                                                          id
                                                      FROM
                                                          libs.library l
                                                      WHERE
                                                            (l.properties::JSONB ->> 'liik')::INTEGER = 8 -- pm
                                                        AND l.library = 'PALK'
                                                        AND l.rekvid = user_rekvid
                                                        AND l.status = 1
                                                      --id = 149054
                                                  )
                                     AND status = 1
                                   LIMIT 1
                               );

                    IF l_lib_id IS NOT NULL
                    THEN
                        l_lib_ids = array_append(l_lib_ids, l_lib_id);
                    END IF;
                END IF;

            END IF;
        END IF;


        SELECT
            row_to_json(row)
        INTO new_history
        FROM
            (
                SELECT
                    now()    AS updated,
                    userName AS user
            ) row;

        -- устанавливаем связи с документами

        -- получим связи документа
        SELECT
            docs_ids
        INTO docs
        FROM
            docs.doc
        WHERE
            id = doc_id;

        -- will check if arvId exists
        UPDATE docs.doc
        SET
            docs_ids   = docs,
            lastupdate = now(),
            history    = coalesce(history, '[]') :: JSONB || new_history
        WHERE
            id = doc_id;

        UPDATE palk.palk_oper
        SET
            kpv        = doc_kpv,
            libid      = doc_libid,
            lepingid   = doc_lepingid,
            summa      = doc_summa,
            doklausid  = doc_dokpropid,
            kood1      = doc_kood1,
            kood2      = doc_kood2,
            kood3      = doc_kood3,
            kood4      = doc_kood4,
            kood5      = doc_kood5,
            konto      = doc_konto,
            tp         = doc_tp,
            tunnus     = doc_tunnus,
            proj       = doc_proj,
            tulumaks   = doc_tulumaks,
            sotsmaks   = doc_sotsmaks,
            tootumaks  = doc_tootumaks,
            pensmaks   = doc_pensmaks,
            tulubaas   = doc_tulubaas,
            tka        = doc_tka,
            period     = doc_period,
            pohjus     = doc_pohjus,
            ajalugu    = new_history,
            muud       = doc_muud,
            properties = coalesce(properties, '{}'::jsonb) || l_props
        WHERE
            parentid = doc_id;
        --RETURNING id             INTO oper_id;

        IF kas_arvestus and l_lib_ids is not null and array_length(l_lib_ids, 1) > 0
        THEN
            -- были изменены налоги, делаем их перерасчет

            -- готовим параметры
            l_leping_ids = array_append(l_leping_ids, doc_lepingid);

            SELECT
                row_to_json(row)
            INTO l_params
            FROM
                (
                    SELECT
                        l_leping_ids  AS leping_ids,
                        l_lib_ids     AS lib_ids,
                        doc_kpv       AS kpv,
                        doc_dokpropid AS dokprop,
                        FALSE         AS is_delete_prev_oper
                ) row;

            PERFORM palk.gen_palkoper(userid, l_params:: JSON);

        END IF;

    END IF;

    -- если есть ссылка на табель, то сохраним ее тоже
    if doc_tululiik is not null then
        l_taabel_id = palk.get_palk_taabel_id(jsonb_build_object('palk_oper_id', doc_id));
        if l_taabel_id is not null then
            select
                get_last_day(make_date(t.aasta, t.kuu, 1)) as umb_kpv
            into l_umb_kpv
            from
                palk.palk_taabel1 t
            where
                id = l_taabel_id
            limit 1;

            if l_umb_kpv is not null and
               make_date(year(l_umb_kpv), month(l_umb_kpv), 1) = make_date(year(doc_kpv), month(doc_kpv), 1) then
                -- в текущем периоде, это не перерасчет прошлого месяца, а правку текущего
                l_umb_kpv = null;
            end if;

            update palk.palk_oper
            set
                properties = properties::jsonb || jsonb_build_object('taabel_id', l_taabel_id)
            where
                parentid = doc_id;

            if l_umb_kpv is not null then
                update palk.palk_oper
                set
                    properties = properties::jsonb || jsonb_build_object('paranduse_kpv', l_umb_kpv)
                where
                    parentid = doc_id;
            end if;
        end if; -- doc_tululiik is not null
    end if;

    -- расчет сальдо
    IF kas_arvesta_saldo IS NULL OR (kas_arvesta_saldo)
    THEN
        PERFORM palk.sp_update_palk_jaak(doc_kpv::DATE, doc_lepingid::INTEGER);
    END IF;
    -- вставка в таблицы документа

    -- контировка
    IF kas_lausend
    THEN

        SELECT
            row_to_json(row)
        INTO l_params
        FROM
            (
                SELECT doc_id AS id
            ) row;

        SELECT
            result
        INTO l_result
        FROM
            palk.gen_lausend_palk(userid, l_params)
        limit 1;
    END IF;

    RETURN doc_id;

END ;
$BODY$
    LANGUAGE plpgsql
    VOLATILE
    COST 100;


GRANT EXECUTE ON FUNCTION palk.sp_salvesta_palk_oper(JSON, INTEGER, INTEGER) TO dbkasutaja;
GRANT EXECUTE ON FUNCTION palk.sp_salvesta_palk_oper(JSON, INTEGER, INTEGER) TO dbpeakasutaja;

/*
SELECT palk.sp_salvesta_palk_oper('{"id":0,"data":{"alus_oper_ids":null,"alus_oper_ids1":null,"asutusest":0,"bpm":null,"created":"26.07.2025 07:07:24","doc":"","docs_ids":"","doc_type_id":"PALK_OPER","dokprop":"palgaarvestus","dokpropid":846,"ettemaksu_oper_ids":null,"ettemaksu_periood":null,"id":0,"journalid":null,"kas_ettemaks":"0","kas_lausend":1,"konto":"50010305","kood1":"01112","kood2":"LE-P","kood3":null,"kood4":null,"kood5":"5001","koostaja":"","korr_konto":"202000","kpv":"20250228","lastupdate":"26.07.2025 07:07:24","lausend":null,"lepingid":28310,"libid":150551,"liik":1,"maksekpv":null,"muud":"0.0000\/\rTKI arvestus:0.00*0.0160*1.60*1\rPM arvestus:0.00*0.0600*1*1\rSM arvestus:0.00*0.3300*1\rTKA arvestus:0.00*0.0080\rTM arvestus:0.00\r Käsi arvestus või ümardamine\rTKI arvestus:1200.00*0.0160*1.60*1\rPM arvestus:1200.00*0.0600*1*1\rSM arvestus:1200.00*0.3300*1\rTKA arvestus:1200.00*0.0080\rTM arvestus:243.94\r","objekt":null,"paranduse_kpv":null,"parentid":30984,"pensmaks":72,"period":null,"pohjus":null,"pohjus_selg":null,"proj":"","puudumise_id":null,"rekvid":null,"sotsmaks":396,"status":"","summa":1200,"tka":9.60,"tootumaks":19.20,"tp":"800699","tulubaas":0,"tululiik":null,"tulumaks":243.94,"tunnus":""}}',
 2477, 63);

select * from ou.userid where rekvid = 125 and kasutaja = 'vlad'


select * from ou.userid where rekvid = 63 and kasutaja = 'vlad'


*/
