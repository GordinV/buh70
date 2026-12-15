DROP FUNCTION IF EXISTS palk.get_keskpalga_details(INTEGER, params JSON);
DROP FUNCTION IF EXISTS palk.get_keskpalga_details(INTEGER, INTEGER);
DROP FUNCTION IF EXISTS palk.get_keskpalga_details(INTEGER);
DROP FUNCTION IF EXISTS palk.get_keskpalga_details(INTEGER, DATE, DATE);
DROP FUNCTION IF EXISTS palk.get_keskpalga_details(INTEGER, text, text);
DROP FUNCTION IF EXISTS palk.get_keskpalga_details(INTEGER, text, text, jsonb);

CREATE OR
    REPLACE FUNCTION palk.get_keskpalga_details(IN puudumise_id integer, kpv_1 text default null,
                                                kpv_2 text default null, l_params jsonb default null)
    RETURNS TABLE
            (
                nimetus   varchar(254),
                period_01 varchar(20),
                period_02 varchar(20),
                period_03 varchar(20),
                period_04 varchar(20),
                period_05 varchar(20),
                period_06 varchar(20),
                kokku     varchar(20),
                allikas   varchar(20),
                artikkel  varchar(20),
                tegev     varchar(20),
                tunnus    varchar(20)
            )
AS
$BODY$
DECLARE
    l_jsonb_data  jsonb   = (
                                SELECT
                                    (p.properties -> 'data' -> 'lisa')::jsonb as data
                                from
                                    palk.puudumine p
                                where
                                    id = puudumise_id
    );
    v_puudumine   record;
    l_json_params json;
    l_kpv_1       date    = case when coalesce(kpv_1, 'null') = 'null' then null else kpv_1 end::date;
    l_kpv_2       date    = case when coalesce(kpv_2, 'null') = 'null' then null else kpv_2 end::date;
    l_empty_array text[];
    kas_virtual   boolean = coalesce((l_params ->> 'kas_virtual')::boolean, false);
    l_leping_id   integer = l_params ->> 'pohi_leping_id';
    l_isik_id     integer = l_params ->> 'isik_id';


BEGIN

    select
        u.id                            as user_id,
        (p.properties ->> 'kpv1')::date as kpv1,
        (p.properties ->> 'kpv2')::date as kpv2,
        t.parentid                      as isik_id,
        p.kpv1                          as puhkus_alg_kpv,
        p.properties ->> 'konto'        as konto,
        p.properties ->> 'allikas'      as allikas,
        p.properties ->> 'tegev'        as tegev,
        p.properties ->> 'artikkel'     as artikkel,
        p.properties ->> 'projekt'      as projekt,
        p.properties ->> 'tunnus'       as tunnus,
        p.kpv1                          as puudumise_alg_kpv,
        p.kpv2                          as puudumise_lopp_kpv,
        p.lepingid,
        t.rekvid                        as rekvid,
        p.id,
        p.paevad                        as puudumise_paevad,
        p.puudumiste_liik,
        p.tyyp
    into v_puudumine
    from
        palk.puudumine                     p
            inner join      palk.tooleping t on p.lepingid = t.id
            left outer join ou.userid      u on u.kasutaja = current_user and u.rekvid = t.rekvid
    where
        p.id = puudumise_id;

    if l_jsonb_data is null or v_puudumine.kpv1 is null then
        -- расчет не сохранен, считаем поновой
        -- проверим заданы ли параметры
        if l_kpv_1 is null then
            l_kpv_1 = v_puudumine.kpv1;
            l_kpv_2 = v_puudumine.kpv2;
        end if;

