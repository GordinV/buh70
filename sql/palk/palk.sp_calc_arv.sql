DROP FUNCTION IF EXISTS palk.sp_calc_arv(params JSONB);
DROP FUNCTION IF EXISTS palk.sp_calc_arv(INTEGER, params JSON);
--DROP FUNCTION IF EXISTS palk.sp_calc_arv_(INTEGER, params JSON);

CREATE OR
    REPLACE FUNCTION palk.sp_calc_arv(IN user_id INTEGER, IN params JSON,
                                       OUT selg TEXT,
                                       OUT tki NUMERIC,
                                       OUT tka NUMERIC,
                                       OUT tm NUMERIC,
                                       OUT tm_kokku NUMERIC,
                                       OUT pm NUMERIC,
                                       OUT sm NUMERIC,
                                       OUT summa NUMERIC,
                                       OUT mvt NUMERIC(14, 4),
                                       OUT mvt_kokku NUMERIC(14, 4),
                                       OUT error_code INTEGER,
                                       OUT result INTEGER,
                                       out alus_oper_ids jsonb,
                                       OUT error_message TEXT,
                                       out umb_kpv date,
                                       OUT data JSONB)
    LANGUAGE plpgsql
AS
$$
DECLARE
    l_lepingid            INTEGER         = params ->> 'lepingid';
    l_libid               INTEGER         = params ->> 'libid';
    l_kpv                 DATE            = coalesce((params ->> 'kpv') :: DATE, current_date);
    l_alus_summa          NUMERIC         = params ->> 'alus_summa'; -- для расчета налогов
    l_used_mvt            NUMERIC         = params ->> 'mvt'; -- для учета применненого необлагаемого
    is_umardamine         BOOLEAN         = coalesce((params ->> 'umardamine')::BOOLEAN, FALSE); -- если истина, то это округление
    is_percent            BOOLEAN         = coalesce((params ->> 'is_percent') :: BOOLEAN,
                                                     TRUE); -- kas pk summa percentis (100%)
    l_palk_summa          NUMERIC         = coalesce((params ->> 'palk') :: NUMERIC, 0);
    l_pk_summa            NUMERIC         = coalesce((params ->> 'summa') :: NUMERIC, CASE
                                                                                          WHEN is_percent
                                                                                              THEN 100
                                                                                          ELSE l_palk_summa END);
    is_alimentid          BOOLEAN         = coalesce((params ->> 'alimentid') :: BOOLEAN, FALSE); -- начисление алиментов
    l_tund                INTEGER         = params ->> 'tund'; -- tunni liik
    l_tunnid_kokku        NUMERIC         = params ->> 'tunnid_kokku'; -- tunnid taabeli jargi
    l_uletunnid_kokku     numeric         = 0; -- будем вычислять переработку, чтобы ее вычесть из отработанных часов

    l_tululiik            TEXT            = coalesce((params ->> 'tululiik') :: TEXT, '10');
    l_PM_maksustav        INTEGER         = coalesce((params ->> 'pm_maksustav') :: INTEGER, 1); -- является основой для ПН налога
    l_SM_maksustav        INTEGER         = coalesce((params ->> 'sm_maksustav') :: INTEGER, 1); -- облагается соц. налогом
    l_tasuliik            INTEGER         = array_position((enum_range(NULL :: PALK_TASU_LIIK)), 'ASTMEPALK');
    l_koormus             NUMERIC         = 100;
    kas_tavaline_tabel    boolean         = coalesce((
                                                         select
                                                             false
                                                         from
                                                             libs.library l
                                                         where
                                                               l.id = l_libid
                                                           and l.properties::jsonb ->> 'tabeli_tyyp' = 'PARANDUS'
                                                     )::boolean,
                                                     true); -- используем обычный или табель на исправление в расчетах
    tdperiod              DATE;
    l_hours               NUMERIC(20, 10) = 0;
    l_rate                NUMERIC(20, 10); -- bruttopalk
    lnBaas                NUMERIC(20, 10) = 0;
    ltEnter               TEXT            = '(r)'; -- перевод строки

    l_mvt_kokku           NUMERIC(14, 4)  = 0; -- mvt taotluse summa
    l_kasutatud_mvt       NUMERIC(14, 4)  = 0;
    l_isiku_mvt           NUMERIC(14, 4)  = 0; -- isiku kasutatud mvt

    l_PM_maar             NUMERIC(8, 2)   = 2; -- isiku PM määr, võib 0, 2,  4, 6%
    l_TKI_maar            NUMERIC(8, 2)   = 1.6;
    l_TKA_maar            NUMERIC(8, 2)   = 0.8;
    l_SM_maar             NUMERIC(8, 2)   = 33;
    l_TM_maar             NUMERIC(8, 2)   = 20;
    l_min_sots            INTEGER         = 0; -- kas arvesta min.sots.maks
    l_kuu_alg             DATE            = date(year(l_kpv), month(l_kpv), 01);
    l_kuu_lopp            DATE            = date(year(l_kpv), month(l_kpv), day(get_last_day(l_kpv)));
    l_round               NUMERIC         = 0.01;
    l_params              JSON;
    l_min_palk            NUMERIC         = 500;
    l_tulubaas            NUMERIC         = 0;
    l_pensionari_tulubaas NUMERIC         = 0;
    l_toopaev             NUMERIC         = 8;
    l_rekvid              INTEGER         = (
                                                select
                                                    tl.rekvid
                                                from
                                                    palk.tooleping tl
                                                where
                                                    id = l_lepingid
                                                limit 1
                                            );
    l_isik_id             INTEGER;
    l_isikukood           TEXT;
    l_kuupalk             INTEGER;
    l_tulud_kokku         NUMERIC; -- temp
    is_pm                 NUMERIC         = 1;
    is_tki                NUMERIC         = 1;
    doc_ids               INTEGER[];
    l_tahtpaeva_tunnid    NUMERIC         = 0;
    l_work_days           INTEGER;
    kas_pensionar         BOOLEAN         = FALSE;
    v_palk_config         record;
    kas_projekt           BOOLEAN         = FALSE;
    l_tunnid              NUMERIC; -- для вявления часов по графику
    kas_umber_arvestus    boolean         = false; -- если перерасчет, то истина. Определяем по табелю и связанным с ним операциям
    l_umb_kpv             date            = (l_kpv) - interval '1 month'; -- дата табеля, если перерасчет
    l_taabel_id           integer; -- будет сохранять переменную на ид табеля
    KOIK_TUNNID           INTEGER         = 1; --'KÕIK '
    PAEVA_TUNNID          INTEGER         = 2; --'PÄEVAD'
    OHTU_TUNNID           INTEGER         = 3; -- 'ÕHTUL'
    OO_TUNNID             INTEGER         = 4; --'ÖÖSEL'
    PUHKE_TUNNID          INTEGER         = 5;--'PUHKUS'
    PUHAPAEVA_TUNNID      INTEGER         = 6;--'PÜHAPAEVAL'
    ULEAJA_TUNNID         INTEGER         = 7;--'ÜLEAJATÖÖ'
    LISATASU_OOTOO_EEST NUMERIC = 0.25; -- Если рабочее время приходится на ночное время (с 22.00 до 6.00 часов), работодатель выплачивает вознаграждение за труд в 1,25-кратном размере (не доплата 25%),
    LISATASU_RIIGIPUHADE_TOOTAMISE_EEST NUMERIC = 1; -- Если рабочее время приходится на государственный праздник, работодатель выплачивает за работу вознаграждение за труд в двукратном размере (не доплата 100%)
    LISATASU_ULETUNNITOO_EEST NUMERIC = 1.5; -- В случае возмещения сверхурочной работы в денежной форме работодатель выплачивает работнику вознаграждение за труд в полуторном размере (не доплата 50%).
    BEGIN

    -- уточняем ставки налогов

    IF l_lepingid IS NOT NULL
    then
        with
            projekted as (
                             select
                                 pl.*
                             from
                                 libs.proj_laiendus          pl
                                     inner join libs.library p on p.id = pl.proj_id
                             where
                                   leping_id = l_lepingid
                               and daterange((p.properties::JSONB ->> 'proj_alates')::DATE,
                                             (p.properties::JSONB ->> 'proj_kuni')::DATE) @> (l_kpv - 1)
                               and p.kood in (
                                                 select
                                                     l.properties::JSONB ->> 'proj'
                                                 from
                                                     palk.palk_kaart             pk
                                                         inner join libs.library l on l.id = pk.libid
                                                 where
                                                       pk.lepingid = l_lepingid
                                                   and pk.libid = l_libId
                                                   and l.properties::JSONB ->> 'proj' is not null
                                             )
            )
        SELECT
            t.toopaev,
            pc.minpalk,
            pc.tulubaas,
            pc.pensionari_tulubaas,
            coalesce(pc.tki, l_TKI_maar),
            coalesce(pc.tka, l_TKA_maar),
            coalesce(pc.tm, l_TM_maar),
            coalesce(pc.sm, l_SM_maar),
            t.rekvid,
            CASE
                WHEN t.algab > l_kuu_alg AND month(t.algab) = month(l_kpv) AND
                     year(t.algab) = year(l_kpv)
                    THEN t.algab
                ELSE l_kuu_alg END             as algab,
            CASE
                WHEN t.lopp IS NOT NULL AND t.lopp < l_kuu_lopp AND month(t.lopp) = month(l_kpv) AND
                     year(t.lopp) = year(l_kpv)
                    THEN t.lopp
                ELSE l_kuu_lopp END            as lopp,
            t.tasuliik,
            t.koormus,