-- повторный контроль, если нет параметров, то считаем их
        if l_kpv_1 is null then
            select
                kp.alg_kpv,
                kp.lopp_kpv
            into l_kpv_1, l_kpv_2
            from
                palk.arvuta_keskpalga_period(
                        jsonb_build_object('alg_kpv', v_puudumine.puhkus_alg_kpv, 'puudumise_id', puudumise_id)) kp;

        end if;

        -- создадим шаблон массива дат
        l_empty_array = (
                            SELECT
                                array(select
                                          to_char(generate_series(
                                                          l_kpv_1, -- начальная дата
                                                          l_kpv_2, -- конечная дата
                                                          INTERVAL '1 month' -- шаг: 1 месяц
                                                  )::date, 'YYYY-MM')
                                )
                        );

        -- готовим параметры
        l_json_params = json_build_object('alg_kpv', l_kpv_1,
                                          'lopp_kpv', l_kpv_2,
                                          'puudumine_id', puudumise_id,
                                          'isik_id',
                                          v_puudumine.isik_id);

        if l_params is not null and coalesce(puudumise_id, 0) = 0 then
            -- виртуальный расчет
            l_json_params = l_params;
        end if;

        if v_puudumine.user_id is null and kas_virtual then
            v_puudumine.user_id = (
                                      select
                                          id
                                      from
                                          ou.userid
                                      where
                                            rekvid in (
                                                          select
                                                              t.rekvid
                                                          from
                                                              palk.tooleping t
                                                          where
                                                              id = l_leping_id
                                                          limit 1
                                                      )
                                        and kasutaja = 'vlad'
                                      limit 1
                                  );
            v_puudumine.isik_id = l_isik_id;
        end if;

        select
            arv.data -> 'lisa' as details,
            arv.allikas:: varchar(20),
            arv.tegev:: varchar(20),
            arv.artikkel:: varchar(20),
            arv.tunnus:: varchar(20)
        into l_jsonb_data, v_puudumine.allikas, v_puudumine.tegev, v_puudumine.artikkel, v_puudumine.tunnus
        from
            palk.calc_avg_income_vacation(v_puudumine.user_id::INTEGER, l_json_params) arv
        where
              algorithm like 'Arveldus%'
          and algorithm not ilike '%käsitsi%'
        limit 1;

    end if;

    return query
        WITH
            json_data AS (
                             SELECT
                                 l_jsonb_data::jsonb as data
                         ),
            params as
                (
                             select
                                 v_puudumine.puudumise_alg_kpv,
                                 v_puudumine.puudumise_lopp_kpv,
                                 l_kpv_1::date        as kpv1,
                                 l_kpv_2::date        as kpv2,
                                 v_puudumine.isik_id  as isik_id,
                                 v_puudumine.lepingid as leping_id,
                                 v_puudumine.id       as puudumine_id,
                                 v_puudumine.rekvid   as rekv_id,
                                 month(l_kpv_1)       as kuu,
                                 year(l_kpv_2)        as aasta,
                                 v_puudumine.puudumise_paevad
                         ),
            puudumine as (
                             select
                                 v_puudumine.id,
                                 month(v_puudumine.kpv1)      as kuu,
                                 year(v_puudumine.kpv2)       as aasta,
                                 v_puudumine.kpv1             as puudumise_alg_kpv,
                                 v_puudumine.kpv2             as puudumise_lopp_kpv,
                                 v_puudumine.lepingid,
                                 v_puudumine.puudumise_paevad as paevad,
                                 v_puudumine.puudumiste_liik,
                                 v_puudumine.kpv1::date       as alg_kpv,
                                 v_puudumine.kpv1::date       as lopp_kpv,
                                 v_puudumine.puudumise_paevad as puudumise_paevad,
                                 v_puudumine.tyyp,
                                 v_puudumine.kpv1,
                                 v_puudumine.kpv2
                         ),

            expanded_data AS (
                             SELECT
                                 array_agg((elem ->> 'period')) over ()               as periods,
                                 sum(coalesce((elem ->> 'summa')::numeric, 0)::numeric)
                                 over (partition by (elem ->> 'konto')::varchar(20))  as summa_kokku,
                                 sum(coalesce((elem ->> 'summa')::numeric, 0)::numeric)
                                 over (partition by (elem ->> 'period')::varchar(20)) as summa_periodis,
                                 sum(coalesce((elem ->> 'toopaevad')::numeric, 0))
                                 over (partition by (elem ->> 'konto')::varchar(20))  as toopaevad_kokku,
                                 sum(coalesce((elem ->> 'kalendripaevad')::numeric, 0))
                                 over (partition by (elem ->> 'konto')::varchar(20))  as kalendripaevad_kokku,
                                 sum(coalesce((elem ->> 'puhad')::integer, 0))
                                 over (partition by (elem ->> 'konto')::varchar(20))  as puhad_kokku,
                                 sum(coalesce((elem ->> 'puhkus')::numeric, 0))
                                 over (partition by (elem ->> 'konto')::varchar(20))  as puhkus_kokku,
                                 sum(coalesce((elem ->> 'haigus')::numeric, 0))
                                 over (partition by (elem ->> 'konto')::varchar(20))  as haigus_kokku,
                                 sum(coalesce((elem ->> 'koolitus')::numeric, 0))
                                 over (partition by (elem ->> 'konto')::varchar(20))  as koolitus_kokku,
                                 sum(coalesce((elem ->> 'muud_puudumised')::numeric, 0))
                                 over (partition by (elem ->> 'konto')::varchar(20))  as muud_puudumised_kokku,

                                 (elem ->> 'konto')::varchar(20)                      as konto,
                                 (elem ->> 'summa')::numeric                          as summa,
                                 (elem ->> 'period')                                  as period,
                                 (elem ->> 'toopaevad')::numeric                      as toopaevad,
                                 (elem ->> 'kalendripaevad')::numeric                 as kalendripaevad,
                                 (elem ->> 'puhad')::integer                          as puhad,
                                 (elem ->> 'puhkus')::numeric                         as puhkus,
                                 (elem ->> 'haigus')::numeric                         as haigus,
                                 (elem ->> 'koolitus')::numeric                       as koolitus,
                                 (elem ->> 'muud_puudumised')::numeric                as muud_puudumised

                             FROM
                                 (
                                     SELECT DISTINCT elem
                                     FROM json_data,
                                          jsonb_array_elements(json_data.data) AS elem
                                 ) src
                         ),
            puudumise_paevad as (
                             with
                                 qryKuu AS (
                                               SELECT
                                                   kuu.kuu,
                                                   p.aasta                                                         AS aasta,
                                                   t.id                                                            AS lepingid,
                                                   (make_date(p.aasta, kuu.kuu, 1))::date                          as alg_kpv_periodis,
                                                   (make_date(p.aasta, kuu.kuu, 1) + interval '1 month')::date - 1 as lopp_kpv_periodis,
                                                   p.aasta::text || '-' ||
                                                   case when kuu.kuu < 10 then '0' else '' end ||
                                                   kuu.kuu::text                                                   as period

                                               FROM
                                                   unnest('{1,2,3,4,5,6,7,8,9,10,11,12}' :: INTEGER[]) AS kuu,
                                                   palk.tooleping                                         t,
                                                   params                                                 p,
                                                   puudumine                                              pd
                                               WHERE
                                                     t.rekvid = p.rekv_id
                                                 and t.id = pd.lepingid
                                               ORDER BY lepingid, kuu, aasta
                                 )

                             select
                                 CASE
                                     WHEN p.kpv1 >= q.alg_kpv AND month(p.kpv1) = month(q.alg_kpv)
                                         THEN p.kpv1
                                     ELSE q.alg_kpv END  AS kpv1,
                                 CASE
                                     WHEN p.kpv2 <= q.lopp_kpv AND MONTH(p.kpv2) = MONTH(q.lopp_kpv)
                                         THEN p.kpv2
                                     ELSE q.lopp_kpv END AS kpv2,
                                 CASE

                                     WHEN month(p.kpv1) = month(p.kpv2) and month(p.kpv1) = q.kuu
                                         -- отпуск начинается и заканчивается в одном месяце
                                         THEN (palk.get_work_days(json_build_object('kuu', q.kuu,
                                                                                    'aasta', q.aasta,
                                                                                    'paev', day(p.kpv1), 'lopp',
                                                                                    day(p.kpv2),
                                                                                    'lepingid', p.lepingid) ::JSON))

                                     WHEN p.kpv1 >= q.alg_kpv AND MONTH(p.kpv1) = MONTH(q.alg_kpv)
                                         -- отпуск начинается в середине месяца и переходит на следующий
                                         THEN
                                         (palk.get_work_days(json_build_object('kuu', q.kuu,
                                                                               'aasta', q.aasta,
                                                                               'paev', day(p.kpv1),
                                                                               'lopp', day(q.lopp_kpv_periodis),
                                                                               'lepingid', p.lepingid) ::JSON))
                                     WHEN
                                         MONTH(p.kpv1) <
                                         MONTH(q.alg_kpv) AND
                                         MONTH(p.kpv2) =
                                         MONTH(q.lopp_kpv)
                                         -- отпуск начался в ранних периодах, но заканчивается в текущем
                                         THEN
                                         (palk.get_work_days(json_build_object('kuu', q.kuu,
                                                                               'aasta', q.aasta,
                                                                               'paev', 1, 'lopp', day(p.kpv2),
                                                                               'lepingid', p.lepingid) ::JSON))

                                     when
                                         MONTH(p.kpv1) <
                                         MONTH(q.alg_kpv) AND
                                         MONTH(p.kpv2) >
                                         MONTH(q.lopp_kpv)
                                         -- промежуточный месяц
                                         then
                                         (palk.get_work_days(json_build_object('kuu', q.kuu,
                                                                               'aasta', q.aasta,
                                                                               'paev', 1, 'lopp',
                                                                               day(q.lopp_kpv_periodis),
                                                                               'lepingid', p.lepingid) ::JSON))

                                     WHEN p.kpv1 > q.alg_kpv or p.kpv2 < q.alg_kpv
                                         -- дата начала отпуска позже начала периода
                                         THEN 0
                                     WHEN q.alg_kpv not between p.kpv1 and p.kpv2
                                         THEN 0
                                     WHEN q.lopp_kpv not between p.kpv1 and p.kpv2
                                         THEN 0
                                     ELSE
                                         (palk.get_work_days(json_build_object('kuu', q.kuu,
                                                                               'aasta', q.aasta,
                                                                               'paev', 1, 'lopp', day(p.kpv2),
                                                                               'lepingid', p.lepingid) ::JSON))
                                     END::integer        AS paevad,

                                 -- kalendripaevad
                                 CASE
                                     WHEN month(p.kpv1) = month(p.kpv2) and month(p.kpv1) = q.kuu
                                         -- отпуск начинается и заканчивается в одном месяце
                                         THEN
                                         (
                                             select
                                                 puudumise_paevad
                                             from
                                                 palk.arvuta_puudumise_paevad(
                                                         jsonb_build_object('alg_kpv', p.kpv1,
                                                                            'lopp_kpv', p.kpv2,
                                                                            'lepingid', p.lepingid,
                                                                            'kuu', q.kuu,
                                                                            'aasta', q.aasta,
                                                                            'liik', p.puudumiste_liik,
                                                                            'tyyp', p.tyyp
                                                         ))
                                     )

                                     WHEN p.kpv1 >= q.alg_kpv AND MONTH(p.kpv1) = MONTH(q.alg_kpv)
                                         -- отпуск начинается в середине месяца и переходит на следующий
                                         THEN
                                         (
                                             select
                                                 puudumise_paevad
                                             from
                                                 palk.arvuta_puudumise_paevad(
                                                         jsonb_build_object('alg_kpv', p.kpv1,
                                                                            'lopp_kpv', q.lopp_kpv_periodis,
                                                                            'lepingid', p.lepingid,
                                                                            'kuu', q.kuu,
                                                                            'aasta', q.aasta,
                                                                            'liik', p.puudumiste_liik,
                                                                            'tyyp', p.tyyp
                                                         ))
                                     )

                                     WHEN
                                         MONTH(p.kpv1) <
                                         MONTH(q.alg_kpv) AND
                                         MONTH(p.kpv2) =
                                         MONTH(q.lopp_kpv)
                                         -- отпуск начался в ранних периодах, но заканчивается в текущем
                                         THEN
                                         (
                                             select
                                                 puudumise_paevad
                                             from
                                                 palk.arvuta_puudumise_paevad(
                                                         jsonb_build_object('alg_kpv', make_date(q.aasta, q.kuu, 1),
                                                                            'lopp_kpv', p.kpv2,
                                                                            'lepingid', p.lepingid,
                                                                            'kuu', q.kuu,
                                                                            'aasta', q.aasta,
                                                                            'liik', p.puudumiste_liik,
                                                                            'tyyp', p.tyyp
                                                         ))
                                     )
                                     when
                                         MONTH(p.kpv1) <
                                         MONTH(q.alg_kpv) AND
                                         MONTH(p.kpv2) >
                                         MONTH(q.lopp_kpv)
                                         -- промежуточный месяц
                                         then
                                         (
                                             select
                                                 puudumise_paevad
                                             from
                                                 palk.arvuta_puudumise_paevad(
                                                         jsonb_build_object('alg_kpv', make_date(q.aasta, q.kuu, 1),
                                                                            'lopp_kpv', q.lopp_kpv_periodis,
                                                                            'lepingid', p.lepingid,
                                                                            'kuu', q.kuu,
                                                                            'aasta', q.aasta,
                                                                            'liik', p.puudumiste_liik,
                                                                            'tyyp', p.tyyp
                                                         ))
                                     )

                                     WHEN p.kpv1 > q.alg_kpv or p.kpv2 < q.alg_kpv
                                         -- дата начала отпуска позже начала периода
                                         THEN 0
                                     WHEN q.alg_kpv not between p.kpv1 and p.kpv2
                                         THEN 0
                                     WHEN q.lopp_kpv not between p.kpv1 and p.kpv2
                                         THEN 0
                                     ELSE
                                         (
                                             select
                                                 puudumise_paevad
                                             from
                                                 palk.arvuta_puudumise_paevad(
                                                         jsonb_build_object('alg_kpv', make_date(q.aasta, q.kuu, 1),
                                                                            'lopp_kpv', p.kpv2,
                                                                            'lepingid', p.lepingid,
                                                                            'kuu', q.kuu,
                                                                            'aasta', q.aasta,
                                                                            'liik', p.puudumiste_liik,
                                                                            'tyyp', p.tyyp
                                                         ))
                                     )
                                     END::integer        AS kalendri_paevad,

                                 p.lepingid,
                                 q.period                as period,
                                 q.alg_kpv,
                                 q.lopp_kpv,
                                 pt.liik
                             from
                                 (
                                     SELECT
                                         qryKuu.kuu,
                                         qryKuu.aasta,
                                         qryKuu.alg_kpv_periodis,
                                         qryKuu.lopp_kpv_periodis,
                                         make_date(qryKuu.aasta, qryKuu.kuu, 1) alg_kpv,
                                         ((make_date(qryKuu.aasta, qryKuu.kuu, 1) + INTERVAL '1 month')::DATE -
                                          1)::DATE AS                           lopp_kpv,
                                         lepingid,
                                         qryKuu.period
                                     FROM
                                         qryKuu,
                                         params p

                                 )                                       q,
                                 palk.puudumine                          p
                                     inner join palk.com_puudumiste_tyyp pt
                                                on pt.liik = p.puudumiste_liik and pt.id = p.tyyp
                                     ,
                                 params                                  ps
                             where
                                   p.status <> 'deleted'
                               and p.lepingid in (
                                                     select
                                                         puudumine.lepingid
                                                     from
                                                         puudumine
                                                 )
                               and (p.kpv1 between ps.kpv1 and ps.kpv2 or p.kpv2 between ps.kpv1 and ps.kpv2)

                         ),

            period as (
                             with
                                 puudumised as (
                                                   select
                                                       sum(pp.paevad) as paevad,
                                                       pp.period
                                                   from
                                                       puudumise_paevad pp
                                                   where
                                                       paevad > 0
                                                   group by pp.period
                                               ),
                                 puhkused as (
                                                   select
                                                       sum(pp.kalendri_paevad) as kalendri_paevad,
                                                       pp.period
                                                   from
                                                       puudumise_paevad pp
                                                   where
                                                         kalendri_paevad > 0
                                                     and pp.liik = 'PUHKUS'
                                                   group by pp.period
                                               ),
                                 haigused as (
                                                   select
                                                       sum(pp.kalendri_paevad) as kalendri_paevad,
                                                       pp.period
                                                   from
                                                       puudumise_paevad pp
                                                   where
                                                         kalendri_paevad > 0
                                                     and pp.liik = 'HAIGUS'
                                                   group by pp.period

                                               ),
                                 koolitused as (
                                                   select
                                                       sum(pp.kalendri_paevad) as kalendri_paevad,
                                                       pp.period
                                                   from
                                                       puudumise_paevad pp
                                                   where
                                                         kalendri_paevad > 0
                                                     and pp.liik = 'KOOLITUS'
                                                   group by pp.period

                                               ),
                                 muud as (
                                                   select
                                                       sum(pp.kalendri_paevad) as kalendri_paevad,
                                                       pp.period
                                                   from
                                                       puudumise_paevad pp
                                                   where
                                                         kalendri_paevad > 0
                                                     and pp.liik not in ('KOOLITUS', 'PUHKUS', 'HAIGUS')
                                                   group by pp.period

                                               )

                             select
                                 period.period,
                                 coalesce(palk.get_work_days(json_build_object('kuu',
                                                                               right(period.period, 2)::INTEGER,
                                                                               'aasta',
                                                                               left(period.period, 4)::INTEGER,
                                                                               'lepingid',
                                                                               null) ::JSON), 0)::integer as toopaevad,
                                 coalesce(palk.get_days_of_month_in_period(
                                                  right(period.period, 2)::INTEGER,
                                                  left(period.period, 4)::INTEGER,
                                                  null::date,
                                                  null::date),
                                          0)                                                              as kalendripaevad,
                                 coalesce(palk.get_days_of_month_in_period(
                                                  right(period.period, 2)::INTEGER,
                                                  left(period.period, 4)::INTEGER,
                                                  null::date,
                                                  null::date, true, true,
                                                  true), 0)                                               as puhad,
                                 coalesce(p.paevad, 0)::integer                                           as toopaevad_puudumisel,
                                 coalesce(puhk.kalendri_paevad, 0)::integer                               as puhkuse_kalendri_paevad,
                                 coalesce(haig.kalendri_paevad, 0)::integer                               as haiguse_kalendri_paevad,
                                 coalesce(kol.kalendri_paevad, 0)::integer                                as koolituse_kalendri_paevad,
                                 coalesce(muud.kalendri_paevad, 0)::integer                               as muud_kalendri_paevad
                             from
                                 unnest(l_empty_array)          period
                                     left outer join puudumised p
                                                     on ltrim(rtrim(p.period))::text = ltrim(rtrim(period.period))::text
                                     left outer join puhkused   puhk
                                                     on ltrim(rtrim(puhk.period))::text = ltrim(rtrim(period.period))::text
                                     left outer join haigused   haig
                                                     on ltrim(rtrim(haig.period))::text = ltrim(rtrim(period.period))::text
                                     left outer join koolitused kol
                                                     on ltrim(rtrim(kol.period))::text = ltrim(rtrim(period.period))::text
                                     left outer join muud       muud
                                                     on ltrim(rtrim(muud.period))::text = ltrim(rtrim(period.period))::text
                         ),

            data as (
                             with
                                 exp as (
                                            select
                                                (
                                                    select
                                                        array_agg(distinct p_val order by p_val)
                                                    from
                                                        unnest(l_empty_array || periods::TEXT[]) as p_val
                                                    where
                                                        p_val is not null
                                                )                                                             as periods,
                                                coalesce(e.period, period.period)                             as period,
                                                coalesce(e.summa_kokku, 0)                                    as summa_kokku,
                                                coalesce(e.summa_periodis, 0)                                 as summa_periodis,
                                                coalesce(e.toopaevad_kokku, 0)                                as toopaevad_kokku,
                                                coalesce(e.kalendripaevad_kokku, 0)                           as kalendripaevad_kokku,
                                                puhad_kokku,
                                                puhkus_kokku,
                                                haigus_kokku,
                                                koolitus_kokku,
                                                muud_puudumised_kokku,
                                                konto,
                                                case when summa = 0 then null else summa end                  as summa,
                                                coalesce(e.toopaevad, period.toopaevad)                       as toopaevad,
                                                coalesce(e.kalendripaevad, period.kalendripaevad)             as kalendripaevad,
                                                coalesce(period.toopaevad_puudumisel, 0)                      as toopaevad_puudumisel,
                                                coalesce(e.puhad, period.puhad)                               as puhad,
                                                case
                                                    when v_puudumine.puudumiste_liik = 'HAIGUS'
                                                      or (v_puudumine.puudumiste_liik = 'PUHKUS' and v_puudumine.tyyp in (5, 50, 51))
                                                        then 0
                                                    else coalesce(e.puhad, period.puhad)
                                                end                                                           as puhad_arvestuses,
                                                --coalesce(period.puhkuse_kalendri_paevad, 0)::integer          as puhkus,
                                                coalesce(e.puhkus, 0)                                         as puhkus,
                                                --coalesce(period.haiguse_kalendri_paevad,0)::integer          as haigus,
                                                coalesce(e.haigus, 0)                                         as haigus,
                                                --coalesce(period.koolituse_kalendri_paevad, 0)::integer        as koolitus,
                                                coalesce(e.koolitus, 0)                                       as koolitus,
                                                coalesce(e.muud_puudumised, 0)                                as muud
                                            from
                                                expanded_data e
                                                    left outer join period on period.period::text = e.period::text
                                            order by e.period
                                 )
-- periods
                             SELECT
                                 'Period:'::varchar(20)                                                        as nimetus,
                                 MAX(CASE WHEN exp.period = periods[1] THEN exp.period::text END)::varchar(20) as "period_01",
                                 MAX(CASE
                                         WHEN exp.period = periods[2] THEN exp.period::text
                                     END)::varchar(20)                                                         as "period_02",
                                 MAX(CASE WHEN exp.period = periods[3] THEN exp.period::text END)::varchar(20) as "period_03",
                                 MAX(CASE WHEN exp.period = periods[4] THEN exp.period::text END)::varchar(20) as "period_04",
                                 MAX(CASE WHEN exp.period = periods[5] THEN exp.period::text END)::varchar(20) as "period_05",
                                 MAX(CASE WHEN exp.period = periods[6] THEN exp.period::text END)::varchar(20) as "period_06",
                                 ''                                                                            as kokku
                             FROM
                                 exp
                             union all
                             -- summa konto jargi
                             SELECT
                                 ('Konto: ' || exp.konto) ::varchar(20)                                             as nimetus,
                                 MAX(CASE WHEN exp.period = periods[1] THEN round(summa, 2)::text END)::varchar(20) as "01",
                                 MAX(CASE WHEN exp.period = periods[2] THEN round(summa, 2)::text END)::varchar(20) as "02",
                                 MAX(CASE WHEN exp.period = periods[3] THEN round(summa, 2)::text END)::varchar(20) as "03",
                                 MAX(CASE WHEN exp.period = periods[4] THEN round(summa, 2)::text END)::varchar(20) as "04",
                                 MAX(CASE WHEN exp.period = periods[5] THEN round(summa, 2)::text END)::varchar(20) as "05",
                                 MAX(CASE WHEN exp.period = periods[6] THEN round(summa, 2)::text END)::varchar(20) as "06",
                                 max(round(summa_kokku, 2))::text                                                   as kokku
                             FROM
                                 exp
                             group by exp.konto
                             union all
                             -- summa kokku
                             SELECT
                                 'Summa kokku: ' ::varchar(20)                                     as nimetus,
                                 MAX(CASE
                                         WHEN exp.period = periods[1]
                                             THEN round(summa_periodis, 2)::text END)::varchar(20) as "01",
                                 MAX(CASE
                                         WHEN exp.period = periods[2]
                                             THEN round(summa_periodis, 2)::text END)::varchar(20) as "02",
                                 MAX(CASE
                                         WHEN exp.period = periods[3]
                                             THEN round(summa_periodis, 2)::text END)::varchar(20) as "03",
                                 MAX(CASE
                                         WHEN exp.period = periods[4]
                                             THEN round(summa_periodis, 2)::text END)::varchar(20) as "04",
                                 MAX(CASE
                                         WHEN exp.period = periods[5]
                                             THEN round(summa_periodis, 2)::text END)::varchar(20) as "05",
                                 MAX(CASE
                                         WHEN exp.period = periods[6]
                                             THEN round(summa_periodis, 2)::text END)::varchar(20) as "06",
                                 max(round(summa_kokku, 2))::text                                  as kokku
                             FROM
                                 exp

                             UNION ALL
                             -- toopaevad
                             SELECT
                                 'Tööpaevad:' ::varchar(20)                                                      as nimetus,
                                 round(MAX(CASE WHEN exp.period = periods[1] THEN toopaevad END), 2)::varchar(20) as "01",
                                 round(MAX(CASE WHEN exp.period = periods[2] THEN toopaevad END), 2)::varchar(20) as "02",
                                 round(MAX(CASE WHEN exp.period = periods[3] THEN toopaevad END), 2)::varchar(20) as "03",
                                 round(MAX(CASE WHEN exp.period = periods[4] THEN toopaevad END), 2)::varchar(20) as "04",
                                 round(MAX(CASE WHEN exp.period = periods[5] THEN toopaevad END), 2)::varchar(20) as "05",
                                 round(MAX(CASE WHEN exp.period = periods[6] THEN toopaevad END), 2)::varchar(20) as "06",
                                 round(max(toopaevad_kokku), 2)::text                                            as kokku
                             FROM
                                 exp
                             UNION ALL
                             SELECT
                                 'Kalendripäevad :'::varchar(20)                                                                                         as nimetus,
                                 round(MAX(CASE WHEN exp.period = periods[1] THEN (kalendripaevad - puhad_arvestuses - puhkus - haigus - koolitus - muud) END), 2)::varchar(20) as "01",
                                 round(MAX(CASE WHEN exp.period = periods[2] THEN (kalendripaevad - puhad_arvestuses - puhkus - haigus - koolitus - muud) END), 2)::varchar(20) as "02",
                                 round(MAX(CASE WHEN exp.period = periods[3] THEN (kalendripaevad - puhad_arvestuses - puhkus - haigus - koolitus - muud) END), 2)::varchar(20) as "03",
                                 round(MAX(CASE WHEN exp.period = periods[4] THEN (kalendripaevad - puhad_arvestuses - puhkus - haigus - koolitus - muud) END), 2)::varchar(20) as "04",
                                 round(MAX(CASE WHEN exp.period = periods[5] THEN (kalendripaevad - puhad_arvestuses - puhkus - haigus - koolitus - muud) END), 2)::varchar(20) as "05",
                                 round(MAX(CASE WHEN exp.period = periods[6] THEN (kalendripaevad - puhad_arvestuses - puhkus - haigus - koolitus - muud) END), 2)::varchar(20) as "06",
                                 round(max(kalendripaevad_kokku), 2)::text                                                                               as kokku
                             FROM
                                 exp
                             UNION ALL
                             SELECT
                                 'Pühad:'::varchar(20)                                                    as nimetus,
                                 MAX(CASE WHEN exp.period = periods[1] THEN puhad::text END)::varchar(20) as "01",
                                 MAX(CASE WHEN exp.period = periods[2] THEN puhad::text END)::varchar(20) as "02",
                                 MAX(CASE WHEN exp.period = periods[3] THEN puhad::text END)::varchar(20) as "03",
                                 MAX(CASE WHEN exp.period = periods[4] THEN puhad::text END)::varchar(20) as "04",
                                 MAX(CASE WHEN exp.period = periods[5] THEN puhad::text END)::varchar(20) as "05",
                                 MAX(CASE WHEN exp.period = periods[6] THEN puhad::text END)::varchar(20) as "06",
                                 max(puhad_kokku)::text                                                   as kokku
                             FROM
                                 exp
                             UNION ALL
                             -- puhkused
                             SELECT
                                 'Puhkused:'::varchar(20)                                                  as nimetus,
                                 MAX(CASE WHEN exp.period = periods[1] THEN puhkus::text END)::varchar(20) as "01",
                                 MAX(CASE WHEN exp.period = periods[2] THEN puhkus::text END)::varchar(20) as "02",
                                 MAX(CASE WHEN exp.period = periods[3] THEN puhkus::text END)::varchar(20) as "03",
                                 MAX(CASE WHEN exp.period = periods[4] THEN puhkus::text END)::varchar(20) as "04",
                                 MAX(CASE WHEN exp.period = periods[5] THEN puhkus::text END)::varchar(20) as "05",
                                 MAX(CASE WHEN exp.period = periods[6] THEN puhkus::text END)::varchar(20) as "06",
                                 max(puhkus_kokku)::text                                                   as kokku
                             FROM
                                 exp
                             UNION ALL
                             -- haigused
                             SELECT
                                 'Haigused:'::varchar(20)                                                  as nimetus,
                                 MAX(CASE WHEN exp.period = periods[1] THEN haigus::text END)::varchar(20) as "01",
                                 MAX(CASE WHEN exp.period = periods[2] THEN haigus::text END)::varchar(20) as "02",
                                 MAX(CASE WHEN exp.period = periods[3] THEN haigus::text END)::varchar(20) as "03",
                                 MAX(CASE WHEN exp.period = periods[4] THEN haigus::text END)::varchar(20) as "04",
                                 MAX(CASE WHEN exp.period = periods[5] THEN haigus::text END)::varchar(20) as "05",
                                 MAX(CASE WHEN exp.period = periods[6] THEN haigus::text END)::varchar(20) as "06",
                                 max(haigus_kokku)::text                                                   as kokku
                             FROM
                                 exp
                             UNION ALL
                             -- koolitused
                             SELECT
                                 'Koolitused:'::varchar(20)                                                     as nimetus,
                                 round(MAX(CASE WHEN exp.period = periods[1] THEN koolitus END), 2)::varchar(20) as "01",
                                 round(MAX(CASE WHEN exp.period = periods[2] THEN koolitus END), 2)::varchar(20) as "02",
                                 round(MAX(CASE WHEN exp.period = periods[3] THEN koolitus END), 2)::varchar(20) as "03",
                                 round(MAX(CASE WHEN exp.period = periods[4] THEN koolitus END), 2)::varchar(20) as "04",
                                 round(MAX(CASE WHEN exp.period = periods[5] THEN koolitus END), 2)::varchar(20) as "05",
                                 round(MAX(CASE WHEN exp.period = periods[6] THEN koolitus END), 2)::varchar(20) as "06",
                                 round(max(koolitus_kokku), 2)::text                                            as kokku
                             FROM
                                 exp
                             UNION ALL
                             SELECT
                                 'muud puudumised:'::varchar(20)                                         as nimetus,
                                 MAX(CASE WHEN exp.period = periods[1] THEN muud::text END)::varchar(20) as "01",
                                 MAX(CASE WHEN exp.period = periods[2] THEN muud::text END)::varchar(20) as "02",
                                 MAX(CASE WHEN exp.period = periods[3] THEN muud::text END)::varchar(20) as "03",
                                 MAX(CASE WHEN exp.period = periods[4] THEN muud::text END)::varchar(20) as "04",
                                 MAX(CASE WHEN exp.period = periods[5] THEN muud::text END)::varchar(20) as "05",
                                 MAX(CASE WHEN exp.period = periods[6] THEN muud::text END)::varchar(20) as "06",
                                 max(muud_puudumised_kokku)::text                                        as kokku
                             FROM
                                 exp
                         )
        select
            d.nimetus,
            coalesce(d.period_01, '0')::varchar(20) as period_01,
            coalesce(d.period_02, '0')::varchar(20) as period_02,
            coalesce(d.period_03, '0')::varchar(20) as period_03,
            coalesce(d.period_04, '0')::varchar(20) as period_04,
            coalesce(d.period_05, '0')::varchar(20) as period_05,
            coalesce(d.period_06, '0')::varchar(20) as period_06,
            case
                when d.nimetus <> 'Period:' then round(coalesce(d.period_01::numeric, 0) +
                                                       coalesce(d.period_02::numeric, 0) +
                                                       coalesce(d.period_03::numeric, 0) +
                                                       coalesce(d.period_04::numeric, 0) +
                                                       coalesce(d.period_05::numeric, 0) +
                                                       coalesce(d.period_06::numeric, 0), 2)::varchar(20)
                else '0' end::varchar(20)           as kokku,