--            t.palk,
            case
                when projekted.kuu_summa is not null then
                    palk.get_isiku_pohipalk(jsonb_build_object('leping_id', t.id,
                                                               'projekt_id', projekted.proj_id, 'seisuga', l_kpv,'kas_tavaline', kas_tavaline_tabel))

                when t.palgamaar is not null and t.ameti_klassif is not null
                    and len(t.ameti_klassif) > 1 then
                    palk.get_isiku_pohipalk(jsonb_build_object('ameti_klassif', t.ameti_klassif,
                                                               'palgamaar', t.palgamaar, 'leping_id', t.id))
                else t.palk
                end::numeric(12, 2)            as palk,

            t.parentid,
            t.kuupalk,
            t.isikukood,
            coalesce(projekted.proj_id, 0) > 0 as kas_projekt
        INTO l_toopaev, l_min_palk, l_tulubaas, l_pensionari_tulubaas, l_TKI_maar, l_TKA_maar,l_TM_maar,l_SM_maar, l_rekvid, l_kuu_alg, l_kuu_lopp, l_tasuliik, l_koormus, l_palk_summa, l_isik_id, l_kuupalk, l_isikukood, kas_projekt
        FROM
            (
                SELECT
                    t.id,
                    a.nimetus                                          AS isik,
                    a.regkood                                          AS isikukood,
                    osakonnad.kood                                     AS osakond,
                    osakonnad.id                                       AS osakondid,
                    ametid.kood                                        AS amet,
                    ametid.id                                          AS ametid,
                    t.algab,
                    t.lopp,
                    t.toopaev,
                    t.palk,
                    t.palgamaar,
                    t.pohikoht,
                    t.koormus,
                    t.ametnik,
                    t.pank,
                    t.aa,
                    t.rekvid,
                    t.parentid,
                    t.tasuliik,
                    coalesce((t.properties ->> 'kuupalk')::INTEGER, 0) AS kuupalk,
                    t.properties ->> 'ameti_klassif'                   as ameti_klassif,
                    exists
                    (
                        select
                            pk.id
                        from
                            palk.palk_kaart             pk
                                inner join libs.library l on l.id = pk.libid
                        where
                              pk.lepingid = t.id
                          and l.properties::jsonb ->> 'allikas' = '60'
                    )                                                  as kas_60

                FROM
                    libs.asutus                   a
                        INNER JOIN palk.tooleping t ON a.id = t.parentid
                        INNER JOIN libs.library   osakonnad ON t.osakondid = osakonnad.id
                        INNER JOIN libs.library   ametid ON t.ametid = ametid.id
                WHERE
                    t.status <> array_position((enum_range(NULL :: DOK_STATUS)), 'deleted')
            )                                    t
                LEFT OUTER JOIN palk.palk_config pc ON pc.rekvid = t.rekvid
          , (
                select *
                from
                    projekted
                union all
                (
                    select
                        null       as id,
                        null       as rekvid,
                        null       as proj_id,
                        null       as leping_id,
                        null       as summa,
                        null       as kasutatud,
                        null       as korrigeerimine,
                        null       as jaak,
                        null       as properties,
                        null       as kuu_summa,
                        null       as sm,
                        null       as sm_kasutatud,
                        null::text as selgitus
                    where
                        not exists
                        (
                            select *
                            from
                                projekted
                        )
                )
            )                                    projekted

        WHERE
            t.id = l_lepingid;

        -- если деньги проектыне, то поправка на нагрузку уже учтена
        if kas_projekt then
            l_koormus = 100;
        end if;

        -- parametrid puuduvad, võttame kõik andmebaasist
        -- palk kaart
        SELECT
            pk.percent_,
            pk.summa,
            NOT empty(pk.alimentid),
            coalesce(pk.round, 0.01),
            pk.tund,
            pk.tululiik,
            pk.liik
        INTO is_percent, l_pk_summa, is_alimentid, l_round, l_tund, l_tululiik
        FROM
            palk.cur_palk_kaart pk
        WHERE
              pk.lepingid = l_lepingid
          AND pk.libId = l_libId;

        -- ищем табель
        if kas_tavaline_tabel then
            SELECT
                CASE l_tund
                    WHEN KOIK_TUNNID --'KÕIK'
                        THEN kokku
                    WHEN PAEVA_TUNNID --'PÄEVAD'
                        THEN paev
                    WHEN OHTU_TUNNID -- 'ÕHTUL'
                        THEN ohtu
                    WHEN OO_TUNNID --'ÖÖSEL'
                        THEN oo
                    WHEN PUHKE_TUNNID --'PUHKUS'
                        THEN tahtpaev
                    WHEN PUHAPAEVA_TUNNID --'PÜHAPAEVAL'
                        THEN puhapaev
                    WHEN ULEAJA_TUNNID --'ÜLEAJATÖÖ'
                        THEN uleajatoo
                    END AS tunnid,
                t.tahtpaeva_tunnid,
                t.uleajatoo
            INTO l_tunnid_kokku, l_tahtpaeva_tunnid, l_uletunnid_kokku
            FROM
                palk.cur_palk_taabel t
            WHERE
                  lepingId = l_lepingid
              AND kuu = month(l_kpv)
              AND aasta = year(l_kpv)
                  -- если задан параметр , то ищем табель с изменениями
              and t.tyyp = 'TAVALINE';

            l_umb_kpv = null;

        else
            -- определяем, если ли связь с операцией парандус табеля в заданном периоде

            SELECT
                id,
                CASE l_tund
                    WHEN 1 --'KÕIK'
                        THEN kokku
                    WHEN 2 --'PÄEVAD'
                        THEN paev
                    WHEN 3 -- 'ÕHTUL'
                        THEN ohtu
                    WHEN 4 --'ÖÖSEL'
                        THEN oo
                    WHEN 5 --'PUHKUS'
                        THEN tahtpaev
                    WHEN 6 --'PÜHAPAEVAL'
                        THEN puhapaev
                    WHEN 7 --'ÜLEAJATÖÖ'
                        THEN uleajatoo
                    END AS tunnid,
                t.tahtpaeva_tunnid

            INTO l_taabel_id, l_tunnid_kokku, l_tahtpaeva_tunnid
            FROM
                palk.cur_palk_taabel t
            WHERE
                  lepingId = l_lepingid
              AND kuu = month(l_umb_kpv)
              AND aasta = year(l_umb_kpv)
                  -- если задан параметр , то ищем табель с изменениями
              and t.tyyp = 'PARANDUS'
                  -- не связан с операциями
              and not exists
                  (
                      select
                          1
                      from
                          palk.palk_oper po
                      where
                            po.lepingid = t.lepingid
                        and coalesce((po.properties ->> 'taabel_id')::integer, 0) = t.id
                  );

            if l_taabel_id is not null then
                -- есть парандус табель за прошлый месяц. Это перерасчет
                kas_umber_arvestus = true;
                umb_kpv = l_umb_kpv;
                l_kuu_alg = date(year(l_umb_kpv), month(l_umb_kpv), 01);
                l_kuu_lopp = date(year(l_umb_kpv), month(l_umb_kpv), day(get_last_day(l_umb_kpv)));
            else
                -- поправка текущего месяца
                l_umb_kpv = null;
                kas_umber_arvestus = false;
                SELECT
                    id,
                    CASE l_tund
                        WHEN KOIK_TUNNID --'KÕIK'
                            THEN kokku
                        WHEN PAEVA_TUNNID --'PÄEVAD'
                            THEN paev
                        WHEN OHTU_TUNNID -- 'ÕHTUL'
                            THEN ohtu
                        WHEN OO_TUNNID --'ÖÖSEL'
                            THEN oo
                        WHEN PUHKE_TUNNID --'PUHKUS'
                            THEN tahtpaev
                        WHEN PUHAPAEVA_TUNNID --'PÜHAPAEVAL'
                            THEN puhapaev
                        WHEN ULEAJA_TUNNID --'ÜLEAJATÖÖ'
                            THEN uleajatoo
                        END AS tunnid,
                    t.tahtpaeva_tunnid,
                    t.uleajatoo

                INTO l_taabel_id, l_tunnid_kokku, l_tahtpaeva_tunnid, l_uletunnid_kokku
                FROM
                    palk.cur_palk_taabel t
                WHERE
                      lepingId = l_lepingid
                  AND kuu = month(l_kpv)
                  AND aasta = year(l_kpv)
                      -- если задан параметр , то ищем табель с изменениями
                  and t.tyyp = 'PARANDUS'
                  and not exists
                      (
                          select
                              1
                          from
                              palk.palk_oper po
                          where
                                po.lepingid = t.lepingid
                            and coalesce((po.properties ->> 'taabel_id')::integer, 0) = t.id
                      );
            end if;

        end if;


    END IF;

    -- проверим на наличие в карте ПН
    IF NOT exists
    (
        SELECT
            1
        FROM
            palk.palk_kaart            pk
                INNER JOIN com_palklib l ON l.id = pk.libid
        WHERE
              pk.lepingid = l_lepingid
          AND pk.status = 1
          AND l.liik = 8
    )
    THEN
        is_pm = 0;
    END IF;

    -- проверим на наличие в карте TKI
    IF NOT exists
    (
        SELECT
            1
        FROM
            palk.palk_kaart            pk
                INNER JOIN com_palklib l ON l.id = pk.libid
        WHERE
              pk.lepingid = l_lepingid
          AND pk.status = 1
          AND l.liik = 7
          AND (l.asutusest IS NULL OR empty(l.asutusest) OR l.asutusest::TEXT = '0')
    )
    THEN
        is_tki = 0;
--    l_TKA_maar = 0;
    END IF;

    SELECT
        --    l.muud              AS lisa,
        l.tun1              AS tm_maar,
        l.tun2              AS sm_maksustav,
        l.tun4 * l_TKI_maar AS tki_maar,
        l.tun5              AS pm_maksustav
    INTO l_TM_maar, l_SM_maksustav, l_TKI_maar, l_PM_maksustav
    FROM
        libs.library l
    WHERE
          LIBRARY = 'MAKSUKOOD'
      AND l.kood = l_tululiik
      AND l.status <> array_position((enum_range(NULL :: DOK_STATUS)), 'deleted');

    IF l_TKI_maar = 0
    THEN
        l_TKA_maar = 0;
    END IF;

    IF l_alus_summa IS NULL
    THEN
        IF is_percent
        THEN
            -- calc based on taabel
            -- prepaire parameters for hours calculation

            -- установим 1 день для получения часов в месяц
            l_kuu_alg = make_date(year(l_kuu_alg), month(l_kuu_alg), 1);

            -- проверим график. Добавил 16.01.2026 Е. Иголкина
            l_tunnid = (
                           select
                               tg.tund
                           from
                               palk.toograf tg
                           where
                                 tg.lepingid = l_lepingid
                             and kuu = month(l_kpv)
                             and aasta = year(l_kpv)
                             and coalesce(tund, 0) > 0
                             and status <> 'deleted'
                           order by id desc
                           limit 1
                       );

            SELECT

                row_to_json(row)
            INTO l_params
            FROM
                (
                    SELECT
                        case when l_umb_kpv is not null then l_umb_kpv else l_kpv end::date        AS kpv,
                        month(case when l_umb_kpv is not null then l_umb_kpv else l_kpv end::date) AS kuu,
                        year(case when l_umb_kpv is not null then l_umb_kpv else l_kpv end::date)  AS aasta,
                        l_lepingid                                                                 AS lepingid,
                        TRUE                                                                       AS kas_tahtpaevad,
                        l_toopaev                                                                  AS toopaev,
                        day(l_kuu_alg)                                                             AS paev,
                        day(l_kuu_lopp)                                                            AS lopp,
                        l_tunnid                                                                   as tund
                ) row;

            l_hours = palk.get_work_hours(l_params :: JSONB);

            selg = coalesce(selg, '') + 'Kokku tunnid kuues,:' + ltrim(rtrim(round(l_hours, 2) :: VARCHAR)) + ltEnter;

            IF l_tasuliik = array_position((enum_range(NULL :: PALK_TASU_LIIK)), 'ASTMEPALK')
            THEN
                l_rate := l_palk_summa / l_hours * 0.01 * l_koormus;

                selg = coalesce(selg, '') + 'Tunnid kokku:' + l_tunnid_kokku :: TEXT + '-' + (case when l_tund = KOIK_TUNNID then l_uletunnid_kokku else 0 end )::TEXT + ltEnter;

                --Parandus 23.04.2026: VB Põhipalk		886/152*(168-16) =886 из общего кол-ва часов вычитаем переработку!

                if (l_tund in (ULEAJA_TUNNID, OO_TUNNID, PUHAPAEVA_TUNNID)) then
                    -- берем фиксированные коэффициенты
                    --Lisatasu ületunnitöö eest	886/152*15*1,5=139,89

                    summa = f_round(
                            l_rate * l_tunnid_kokku
                        * (case
                            when l_tund = ULEAJA_TUNNID THEN  LISATASU_ULETUNNITOO_EEST
                            when l_tund = OO_TUNNID THEN  LISATASU_OOTOO_EEST
                            when l_tund = PUHAPAEVA_TUNNID THEN  LISATASU_RIIGIPUHADE_TOOTAMISE_EEST
                            end)
                        , l_round);

                    selg = coalesce(selg, '') || 'Arvestus:' || round(l_rate,2)::text || '*' || (l_tunnid_kokku)::text ||
                           (case
                                 when l_tund = ULEAJA_TUNNID THEN  LISATASU_ULETUNNITOO_EEST
                                 when l_tund = OO_TUNNID THEN  LISATASU_OOTOO_EEST
                                 when l_tund = PUHAPAEVA_TUNNID THEN  LISATASU_RIIGIPUHADE_TOOTAMISE_EEST
                               end)::text ||
                           ltEnter;

                else
                    summa = f_round(l_rate * l_pk_summa * 0.01 *
                                    (l_tunnid_kokku - case when l_tund = KOIK_TUNNID then l_uletunnid_kokku else 0 end), l_round);

                    selg = coalesce(selg, '') || 'Arvestus:' || round(l_rate,2)::text || '*' || (l_pk_summa * 0.01)::text ||
                           (l_tunnid_kokku - case when l_tund = KOIK_TUNNID then l_uletunnid_kokku else 0 end)::text ||
                           ltEnter;

                end if;