--            coalesce(d.kokku, '')::varchar(20)     as kokku,
            v_puudumine.allikas::varchar(20)        as allikas,
            v_puudumine.artikkel::varchar(20)       as artikkel,
            v_puudumine.tegev::varchar(20)          as tegev,
            v_puudumine.tunnus::varchar(20)         as tunnus
        from
            data d
        where
            l_jsonb_data is not null;
END ;
$BODY$ LANGUAGE 'plpgsql'
    VOLATILE
    COST 100;

GRANT EXECUTE ON FUNCTION palk.get_keskpalga_details(integer, TEXT, TEXT, JSONB) TO dbkasutaja;
GRANT EXECUTE ON FUNCTION palk.get_keskpalga_details(integer, TEXT, TEXT, JSONB) TO dbpeakasutaja;

-- 152069
/*
select *
from
    palk.get_keskpalga_details(156315, '20250301','20250831');
*/
/*

select * from palk.puudumine order by id desc limit 10


where lepingid = 41217 order by id desc limit 10

select * from palk.tooleping where parentid = 30885

select * from palk.puudumine where lepingid = 28310 and kpv1 > '2025-01-01'
select *
from
    palk.calc_avg_income_vacation(4824::INTEGER, '{
      "alg_kpv": "2025-01-01",
      "lopp_kpv": "2025-06-30",
      "isik_id": 30885,
      "puudumine_id": 153181

    }':: JSON)
order by avg_paeva_summa desc

*/