--                lnBaas := (l_tunnid_kokku);

            ELSE
                --tunni alusel
                summa = f_round((l_palk_summa) * l_tunnid_kokku, l_round);
                l_rate = l_palk_summa;
                selg = coalesce(selg, '') + 'arvestus:' + ltrim(rtrim(l_palk_summa :: TEXT)) + '*' +
                       ltrim(rtrim(round(l_tunnid_kokku, 3) :: TEXT)) + ltEnter;

            END IF;

        ELSE
            -- not percent
            summa = f_round(l_pk_summa, l_round);
            selg = coalesce(selg, '') + ltrim(rtrim(l_pk_summa :: VARCHAR)) + '/' + ltEnter;
        END IF;
    ELSE
        selg = coalesce(selg, '') + ' Käsi arvestus või ümardamine ' + ltEnter;
        summa = l_alus_summa;
    END IF;

    --TKI arvestus
    SELECT
        row_to_json(row)
    INTO l_params
    FROM
        (
            SELECT
                summa      AS alus_summa,
                l_TKI_maar AS summa,
                7          AS liik
        ) row;

    tki = is_tki * f_round((
                               SELECT
                                   qry.summa
                               FROM
                                   palk.sp_calc_kinni(user_id, l_params :: JSON) AS qry
                           ), l_round);

    selg = coalesce(selg, '') + 'TKI arvestus:' + round(summa, 2) :: TEXT + '*' + (0.01 * l_TKI_maar) :: TEXT + '*' +
           l_TKI_maar :: TEXT + '*' + is_tki::TEXT + ltEnter;

    -- PM arvestus
    -- уточняем ставку PM
    select
        max(pk.summa) as maar
    into l_PM_maar
    from
        palk.palk_kaart             pk
            inner join libs.library l on l.id = pk.libid
    where
          pk.lepingid = l_lepingid
      and l.properties::jsonb ->> 'liik' = '8'
    limit 1;

    if (l_PM_maar is null or l_PM_maar not in (0, 2, 4, 6)) then
        -- ошибка, ставим дефолт
        l_PM_maar = 2;
    end if;

    SELECT
        row_to_json(row)
    INTO l_params
    FROM
        (
            SELECT
                l_lepingid as lepingid,
                summa      AS alus_summa,
                l_PM_maar  AS summa,
                8          AS liik
        ) row;

    pm = is_pm * f_round(coalesce((
                                      SELECT
                                          qry_pm.summa
                                      FROM
                                          palk.sp_calc_kinni(user_id, l_params :: JSON) AS qry_pm
                                  ), 0), l_round) *
         coalesce(l_PM_maksustav, 0);

    selg = coalesce(selg, '') + 'PM arvestus:' + round(summa, 2) :: TEXT + '*' + (0.01 * l_PM_maar) :: TEXT + '*' +
           coalesce(l_PM_maksustav, 0) :: TEXT + '*' + is_pm:: TEXT + ltEnter;

    --SM arvestus
    SELECT
        row_to_json(row)
    INTO l_params
    FROM
        (
            SELECT
                summa      AS alus_summa,
                l_SM_maar  AS summa,
                l_min_sots AS minsots
        ) row;

    sm = f_round(coalesce((
                              SELECT
                                  qry.summa
                              FROM
                                  palk.sp_calc_sots(user_id, l_params :: JSON) AS qry
                          ), 0), l_round) *
         coalesce(l_SM_maksustav, 0);

    selg = coalesce(selg, '') + 'SM arvestus: ' + (CASE
                                                       WHEN summa < l_min_palk * l_min_sots
                                                           THEN l_min_palk
                                                       ELSE round(summa, 2) END) :: TEXT +
           '*' + (0.01 * l_SM_maar) :: TEXT + '*' + coalesce(l_SM_maksustav, 0) :: TEXT + ltEnter;

    -- TKA arvestus
    SELECT
        row_to_json(row)
    INTO l_params
    FROM
        (
            SELECT
                summa      AS alus_summa,
                7          AS liik,
                0          AS asutusest,
                l_TKA_maar AS summa
        ) row;

    tka = f_round(coalesce((
                               SELECT
                                   qry.summa
                               FROM
                                   palk.sp_calc_muuda(user_id, l_params :: JSON) AS qry
                           ), 0), l_round);
    selg = coalesce(selg, '') + 'TKA arvestus:' + round(summa, 2) :: TEXT +
           '*' + (0.01 * l_TKA_maar) :: TEXT + ltEnter;


    IF l_lepingid IS NOT NULL AND l_libid IS NOT NULL
    THEN
        -- get taotluse_summa
        l_mvt_kokku = coalesce((
                                   SELECT
                                       sum(mvt.summa)
                                   FROM
                                       palk.taotlus_mvt                    mvt
                                           INNER JOIN palk.com_toolepingud t ON t.id = mvt.lepingId
                                   WHERE
                                         t.parentId = l_isik_id
                                     AND mvt.status <> 'deleted'
                                     AND (l_rekvid IS NULL OR t.rekvid = l_rekvid)
                                     AND alg_kpv <= l_kpv
                                     AND lopp_kpv >= l_kpv
                               ), 0);

        l_isiku_mvt = 0;
        l_kasutatud_mvt = 0;
        mvt_kokku = l_mvt_kokku;

        IF (l_mvt_kokku > 0)
        THEN
            SELECT
                sum(po.tulubaas)                                   AS isiku_tulubaas,
--                sum(po.tulubaas)  FILTER (WHERE po.tululiik :: TEXT IN (l_tululiik)) AS kasutatud_mvt,
                sum(po.tulubaas) as kasutatud_mvt,
                sum(po.summa)                                      AS tulud_kokku,
                array_agg(po.id)
            INTO l_isiku_mvt, l_kasutatud_mvt, l_tulud_kokku, doc_ids
            FROM
                (
                    SELECT
                        p.summa,
                        p.sotsmaks,
                        p.konto,
                        p.kpv,
                        p.tulubaas,
                        (lib.properties :: JSONB ->> 'tululiik') :: TEXT                                           AS tululiik,
                        p.period,
                        (lib.properties :: JSONB ->> 'sots') :: BOOLEAN                                            AS is_sotsmaks,
                        ((enum_range(NULL :: PALK_LIIK))[(lib.properties :: JSONB ->> 'liik') :: INTEGER]) :: TEXT AS palk_liik,
                        p.lepingid,
                        p.id
                    FROM
                        docs.doc                      d
                            INNER JOIN palk.palk_oper p ON p.parentid = d.id
                            INNER JOIN libs.library   lib ON p.libid = lib.id AND lib.library = 'PALK'
                            INNER JOIN palk.tooleping t ON p.lepingid = t.id
                    WHERE
                          d.status < 3
                      AND d.doc_type_id IN (
                                               SELECT
                                                   id
                                               FROM
                                                   libs.library
                                               WHERE
                                                     library = 'DOK'
                                                 AND kood = 'PALK_OPER'
                                           )
                )                                   po
                    INNER JOIN palk.com_toolepingud t ON t.id = po.lepingId
            WHERE
                t.parentid = l_isik_id
              AND (l_rekvid IS NULL OR t.rekvid = l_rekvid)
              AND po.period IS NULL
              AND po.palk_liik = 'ARVESTUSED'
--              AND (l_alus_summa IS NULL OR is_umardamine ) -- если округления то считаем все виды дохода
--              AND (l_alus_summa IS NULL OR is_umardamine OR po.tululiik :: TEXT = l_tululiik :: TEXT) -- если округления то считаем все виды дохода
              -- calculate only 1 tululiik
              AND year(po.kpv) = year(l_kpv)
              AND month(po.kpv) = month(l_kpv)
              AND (l_alus_summa IS NOT NULL OR po.id NOT IN (
                                                                SELECT
                                                                    id
                                                                FROM
                                                                    palk.palk_oper
                                                                WHERE
                                                                      kpv = l_kpv
                                                                  AND lepingid = l_lepingid
                                                                  AND libid = l_libId
                                                            ));


            -- если пенсионер, то не уменьшаем его необлагаемый миниум (применяем повышенную льготу)
            IF palk.kas_soodustus_mvt(l_isikukood, l_kpv, false)
            THEN
                kas_pensionar = TRUE;
            END IF;

        END IF;

    END IF;

    mvt = 0;
    alus_oper_ids = to_jsonb(doc_ids);

    IF is_umardamine AND l_mvt_kokku > 0
    THEN

        -- не будем считать MVT, а используем уже примененный
        mvt = CASE WHEN l_used_mvt IS NULL THEN coalesce(l_isiku_mvt, 0) ELSE l_used_mvt END;

        -- но если доход менее 500 (минимального оклада)
        IF (l_tulud_kokku < l_min_palk)
        THEN
            mvt = coalesce(l_tulud_kokku, 0) - coalesce(pm, 0) - coalesce(tki, 0);

            IF mvt > l_mvt_kokku
            THEN
                -- поправка 24.03 на случай расчет с больничным листом
                mvt = CASE
                          WHEN COALESCE(l_kasutatud_mvt, 0) > 0 AND l_kasutatud_mvt < l_mvt_kokku THEN l_kasutatud_mvt
                          ELSE l_mvt_kokku END;
            END IF;
        END IF;
    ELSE
        -- MVT  arvestus
        IF l_mvt_kokku > 0
        THEN

            SELECT
                row_to_json(row)
            INTO l_params
            FROM
                (
                    SELECT
                        summa                      AS summa,
                        coalesce(l_mvt_kokku, 0)   AS mvt_kokku,
                        -- should select from taotlused
                        coalesce(l_isiku_mvt, 0)   AS kokku_kasutatud_mvt,
                        coalesce(l_tulud_kokku, 0) AS tulud_kokku,
                        -- enne arvestatud isiku tulud
                        -- should select from palk.palk_oper
                        coalesce(tki, 0)           AS tki,
                        kas_pensionar              AS kas_pensionar,
                        coalesce(pm, 0)            AS pm,
                        l_kpv                      as kpv
                ) row;

            mvt = palk.fnc_calc_mvt(l_params :: JSONB);

            IF mvt > 0 AND mvt > summa
            THEN
                -- обработаем возможную ошибку
                mvt = summa;
            END IF;

        END IF;

    END IF;

    -- TM arvestus
    if summa < 0 then
        -- Возможно при расчете минусовых удержаний за прошлый месяц использовать MVT равный нулю и получить подоходный налог с минусом
        -- S.Labodkina, 18/03/2026
        mvt = 0;
    end if;

    tm = palk.fnc_calc_tm(summa, mvt, tki, pm, l_tululiik);
    tm_kokku = palk.fnc_calc_tm(l_tulud_kokku, l_isiku_mvt, tki, pm, NULL::TEXT);

    selg = coalesce(selg, '') + 'TM arvestus:' + round(tm, 2) :: TEXT + ltEnter;
    IF summa IS NOT NULL
    THEN
        result = 1;
    ELSE
        result = 0;
    END IF;

    summa = coalesce(summa, 0);

    -- empty result
    l_params = to_jsonb(row.*)
               FROM
                   (
                       SELECT
                           NULL                    AS doc_id,
                           'Kehtiv makseid ei ole' AS error_message,
                           0::INTEGER              AS error_code,
                           summa                   AS summa,
                           selg                    AS selg,
                           tki:: NUMERIC           AS tki,
                           tka::NUMERIC            AS tka,
                           tm:: NUMERIC            AS tm,
                           pm::NUMERIC             AS pm,
                           sm:: NUMERIC            AS sm,
                           mvt::NUMERIC            AS mvt,
                           umb_kpv::date           as umb_kpv
                   ) row;
    data = coalesce(data, '[]'::JSONB) || l_params::JSONB;


    RETURN;
EXCEPTION
    WHEN OTHERS
        THEN
            RAISE NOTICE 'error % %', SQLERRM, SQLSTATE;
            selg = selg || SQLERRM;
            summa = 0;
            RETURN;

END;
$$;

/*

select * from ou.userid where rekvid in (select id from ou.rekv where nimetus ilike '%tareke%') and kasutaja = 'vlad'

select * from libs.asutus where regkood = '45902153725 '
-- 21814

select * from palk.tooleping where parentid = 21814

select * from palk.palk_oper where kpv = '2023-02-28' and rekvid  in (select id from ou.rekv where nimetus ilike '%tareke%')
and lepingid in (26632, 17851)
and tululiik = '10'


*/

/*
SELECT *
FROM palk.sp_calc_arv(2,'{"lepingid":24,"libid":272685,"kpv":20260131,"kas_min_sots": false}' :: JSON);


SELECT *
FROM palk.sp_calc_arv(5439, '{"kpv":"2023-03-31","lepingid":30183,"libid":138396,"kas_min_sots":false}' :: JSON);
*/