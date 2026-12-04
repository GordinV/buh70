DROP FUNCTION IF EXISTS palk.calc_avg_income_vacation(INTEGER, params JSON);
DROP FUNCTION IF EXISTS palk.calc_avg_income_vacation_(INTEGER, params JSON);

--tahtpaevad
CREATE OR
    REPLACE FUNCTION palk.calc_avg_income_vacation(IN user_id INTEGER, IN params JSON)
    RETURNS TABLE
            (
                algorithm            varchar(100),
                selg                 TEXT,
                avg_paeva_summa      NUMERIC(12, 2),
                puhkuse_summa        NUMERIC(12, 2),
                arv_paevad_perioodis NUMERIC,
                leping_id            INTEGER,
                pohi_leping_id       INTEGER,
                konto                varchar(20),
                allikas              varchar(20),
                tegev                varchar(20),
                artikkel             varchar(20),
                tunnus               varchar(20),
                projekt              varchar(20),
                isik_id              INTEGER,
                isik                 varchar(254),
                amet                 varchar(254),
                eri_arvestus         boolean,
                error_code           INTEGER,
                result               INTEGER,
                error_message        TEXT,
                data                 JSONB
            )
AS
$BODY$
DECLARE
    l_isik_id                      INTEGER = params ->> 'isik_id';
    l_lopp_kpv                     DATE    = coalesce((params ->> 'lopp_kpv') :: DATE, current_date);
    l_alg_kpv                      DATE    = coalesce((params ->> 'alg_kpv') :: DATE, (l_lopp_kpv - interval '6 month'));
    l_rekvid                       INTEGER = (
                                                 select
                                                     u.rekvid
                                                 from
                                                     ou.userid u
                                                 where
                                                     u.id = user_id
                                                 limit 1
                                             );
    l_puudumine_id                 integer = params ->> 'puudumine_id'; -- for calculation algorithm continue salary
    l_kokkulepe_summa              numeric = params ->> 'kokkulepe_summa'; -- сумма по договоренности
    l_pohi_leping_id               integer = params ->> 'pohi_leping_id'; -- основной договор , для расчет дней
    l_jsonb_params                 jsonb;
    l_jsonb_periods                jsonb;
    l_puudumise_kpv1               date;
    l_puudumise_kpv2               date;
    l_puudumise_paevad             integer = 0;
    l_vs_kooded                    text[]; -- коды отсутсвий согласно вирософту для определения алгоритма расчета
    l_keskpalk_puhata_koodid       text[]  = '{ÕP}'; -- коды, для которых актуален расчет среднего
    l_keskpalk_koodid              text[]  = '{AP,  P, IP, LPA,  PL}'; -- коды, для которых актуален расчет среднего
    l_keskpalk_haiguse_koodid      text[]  = '{H, PIH}'; -- коды, для которых актуален расчет среднего
    l_keskpalk_toopaev_koodid      text[]  = '{K, VK, AT}'; -- коды, для которых актуален расчет среднего
    l_keskpalk_toopaev_tund_koodid text[]  = '{K}'; -- коды, для которых актуален расчет среднего в часах
    l_palk_koodid                  text[]  = '{P,TL, V}'; -- коды, для которых актуален расчет алгоритма продолжение ЗП
    l_kokkulepe_koodid             text[]  = '{P,K, PL, V,AT, TL}'; -- коды, для которых актуален расчет по договоренности
    l_minpalk_koodid               text[]  = '{ÕP}'; -- коды, для которых актуален расчет по договоренности
    kas_eametnik                   boolean = false; -- вычисляем, является ли этот работник чиновником
    kas_virtual                    boolean = coalesce((params ->> 'kas_virtual')::boolean, false);
    l_min_palk                     numeric = (
                                                 select
                                                     coalesce(pc.palk_miinium, 886)
--                                                minpalk
                                                 from
                                                     palk.palk_config pc
                                                 where
                                                       pc.rekvid = 63
                                                   and pc.status = 'active'
                                                 limit 1
                                             ); -- получаем константу мин ЗП для алгоритмов ÕP
    l_muud                         text ;
    l_puudumise_liik               text    = params ->> 'puudumise_liik'; -- вид отсутстви, если само отсутствие не задано
    l_puudumise_tyyp               integer; -- тип отсутствия
    l_puudumise_persent            numeric = 100;
    ULEAJA_KOEF                    numeric = 1.50; -- доплата за переработку


BEGIN

    -- ищем отсутствие, для которого идет расчет
    if l_puudumine_id is null then
        -- if no parameter, we will look for id to realise this algorith (temporaryly)

        with
            po as (
                      select
                          (po.properties ->> 'puudumise_id')::integer as puudumise_id
                      from
                          palk.palk_oper po
                      where
                            lepingid in (
                                            select
                                                id
                                            from
                                                palk.tooleping t
                                            where
                                                t.parentid = l_isik_id
                                        )
                        and po.rekvid = l_rekvid
                        and kpv >= l_lopp_kpv::date
                        and po.properties ->> 'puudumise_id' is not null
            )
        select
            p.id,
            p.kpv1,
            p.kpv2,
            pt.vs_kooded,
            p.muud,
            p.tyyp,
            coalesce(pt.protsenti, 100)
        into l_puudumine_id, l_puudumise_kpv1, l_puudumise_kpv2, l_vs_kooded, l_muud, l_puudumise_tyyp, l_puudumise_persent
        from
            palk.puudumine                               p
                left outer join palk.com_puudumiste_tyyp pt on pt.liik = p.puudumiste_liik and pt.id = p.tyyp

        where
              p.kpv1 > l_lopp_kpv
          and p.lepingid in (
                                select
                                    id
                                from
                                    palk.tooleping t
                                where
                                      t.rekvid = l_rekvid
                                  and (t.lopp is null or t.lopp >= l_lopp_kpv)
                                  and t.parentid = l_isik_id
                            )
          and p.status <> 'deleted'
          and p.id not in (
                              select
                                  puudumise_id
                              from
                                  po
                          )
        order by p.kpv1, p.id
        limit 1;


        -- все уже насчитано, неет свободных отпусков, берем последний
        if l_puudumine_id is null then
            select
                p.id,
                p.kpv1,
                p.kpv2,
                pt.vs_kooded,
                p.muud,
                p.tyyp,
                coalesce(pt.protsenti, 100)
            into l_puudumine_id, l_puudumise_kpv1, l_puudumise_kpv2, l_vs_kooded, l_muud, l_puudumise_tyyp, l_puudumise_persent
            from
                palk.puudumine                               p
                    left outer join palk.com_puudumiste_tyyp pt on pt.liik = p.puudumiste_liik and pt.id = p.tyyp
            where
                  kpv1 > l_lopp_kpv
              and kpv1 < gomonth(l_lopp_kpv, 2)
              and p.lepingid in (
                                    select
                                        id
                                    from
                                        palk.tooleping t
                                    where
                                          t.rekvid = l_rekvid
                                      and (t.lopp is null or t.lopp >= l_lopp_kpv)
                                      and t.parentid = l_isik_id
                                )
              and p.status <> 'deleted'
            order by p.kpv1 desc, p.id
            limit 1;
        end if;
    else
        select
            p.kpv1,
            p.kpv2,
            p.paevad,
            pt.vs_kooded,
            p.muud,
            p.tyyp,
            coalesce(pt.protsenti, 100)
        into l_puudumise_kpv1, l_puudumise_kpv2,l_puudumise_paevad, l_vs_kooded, l_muud, l_puudumise_tyyp, l_puudumise_persent
        from
            palk.puudumine                               p
                left outer join palk.com_puudumiste_tyyp pt on pt.liik = p.puudumiste_liik and pt.id = p.tyyp
        where
            p.id = l_puudumine_id;
    end if;

    if kas_virtual then
        select
            pt.id,
            pt.vs_kooded,
            coalesce(pt.protsenti, 100)
        into l_puudumise_tyyp, l_vs_kooded, l_puudumise_persent
        from
            palk.com_puudumiste_tyyp pt
        where
              pt.liik::text = l_puudumise_liik::text
          and pt.id = 1;

    end if;

    raise notice 'l_palk_koodid %, l_vs_koodid %',l_palk_koodid, l_vs_kooded;

    -- уменьшаем дни за счет отпусков и т.д.
    RETURN QUERY
        with
            puudumine as (
                             select
                                 id,
                                 month(p.kpv1)                                                    as kuu,
                                 year(p.kpv2)                                                     as aasta,
                                 p.kpv1                                                           as puudumise_alg_kpv,
                                 p.kpv2                                                           as puudumise_lopp_kpv,
                                 p.lepingid,
                                 month(case
                                           when year(l_alg_kpv) <> year(l_Lopp_kpv)
                                               then make_date(year(l_alg_kpv), 12, 31)
                                           else l_lopp_kpv end) - month(l_alg_kpv) +
                                 1                                                                as aasta_preemia_kuued,
                                 l_alg_kpv::date                                                  as alg_kpv,
                                 l_lopp_kpv                                                       as lopp_kpv,
                                 p.paevad                                                         as puudumise_paevad,
                                 coalesce((p.properties ->> 'arvestatud_paevad')::numeric,
                                          p.paevad::numeric)                                      as arvestatud_paevad,
                                 (p.properties ->> 'arvestatud_paevad_j')::numeric                as arvestatud_paevad_j,
                                 (p.properties ->> 'allikas_e')                                   as allikas_e,
                                 (p.properties ->> 'allikas_j')                                   as allikas_j,
                                 p.puudumiste_liik,
                                 p.tyyp,
                                 p.summa                                                          as puudumise_tunnid_kokku,
                                 coalesce((p.properties ->> 'uleajatunnid')::numeric, 0)::numeric as puudumise_uleaja_tunnid

                             from
                                 palk.puudumine p
                             where
                                   p.id = l_puudumine_id
                               and not kas_virtual
                             union all
                             select
                                 l_puudumine_id,
                                 month(current_date)    as kuu,
                                 year(current_date + 1) as aasta,
                                 current_date           as puudumise_alg_kpv,
                                 current_date + 1       as puudumise_lopp_kpv,
                                 l_pohi_leping_id       as lepingid,
                                 month(case
                                           when year(current_date) <> year(current_date + 1)
                                               then make_date(year(current_date), 12, 31)
                                           else current_date + 1 end) - month(current_date) +
                                 1                      as aasta_preemia_kuued,
                                 l_alg_kpv::date        as alg_kpv,
                                 l_lopp_kpv             as lopp_kpv,
                                 1::numeric             as puudumise_paevad,
                                 1::numeric             as arvestatud_paevad,
                                 0::numeric             as arvestatud_paevad_j,
                                 null::text             as allikas_e,
                                 null::text             as allikas_j,
                                 'PUHKUS',
                                 l_puudumise_tyyp,
                                 0::numeric             as puudumise_tunnid_kokku,
                                 0::numeric             as puudumise_uleaja_tunnid
                             where
                                 kas_virtual

                         ),
            params as
                (
                             select
                                 p.puudumise_alg_kpv,
                                 p.puudumise_lopp_kpv,
                                 p.alg_kpv::date                                      as kpv1,
                                 p.lopp_kpv::date                                     as kpv2,
                                 l_isik_id                                            as isik_id,
                                 p.lepingid                                           as leping_id,
                                 case
                                     when l_pohi_leping_id is null then p.lepingid
                                     else l_pohi_leping_id end                        as pohi_leping_id,
                                 p.id                                                 as puudumine_id,
                                 l_rekvid                                             as rekv_id,
                                 month(p.alg_kpv)                                     as kuu,
                                 year(p.alg_kpv)                                      as aasta,
                                 p.aasta_preemia_kuued,
                                 p.puudumise_paevad,
                                 p.puudumise_tunnid_kokku,
                                 p.puudumise_uleaja_tunnid,
                                 p.puudumise_tunnid_kokku - p.puudumise_uleaja_tunnid as puudumise_too_aja_tunnid,
                                 (
                                     select
                                         jsonb_agg(to_jsonb(p))
                                     from
                                         palk.fnc_get_periodis_from_date_range(jsonb_build_object(
                                                 'alg_kpv', p.puudumise_alg_kpv,
                                                 'lopp_kpv', p.puudumise_lopp_kpv)) p
                                 )                                                    as jsonb_periods,
                                 l_palk_koodid                                        as palk_koodid,
                                 jsonb_build_object(
                                         'alg_kpv', p.puudumise_alg_kpv,
                                         'lopp_kpv', p.puudumise_lopp_kpv)            as jsonb_params
                             from
                                 puudumine p
                         ),
            period as (
                             select
                                 qry.period,
                                 case
                                     when qry.period = to_char(qry.kpv1, 'YYYY-MM') then qry.kpv1
                                     else null end                                                               as kpv1,
                                 case when qry.period = to_char(qry.kpv2, 'YYYY-MM') then qry.kpv2 else null end as kpv2
                             from
                                 (
                                     select
                                         to_char(generate_series(
                                                         p.kpv1, -- начальная дата
                                                         p.kpv2, -- конечная дата
                                                         INTERVAL '1 month' -- шаг: 1 месяц
                                                 )::date, 'YYYY-MM') as period,
                                         p.kpv1                      as kpv1,
                                         p.kpv2                      as kpv2,
                                         day(p.kpv1)                 as alg_day,
                                         day(p.kpv2)                 as lopp_day
                                     from
                                         params p
                                 ) qry
                         ),
            periods as (
                             select
                                 params.leping_id,
                                 p.period,
                                 (palk.get_work_days(json_build_object('kuu',
                                                                       right(p.period, 2)::INTEGER,
                                                                       'aasta',
                                                                       left(p.period, 4)::INTEGER,
                                                                       'lepingid', null) ::JSON)) as toopaevad,
                                 (palk.get_days_of_month_in_period(right(p.period, 2)::INTEGER,
                                                                   left(p.period, 4)::INTEGER,
                                                                   null::date,
                                                                   null::date))                   as kalendripaevad,
                                 (palk.get_days_of_month_in_period(right(p.period, 2)::INTEGER,
                                                                   left(p.period, 4)::INTEGER,
                                                                   null::date,
                                                                   null::date, true, true,
                                                                   true))                         as puhad

                             from
                                 period p,
                                        params

                         ),
            pohi_leping as (
                             select
                                 t.id,
                                 t.algab   as pohi_leping_algus,
                                 t.ametnik as kas_ametnik
                             from
                                 palk.tooleping t,
                                 params         p
                             where
                                   t.parentid = p.isik_id
                               and t.rekvid = p.rekv_id
                               and (t.lopp is null or t.lopp > p.puudumise_alg_kpv)
                               and t.status < 3
                               and t.id = p.pohi_leping_id -- теперь назначаем
                             order by t.algab, t.palk
                             limit 1
                         ),

            lepingud as (
                             select
                                 tl.id,
                                 pl.pohi_leping_algus        as algab,
                                 tl.lopp,
                                 case
                                     when pl.pohi_leping_algus > p.kpv1 then pl.pohi_leping_algus
                                     else p.kpv1 end         as perioodi_alg, -- Если работник проработал у работодателя менее шести календарных месяцев, средняя заработная плата исчисляется исходя из календарных месяцев, за которые работнику наступил срок выплаты заработной платы.
                                 p.kpv2                      as perioodi_lopp,
                                 (
                                     select
                                         count(id)
                                     from
                                         cur_tahtpaevad t
                                     where
                                         make_date(t.aasta, t.kuu, t.paev) between
                                             case
                                                 when pohi_leping_algus > p.kpv1 then pohi_leping_algus
                                                 else p.kpv1 end::date
                                             and p.kpv2
                                 )                           as pidu_paevad_kokku,
                                 tl.palk * tl.koormus * 0.01 as palk,
                                 p.aasta_preemia_kuued,
                                 tl.toopaev
                             from
                                 palk.tooleping tl,
                                 pohi_leping    pl,
                                 params         p
                             where
                                   tl.id = p.leping_id
                               and tl.rekvid = p.rekv_id
                               and (tl.lopp is null or tl.lopp >= p.kpv1::date)
                               and coalesce(tl.lopp, p.kpv2) >= p.kpv1
                               and tl.status < 3
                         ),
            puudumiste_paevad as (
                                     -- все кроме обучения
                             select
                                 params.leping_id                                                      as lepingid,          -- подменяем отсутствия по основному договору на договор, который в расчете
--                                                                      p.lepingid,
                                 t.vs_kooded,
                                 case when params.kpv1 > p.kpv1 then params.kpv1 else p.kpv1 end::date as alg_puudumise_kpv, -- дата начала отсутствия с поправкой на период расчета
                                 case when params.kpv2 < p.kpv2 then params.kpv2 else p.kpv2 end       AS lopp_puudumise_kpv,
                                 (
                                     select
                                         count(id)
                                     from
                                         cur_tahtpaevad t
                                     where
                                         make_date(t.aasta, t.kuu, t.paev) between case when params.kpv1 > p.kpv1 then params.kpv1 else p.kpv1 end::date and case when params.kpv2 < p.kpv2 then params.kpv2 else p.kpv2 end
                                 )                                                                     as pidu_paevad_puhkusel,
                                 case
                                     when p.pohjus = 'HAIGUS' then (
                                                                       select
                                                                           count(id)
                                                                       from
                                                                           cur_tahtpaevad t
                                                                       where
                                                                           make_date(t.aasta, t.kuu, t.paev) between case when params.kpv1 > p.kpv1 then params.kpv1 else p.kpv1 end::date and case when params.kpv2 < p.kpv2 then params.kpv2 else p.kpv2 end
                                     )
                                     else 0 end                                                        as pigu_paevad_haigusel,
                                 p.katkestuse_paevad,
                                 p.katkestuse_toopaevad,
                                 to_char(
                                         case when params.kpv1 > p.kpv1 then params.kpv1 else p.kpv1 end::date,
                                         'YYYY-MM')                                                    as period,
                                 p.pohjus                                                              as liik,
                                 p.summa                                                               as tootunnid,
                                 0::numeric(12, 4)                                                     as koolituse_paevad
                             from
                                 palk.cur_puudumine                      p
                                     inner join palk.com_puudumiste_tyyp t
                                                on t.id = p.tyyp and t.liik::text = p.pohjus::text,
                                                                         params
                             where
                                   p.kpv1 <= params.kpv2::date
                               and p.lepingid = params.pohi_leping_id -- берем отсутствия по основному договору, заданному в рпараметрах
                               and create_date_range(case when p.kpv1 = p.kpv2 then p.kpv1 - 1 else p.kpv1 end,
                                                     p.kpv2, true) &&
                                   create_date_range(params.kpv1,
                                                     params.kpv2, true)
                               and t.vs_kooded <@
                                   array ['P','A', 'AP', 'AT', 'EMP', 'IP', 'LHP', 'LP', 'LPA', 'MTV', 'PIH', 'PL', 'PLP', 'TE', 'TLP', 'TP', 'V', 'VK', 'VP', 'ÕP',
                                       'AH','H', 'HD', 'HL', 'HP', 'PH', 'TI',
                                       'STR',
                                       'EKK', 'M']
                             union all
                             -- добавим колитусы
                             select
                                 params.leping_id                                                      as lepingid,          -- подменяем отсутствия по основному договору на договор, который в расчете
                                 p.vs_kooded,
                                 case when params.kpv1 > p.kpv1 then params.kpv1 else p.kpv1 end::date as alg_puudumise_kpv, -- дата начала отсутствия с поправкой на период расчета
                                 case when params.kpv2 < p.kpv2 then params.kpv2 else p.kpv2 end       AS lopp_puudumise_kpv,
                                 (
                                     select
                                         count(id)
                                     from
                                         cur_tahtpaevad t
                                     where
                                         make_date(t.aasta, t.kuu, t.paev) between case when params.kpv1 > p.kpv1 then params.kpv1 else p.kpv1 end::date and case when params.kpv2 < p.kpv2 then params.kpv2 else p.kpv2 end
                                 )                                                                     as pidu_paevad_puhkusel,
                                 0                                                                     as pigu_paevad_haigusel,
                                 p.katkestuse_paevad,
                                 p.katkestuse_toopaevad,
                                 to_char(
                                         case when params.kpv1 > p.kpv1 then params.kpv1 else p.kpv1 end::date,
                                         'YYYY-MM')                                                    as period,
                                 p.pohjus                                                              as liik,
                                 p.summa                                                               as tootunnid,
                                 p.koolituse_paevad::numeric(12, 4)                                    as koolituse_paevad
                             from
                                 (
                                     SELECT
                                         p.id,
                                         p.lepingid,
                                         p.kpv1,
                                         p.kpv2,
                                         p.paevad,
                                         p.summa,
                                         p.puudumiste_liik :: VARCHAR(20)                      AS pohjus,
                                         p.tyyp,
                                         t.rekvid,
                                         tyyp.eesti :: VARCHAR(20)                             AS liik,
                                         -- Формирование строкового представления периода (начало - конец) из JSON массива 'pk'.
                                         -- Берем дату из первого элемента (0) и дату из последнего элемента (length - 1).
                                         -- Добавлена проверка типа, чтобы избежать ошибок, если 'pk' не является массивом.
                                         CASE
                                             WHEN jsonb_typeof(p.properties -> 'pk') = 'array' THEN
                                                 COALESCE(
                                                         TO_CHAR((p.properties -> 'pk' -> 0 ->> 'kpv1')::DATE, 'DD.MM.YYYY') ||
                                                         '-' ||
                                                         TO_CHAR((p.properties -> 'pk' ->
                                                                  (jsonb_array_length(p.properties -> 'pk') - 1) ->>
                                                                  'kpv2')::DATE,
                                                                 'DD.MM.YYYY'),
                                                         '')::VARCHAR(25)
                                             ELSE ''
                                             END::VARCHAR(25)                                  AS katkestuse_period,

                                         -- Использование предварительно вычисленных сумм из LATERAL JOIN (см. ниже).
                                         -- Это быстрее, чем вызывать агрегатные функции внутри SELECT.
--                                                 COALESCE(pk_agg.sum_paevad, 0)::INTEGER               AS katkestuse_paevad,
--                                                 COALESCE(pk_agg.sum_toopaevad, 0)::INTEGER            AS katkestuse_toopaevad,
                                         0::integer                                            as katkestuse_paevad,
                                         0::INTEGER                                            as katkestuse_toopaevad,

                                         -- Получение кода отсутствия. Если он не задан в свойствах, берем список кодов из типа отсутствия.
                                         CASE
                                             WHEN p.properties ->> 'puudumiste_kood' IS NULL
                                                 THEN array_to_string(tyyp.vs_kooded, ',')
                                             ELSE p.properties ->> 'puudumiste_kood'
                                             END::VARCHAR(10)                                  AS puudumiste_kood,
                                         tyyp.vs_kooded,
                                         (p.properties ->> 'koolituse_paevad')::numeric(12, 4) as koolituse_paevad
                                     FROM
                                         params,
                                         palk.puudumine p
                                             INNER JOIN palk.tooleping t ON p.lepingid = t.id
                                             INNER JOIN palk.com_puudumiste_tyyp tyyp
                                                        ON tyyp.liik = p.puudumiste_liik AND p.tyyp = tyyp.id


                                     WHERE
                                           p.status <> 'deleted'
                                       and p.kpv1 <= params.kpv2::date
                                       and p.lepingid = params.pohi_leping_id -- берем отсутствия по основному договору, заданному в рпараметрах
                                       and create_date_range(case when p.kpv1 = p.kpv2 then p.kpv1 - 1 else p.kpv1 end,
                                                             p.kpv2, true) &&
                                           create_date_range(params.kpv1,
                                                             params.kpv2, true)
                                       and tyyp.vs_kooded <@ array ['K']

                                 ) p,
                                   params
                             where
                                   p.kpv1 <= params.kpv2::date
                               and p.lepingid = params.pohi_leping_id -- берем отсутствия по основному договору, заданному в рпараметрах
                               and create_date_range(case when p.kpv1 = p.kpv2 then p.kpv1 - 1 else p.kpv1 end,
                                                     p.kpv2, true) &&
                                   create_date_range(params.kpv1,
                                                     params.kpv2, true)

                             union all
                             -- добавим закешированные суммы
                             select
                                 s.siht_leping_id                                                   as lepingid, -- подменяем отсутствия по основному договору на договор, который в расчете
                                 s.vs_kooded,
                                 s.alg_puudumise_kpv,                                                            -- дата начала отсутствия с поправкой на период расчета
                                 s.lopp_puudumise_kpv,
                                 s.pidu_paevad_puhkusel,
                                 case when s.liik = 'HAIGUS' then s.pidu_paevad_puhkusel else 0 end as pigu_paevad_haigusel,
                                 s.katkestuse_paevad,
                                 s.katkestuse_toopaevad,
                                 s.period,
                                 s.liik,
                                 s.too_tunnid,
                                 0::numeric(12, 4)                                                  as koolituse_paevad

                             from
                                 palk.palk_paevad_cache_data s,
                                                             params
                             where
                                   s.siht_leping_id = params.pohi_leping_id
                               and s.period in (
                                                   select
                                                       p.period
                                                   from
                                                       periods p
                                               )
                         ),

            puudumised_periodi_jargi as (
                             select
                                 max(p.period)                    as period,
                                 max(p.lepingid)                  as lepingid,
                                 max(p.liik)                      as liik,
                                 max(p.periods)                   as periods,
                                 sum(p.periodi_puudumiste_paevad) as periodi_puudumiste_paevad,
                                 sum(p.pidu_paevad_puudumisel)    as pidu_paevad_puudumisel,
                                 sum(p.periodi_puhkuse_paevad)    as periodi_puhkuse_paevad,
                                 sum(p.periodi_haiguse_paevad)    as periodi_haiguse_paevad,
                                 sum(p.periodi_koolituse_paevad)  as periodi_koolituse_paevad,
                                 sum(p.periodi_muud_paevad)       as periodi_muud_paevad,
                                 sum(p.kalendripaevad)            as kalendripaevad,
                                 sum(p.toopaevad)                 as toopaevad,
                                 sum(p.puhad)                     as puhad
                             from
                                 (
                                     select
                                         pp.period,
                                         pp.lepingid,
                                         array_agg(pp.liik)                                                        as liik,
                                         array_agg(to_char(pp.alg_puudumise_kpv, 'DD.MM.YYYY') || ' - ' ||
                                                   to_char(pp.lopp_puudumise_kpv, 'DD.MM.YYYY')::text ||
                                                   ', paevad:' ||
                                                   ((pp.lopp_puudumise_kpv - pp.alg_puudumise_kpv) + 1 -
                                                    case
                                                        when pp.vs_kooded <@ '{ÕP}' then 0
                                                        else 1 end * --поправил 08.06.2026 В.Б
--                                                    case when pp.vs_kooded <@ '{H,ÕP}' then 0 else 1 end *
                                                    (pidu_paevad_puhkusel - pigu_paevad_haigusel) -
                                                    pp.katkestuse_toopaevad)::text)                                as periods,
                                         sum((pp.lopp_puudumise_kpv - pp.alg_puudumise_kpv) + 1 -
                                             -- кроме больничного и учебного
                                             case
                                                 when pp.vs_kooded <@ '{ÕP}' then 0
                                                 else 1 end * --поправил 08.06.2026 В.Б
--                                             case when pp.vs_kooded <@ '{H,ÕP}' then 0 else 1 end *
                                             (pidu_paevad_puhkusel - pigu_paevad_haigusel) -
                                             pp.katkestuse_paevad)                                              as periodi_puudumiste_paevad,
                                         sum(pidu_paevad_puhkusel - pigu_paevad_haigusel)                          as pidu_paevad_puudumisel,
                                         sum(case
                                                 when pp.liik = 'PUHKUS' then (
                                                     (pp.lopp_puudumise_kpv - pp.alg_puudumise_kpv) + 1 -
                                                     pidu_paevad_puhkusel - pp.katkestuse_paevad)
                                                 else 0 end)                                                       as periodi_puhkuse_paevad,
                                         sum(case
                                                 when pp.liik = 'HAIGUS' then (
                                                     (pp.lopp_puudumise_kpv - pp.alg_puudumise_kpv) + 1 -
                                                     case
                                                         when pp.vs_kooded <@ '{H,ÕP}' then 0
                                                         else 1 end * --поправил 08.06.2026 В.Б
--                                                     case when pp.vs_kooded <@ '{H,ÕP}' then 0 else 1 end *
                                                     pidu_paevad_puhkusel + pigu_paevad_haigusel -
                                                     pp.katkestuse_toopaevad)
                                                 else 0 end)                                                       as periodi_haiguse_paevad,
                                         sum(case
                                                 when pp.liik = 'KOOLITUS' then (pp.tootunnid / 8)
                                                 else 0 end)::numeric                                              as periodi_koolituse_paevad,
                                         sum(case
                                                 when pp.liik not in ('HAIGUS', 'PUHKUS', 'KOOLITUS') then (
                                                     (pp.lopp_puudumise_kpv - pp.alg_puudumise_kpv) + 1 -
                                                     pidu_paevad_puhkusel - pp.katkestuse_toopaevad)
                                                 else 0 end)                                                       as periodi_muud_paevad,
                                         0                                                                         as kalendripaevad,
                                         sum(-1 *
                                             palk.get_work_days(jsonb_build_object('alg_kpv', pp.alg_puudumise_kpv,
                                                                                   'lopp_kpv',
                                                                                   pp.lopp_puudumise_kpv):: JSON)) as toopaevad,

                                         sum
                                         (pigu_paevad_haigusel)                                                    as puhad
                                     from
                                         puudumiste_paevad pp
                                     group by pp.lepingid, pp.period
                                     union all
                                     select
                                         p.period,
                                         0    as lepingid,
                                         null as liik,
                                         null as periods,
                                         0    as periodi_puudumiste_paevad,
                                         0    as pidu_paevad_puudumisel,
                                         0    as periodi_puhkuse_paevad,
                                         0    as periodi_haiguse_paevad,
                                         0    as periodi_koolituse_paevad,
                                         0    as periodi_muud_paevad,
                                         p.kalendripaevad,
                                         p.toopaevad,
                                         p.puhad
                                     from
                                         periods p
--                                     group by p.period
--                                     order by p.period
                                 ) p
                         ),
            -- убрал группировку по догорам чтобы схлопнуть расчет рабюдней
            puudumised as (
                             select
                                 max(
                                         case
                                             when pp.lepingid is null or empty(
                                                     pp.lepingid) then params.leping_id
                                             else pp.lepingid end)  as lepingid,
                                 array_agg(
                                         array_to_string(
                                                 case
                                                     when periods[
                                                         0] is null then (
                                                                             select
                                                                                 array_agg(
                                                                                         period)
                                                                             from
                                                                                 periods
                                                     )
                                                     else pp.periods end, '.'
                                         ))                         as periods,
                                 array_agg(
                                         array_to_string(
                                                 pp.periods, '.'))  as periods_for_selg,
                                 sum(
                                         periodi_puudumiste_paevad) as puudumiste_paevad,
                                 sum(
                                         pp.toopaevad)              as toopaevad
                             from
                                 puudumised_periodi_jargi pp,
                                                          params
                         ),
            paevad as (
                             select
                                 l.id                                                   as lepingid,
                                 l.perioodi_alg,
                                 l.perioodi_lopp,
                                 coalesce(
                                         p.puudumiste_paevad, 0)                        as puudumised,
                                 coalesce(
                                         array_to_string(
                                                 get_unique_value_from_array(
                                                         p.periods_for_selg), ','), '') as puudumiste_periods,
                                 l.pidu_paevad_kokku                                    as pidu_paevad,
                                 (
                                     l.perioodi_lopp - l.perioodi_alg) + 1              as kalendri_paevad,
                                 (
                                     l.perioodi_lopp - l.perioodi_alg) + 1 - coalesce(
                                         p.puudumiste_paevad, 0) -
                                 l.pidu_paevad_kokku                                    as arvestatud_paevad,
                                 p.toopaevad,
                                 (
                                     l.perioodi_lopp - l.perioodi_alg) + 1 -
                                 coalesce(
                                         p.puudumiste_paevad, 0)                        as kal_paevad_puhata
                             from
                                 lepingud                       l
                                     left outer join puudumised p
                                                     on l.id = p.lepingid
                         ),
            kontod as (
                             with
                                 puudumise_kontod as (
                                                         select
                                                             kood                                                   as konto,
                                                             (
                                                                 l.properties::jsonb ->> 'puudumise_tyyp')::integer as puudumise_tyyp,
                                                             (
                                                                 select
                                                                     case
                                                                         when (
                                                                             konto_tyyp ->> 'puhkuse_konto')::boolean
                                                                             then 'PUHKUS'
                                                                         when (
                                                                             konto_tyyp ->> 'haiguse_konto')::boolean
                                                                             then 'HAIGUS'
                                                                         when (
                                                                             konto_tyyp ->> 'lisatasu_konto')::boolean
                                                                             then 'LISATASU'
                                                                         when (
                                                                             konto_tyyp ->> 'koolituse_konto')::boolean
                                                                             then 'KOOLITUS'
                                                                         else 'MUUD'
                                                                         END::varchar(20)
                                                                 from
                                                                     libs.get_konto_laiendus(
                                                                             l.kood::text) as konto_tyyp
                                                             )                                                      as konto_tyyp
                                                         from
                                                             libs.library l
                                                         where
                                                               l.library = 'KONTOD'
                                                           and status < 3
                                                               -- только счета ЗП
--                                                           and l.kood like '500%'
                                                           and l.kood in (
                                                                             select
                                                                                 kontod.konto
                                                                             from
                                                                                 (
                                                                                     select distinct
                                                                                         l.properties::jsonb ->> 'konto' as konto
                                                                                     from
                                                                                         libs.library l,
                                                                                         params       p
                                                                                     where
                                                                                           l.library = 'PALK'
                                                                                       and status < 3
                                                                                       and l.rekvid = p.rekv_id
                                                                                       and l.properties::jsonb ->> 'liik' = '1'
                                                                                 ) kontod
                                                                             where
                                                                                   kontod.konto is not null
                                                                               and not empty(
                                                                                     kontod.konto)
                                                                               and kontod.konto not like (
                                                                                 '202%')

                                                                         )
                                 )

                             select distinct
                                 max(
                                         l.properties::jsonb ->> 'konto') as konto,
                                 pk.lepingid
                             FROM
                                 palk.cur_palk_kaart         pk
                                     inner join libs.library l
                                                on pk.libid = l.id,
                                 puudumine                   p
                             where
                                   -- только начисления
                                   l.properties::jsonb ->> 'liik' = '1'
                                   -- только конто заданного отсутствия
                               and l.properties::jsonb ->> 'konto' in (
                                                                          select
                                                                              k.konto
                                                                          from
                                                                              puudumise_kontod k
                                                                          where
                                                                              --приведем все типы учебного отпуска к типу номер 5
                                                                              (
                                                                                  k.puudumise_tyyp is null
                                                                                      or
                                                                                  k.puudumise_tyyp in (
                                                                                                          select
                                                                                                              p.tyyp
                                                                                                          union all
                                                                                                          select
                                                                                                              case when p.tyyp = 50 then 5 end::integer
                                                                                                          where
                                                                                                              p.tyyp = 50
                                                                                                          union all
                                                                                                          select
                                                                                                              case when p.tyyp = 51 then 5 end::integer
                                                                                                          where
                                                                                                              p.tyyp = 51
                                                                                                      )
                                                                                  )
                                                                      )

                               and l.properties::jsonb ->> 'konto' in (
                                                                          select
                                                                              unnest(
                                                                                      puhkused_kontod)
                                                                          from
                                                                              palk.     palk_kulu_kontod
                                                                            , puudumine p
                                                                          where
                                                                              p.puudumiste_liik::text = 'PUHKUS'
                                                                            and p.tyyp not in (
                                                                                               5, 50, 51, 7, 9, 11, 14,
                                                                                               15) --за исключением учебного отпуска
                                                                          UNION ALL
                                                                          -- vabapaev
                                                                          select
                                                                              (
                                                                                  pkk.konto)
                                                                          from
                                                                              (
                                                                                  select
                                                                                      unnest(
                                                                                              puhkused_kontod) as konto
                                                                                  from
                                                                                      palk.palk_kulu_kontod
                                                                              )         pkk
                                                                            , puudumine p
                                                                          where
                                                                              p.puudumiste_liik::text = 'PUHKUS'
                                                                            and p.tyyp in (
                                                                                           14, 15) -- свободный день
                                                                            and pkk.konto like '%002'
                                                                          UNION ALL
                                                                          select
                                                                              unnest(
                                                                                      koolitus_kontod)
                                                                          from
                                                                              palk.     palk_kulu_kontod
                                                                            , puudumine p
                                                                          where
                                                                              p.puudumiste_liik::text = 'KOOLITUS'
                                                                          UNION ALL
                                                                          --komandeering
                                                                          select
                                                                              unnest(
                                                                                      pohi_palk_kontod)
                                                                          from
                                                                              palk.     palk_kulu_kontod
                                                                            , puudumine p
                                                                          where
                                                                              p.puudumiste_liik::text = 'KOMANDEERING'
                                                                          union all
                                                                          select
                                                                              '103560'::text
                                                                          from
                                                                              puudumine p
                                                                          where
                                                                                p.puudumiste_liik::text = 'PUHKUS'
                                                                            and p.tyyp in (
                                                                                           7, 9)
                                                                          union all
                                                                          --õppepuhkus
                                                                          select
                                                                              pkk.konto::text
                                                                          from
                                                                              (
                                                                                  select
                                                                                      unnest(
                                                                                              puhkused_kontod) as konto
                                                                                  from
                                                                                      palk.palk_kulu_kontod
                                                                              )         pkk
                                                                            , puudumine p
                                                                          where
                                                                                pkk.konto like '%23'
                                                                            and p.puudumiste_liik::text = 'PUHKUS'
                                                                            and p.tyyp in (
                                                                                           5, 50, 51)
                                                                          union all
                                                                          -- Puudega täisealise isiku hooldaja puhkus
                                                                          select
                                                                              pkk.konto::text
                                                                          from
                                                                              (
                                                                                  select
                                                                                      unnest(
                                                                                              huvitised_kontod) as konto
                                                                                  from
                                                                                      palk.palk_kulu_kontod
                                                                              )         pkk
                                                                            , puudumine p
                                                                          where
                                                                                pkk.konto like '%701'
                                                                            and p.puudumiste_liik::text = 'PUHKUS'
                                                                            and p.tyyp = 11
                                                                          union all
                                                                          -- haigus
                                                                          select
                                                                              pkk.konto::text
                                                                          from
                                                                              (
                                                                                  select
                                                                                      unnest(
                                                                                              pk.huvitised_kontod) as konto
                                                                                  from
                                                                                      palk.palk_kulu_kontod pk
                                                                              )         pkk
                                                                            , puudumine p
                                                                          where
                                                                                pkk.konto like '%701'
                                                                            and p.puudumiste_liik::text = 'HAIGUS'
                                                                            and p.tyyp = 1

                                                                      )
                               and pk.lepingid in (
                                                      select
                                                          id
                                                      from
                                                          lepingud
                                                  )
                               AND pk.status
                                       < 3
                             group by
                                 pk.lepingid
                         ),
            pk as (
                             SELECT
                                 pk.id                              as pk_id,
                                 pk.libid                           AS id,
                                 pk.liik,
                                 empty(
                                         pk.asutusest::INTEGER)     AS is_asutusest,
                                 pk.tululiik,
                                 empty(
                                         percent_::INTEGER)         AS is_percent,
                                 pk.tunnus,
                                 pk.tunnusid::INTEGER               AS tunnusid,
                                 pk.minsots,
                                 pk.objekt,
                                 l.properties::jsonb ->> 'konto'    as konto,
                                 l.properties::jsonb ->> 'tegev'    as tegev,
                                 l.properties::jsonb ->> 'artikkel' as artikkel,
                                 l.properties::jsonb ->> 'allikas'  as allikas

                             FROM
                                 palk.cur_palk_kaart         pk
                                     inner join libs.library l
                                                on pk.libid = l.id,
                                                             params
                             where
                                   -- только начисления
                                   l.properties::jsonb ->> 'liik' = '1'
                                   -- только заданный вид отсутствия
                               and l.properties::jsonb ->> 'konto' in (
                                                                          select
                                                                              unnest(
                                                                                      puhkused_kontod)
                                                                          from
                                                                              palk.palk_kulu_kontod pkk
                                                                            , puudumine             p
                                                                          where
                                                                              p.puudumiste_liik::text = 'PUHKUS'
                                                                            and p.tyyp not in (
                                                                                               7, 9,
                                                                                               11) --за исключением учебного отпуска
                                                                          UNION ALL
                                                                          select
                                                                              unnest(
                                                                                      huvitised_kontod)
                                                                          from
                                                                              palk.palk_kulu_kontod pkk
                                                                            , puudumine             p
                                                                          where
                                                                                p.puudumiste_liik::text = 'PUHKUS'
                                                                            and p.tyyp not in (
                                                                                               7, 9)
                                                                          UNION ALL
                                                                          select
                                                                              '103560'::text
                                                                          from
                                                                              palk.palk_kulu_kontod pkk
                                                                            , puudumine             p
                                                                          where
                                                                                p.puudumiste_liik::text = 'PUHKUS'
                                                                            and p.tyyp in (
                                                                                           7, 9)
                                                                          union all
                                                                          select
                                                                              unnest(
                                                                                      koolitus_kontod)
                                                                          from
                                                                              palk.palk_kulu_kontod pkk
                                                                            , puudumine             p
                                                                          where
                                                                              p.puudumiste_liik::text = 'KOOLITUS'
                                                                          UNION ALL
                                                                          select
                                                                              unnest(
                                                                                      pohi_palk_kontod)
                                                                          from
                                                                              palk.palk_kulu_kontod pkk
                                                                            , puudumine             p
                                                                          where
                                                                              p.puudumiste_liik::text = 'KOMANDEERING'
                                                                          union all
                                                                          -- haigus
                                                                          select
                                                                              unnest(
                                                                                      huvitised_kontod)
                                                                          from
                                                                              palk.palk_kulu_kontod pkk
                                                                            , puudumine             p
                                                                          where
                                                                              p.puudumiste_liik::text = 'HAIGUS'
                                                                      )
                               and lepingid = params.leping_id
                               AND pk.status
                                       < 3
                             order by id desc
                             limit 1 -- берем один, последний

                         ),
            arveldus_periodi_jargi as (
                             select
                                 'Arveldus'                   as algoritm,
                                 a.lepingid                   as lepingid,
                                 array_agg(
                                         a.used_palk_koodid)  as used_palk_koodid,
                                 a.konto,
                                 a.tegev,
                                 a.allikas,
                                 a.artikkel,
                                 a.tunnus,
                                 coalesce(
                                         a.period, p.period)  as period,
                                 sum(
                                         coalesce(
                                                 a.summa, 0)) as summa
                             from
                                 periods p
                                     left outer join
                                     (
                                         -- начисления , которые идут в расчет
                                         select
                                             po.lepingid,
                                             (
                                                 po.summa)                                    as summa,
                                             ltrim(
                                                     rtrim(
                                                             lib.kood))                       as used_palk_koodid,
                                             po.kood1                                         as tegev,
                                             po.kood2                                         as allikas,
                                             po.kood5                                         as artikkel,
                                             coalesce(
                                                     case
                                                         when empty(
                                                                 po.tunnus) then lib.properties::jsonb ->> 'tunnus'
                                                         else po.tunnus end, '')::varchar(20) as tunnus,
                                             TO_CHAR(
                                                     po.kpv, 'YYYY-MM')                       as period,
                                             po.konto
                                         from
                                             palk.palk_oper              po
                                                 inner join lepingud     l
                                                            on l.id = po.lepingid
                                                                and po.kpv >= l.perioodi_alg and
                                                               po.kpv <= l.perioodi_lopp
                                                 inner join libs.library lib on lib.id = po.libid
                                                 and (
                                                         lib.properties::jsonb ->> 'liik')::integer = 1,
                                             params                      p
                                         where
                                               po.summa <> 0
                                           and po.properties ->> 'paranduse_kpv' is null
--                                     and po.lepingid = l_pohi_leping_id
                                           and po.konto in (
                                                               SELECT
                                                                   unnest(
                                                                           p.pohi_palk_kontod)
                                                               from
                                                                   palk.palk_kulu_kontod p
                                                               union
                                                               SELECT
                                                                   unnest(
                                                                           p.lisa_tasud_kontod)
                                                               from
                                                                   palk.palk_kulu_kontod p
                                                               union
                                                               SELECT
                                                                   unnest(
                                                                           p.preemiad_kontod)
                                                               from
                                                                   palk.palk_kulu_kontod p
                                                           )
                                         -- korrigeerimised
                                         union all
                                         select
                                             po.lepingid,
                                             (
                                                 po.summa)                                                    as summa_kokku,
                                             ltrim(
                                                     rtrim(
                                                             lib.kood))                                       as used_palk_koodid,
                                             po.kood1                                                         as tegev,
                                             po.kood2                                                         as allikas,
                                             po.kood5                                                         as artikkel,
--                                po.tunnus                  as tunnus,
                                             coalesce(
                                                     case
                                                         when empty(
                                                                 po.tunnus) then lib.properties::jsonb ->> 'tunnus'
                                                         else po.tunnus end, '')::varchar(20)                 as tunnus,
                                             TO_CHAR(
                                                     (
                                                         po.properties ->> 'paranduse_kpv')::date, 'YYYY-MM') as period,
                                             po.konto
                                         from
                                             palk.palk_oper              po
                                                 inner join lepingud     l
                                                            on l.id = po.lepingid
                                                 inner join libs.library lib on lib.id = po.libid
                                                 and (
                                                         lib.properties::jsonb ->> 'liik')::integer = 1
                                         where
                                               po.summa <> 0
--                                     and po.lepingid = l_pohi_leping_id
                                           and po.properties ->> 'paranduse_kpv' is not null
                                           and (
                                                   po.properties ->> 'paranduse_kpv')::date >= l.perioodi_alg
                                           and (
                                                   po.properties ->> 'paranduse_kpv')::date <= l.perioodi_lopp
                                           and po.konto in (
                                                               SELECT
                                                                   unnest(
                                                                           p.pohi_palk_kontod)
                                                               from
                                                                   palk.palk_kulu_kontod p
                                                               union
                                                               SELECT
                                                                   unnest(
                                                                           p.lisa_tasud_kontod)
                                                               from
                                                                   palk.palk_kulu_kontod p
                                                               union
                                                               SELECT
                                                                   unnest(
                                                                           p.preemiad_kontod)
                                                               from
                                                                   palk.palk_kulu_kontod p
                                                           )
                                         union all
                                         -- aasta preemiad
                                         -- начисления , которые идут в расчет
                                         select
                                             po.lepingid,
                                             round(
                                                     (
                                                         po.summa / 12) * p.aasta_preemia_kuued, 2) as summa_kokku,
                                             ltrim(
                                                     rtrim(
                                                             lib.kood))                             as used_palk_koodid,
                                             po.kood1                                               as tegev,
                                             po.kood2                                               as allikas,
                                             po.kood5                                               as artikkel,
                                             coalesce(
                                                     case
                                                         when empty(
                                                                 po.tunnus) then lib.properties::jsonb ->> 'tunnus'
                                                         else po.tunnus end, '')::varchar(20)       as tunnus,
                                             TO_CHAR(
                                                     po.kpv, 'YYYY-MM')                             as period,
                                             po.konto
                                         from
                                             palk.palk_oper              po
                                                 inner join lepingud     l
                                                            on l.id = po.lepingid
                                                                and po.kpv >= l.perioodi_alg and
                                                               po.kpv <= l.perioodi_lopp
                                                 inner join libs.library lib on lib.id = po.libid
                                                 and (
                                                         lib.properties::jsonb ->> 'liik')::integer = 1,
                                             params                      p
                                         where
                                               po.summa <> 0
                                           and p.aasta_preemia_kuued > 0
                                           and po.properties ->> 'paranduse_kpv' is null
--                                     and po.lepingid = l_pohi_leping_id
                                           and po.konto in (
                                                               SELECT
                                                                   unnest(
                                                                           p.aasta_preemiad_kontod)
                                                               from
                                                                   palk.palk_kulu_kontod p
                                                           )

                                         -- кешированные данные
                                         union all
                                         select
                                             po.siht_leping_id                           as lepingid,
                                             (
                                                 po.summa)                               as summa,
                                             'IMPORT'                                    as used_palk_koodid,
                                             coalesce(
                                                     pk.tegev, po.kood1)::varchar(20)    as tegev,
                                             coalesce(
                                                     pk.allikas, po.kood2)::varchar(20)  as allikas,
                                             coalesce(
                                                     pk.artikkel, po.kood5)::varchar(20) as artikkel,
                                             coalesce(
                                                     pk.tunnus, po.tunnus)::varchar(20)  as tunnus,
                                             TO_CHAR(
                                                     po.period, 'YYYY-MM')               as period,
                                             coalesce(
                                                     pk.konto, po.konto)::varchar(20)    as konto
                                         from
                                             palk.palk_summad_cache_data po
                                                 inner join lepingud     l
                                                            on l.id = po.siht_leping_id,
                                             params                      p,
                                                                         pk -- данные из карты работника
                                         where
                                               po.summa <> 0
                                           and po.period >= p.kpv1
                                           and po.period <= p.kpv2
                                           and po.konto in (
                                                               SELECT
                                                                   unnest(
                                                                           p.pohi_palk_kontod)
                                                               from
                                                                   palk.palk_kulu_kontod p
                                                               union
                                                               SELECT
                                                                   unnest(
                                                                           p.lisa_tasud_kontod)
                                                               from
                                                                   palk.palk_kulu_kontod p
                                                               union
                                                               SELECT
                                                                   unnest(
                                                                           p.preemiad_kontod)
                                                               from
                                                                   palk.palk_kulu_kontod p
                                                           )


                                     )   a
                                     on p.period = a.period
                             --,details
                             group by
                                 a.lepingid, a.konto,
                                 coalesce(
                                         a.period, p.period), a.tegev,
                                 a.allikas, a.artikkel,
                                 a.tunnus --, a.algoritm , a.projekt
                         ),
            puudumised_ilma_arvetusteta_periodi_jargi as (
                             select
                                 jsonb_agg(
                                         jsonb_build_object(
                                                 'period', p.period,
                                                 'summa', 0,
                                                 'konto', '',
                                                 'toopaevad', ppj.toopaevad::integer,
                                                 'kalendripaevad', ppj.kalendripaevad::integer,
                                                 'puhad', ppj.puhad,
                                                 'puhkus', ppj.periodi_puhkuse_paevad,
                                                 'haigus', ppj.periodi_haiguse_paevad,
                                                 'koolitus', ppj.periodi_koolituse_paevad,
                                                 'muud_puudumised', ppj.periodi_muud_paevad
                                         )) as lisa
                             from
                                 periods                                 p
                                     inner join puudumised_periodi_jargi ppj
                                                on ppj.period = p.period

                             --,details
                             where
                                 p.period not in (
                                                     select distinct
                                                         a.period
                                                     from
                                                         arveldus_periodi_jargi a
                                                     where
                                                         coalesce(
                                                                 summa
                                                             , 0) <> 0
                                                 )
                         ),
            arveldus as (
                             select
                                 'Arveldus'                                as algoritm,
                                 a.lepingid,
                                 max(
                                         a.konto)                          as konto,
                                 a.tegev,
                                 a.allikas,
                                 a.artikkel,
                                 a.tunnus,
                                 array_agg(
                                         array_to_string(
                                                 a.used_palk_koodid, ',')) as used_palk_koodid,
                                 sum(
                                         a.summa)                          as summa_kokku,
                                 jsonb_agg(
                                         jsonb_build_object(
                                                 'period', a.period,
                                                 'summa', summa,
                                                 'konto', a.konto,
                                                 'toopaevad', p.toopaevad::integer,
                                                 'kalendripaevad', p.kalendripaevad::integer,
                                                 'puhad', p.puhad,
                                                 'puhkus', p.periodi_puhkuse_paevad,
                                                 'haigus', p.periodi_haiguse_paevad,
                                                 'koolitus', p.periodi_koolituse_paevad,
                                                 'muud_puudumised', p.periodi_muud_paevad
                                         )) || coalesce(
                                         pa.lisa, '[]'::jsonb)             as lisa,
                                 params.jsonb_periods                      as details

                             from
                                 arveldus_periodi_jargi                       a
                                     left outer join puudumised_periodi_jargi p
                                                     on p.period = a.period,
                                                                              params,
                                 puudumised_ilma_arvetusteta_periodi_jargi    pa
                             --                             where                                 coalesce(summa, 0) <> 0
                             -- только для заданных видов отсутствия
                             --,details
                             group by
                                 a.lepingid, a.tegev, a.allikas, a.artikkel, a.tunnus, params.jsonb_periods, pa.lisa
                         ),

/*            -- продолжение ЗП (старая версия, по дням)
            palk_leping_ as (
                             with
                                 palk as (
                                             select
                                                 l.id as leping_id,
                                                 params.puudumise_alg_kpv,
                                                 params.puudumise_lopp_kpv,
                                                 l.palk,
                                                 (
                                                     select
                                                         kuu_summa
                                                     from
                                                         libs.proj_laiendus          pl
                                                             inner join libs.library p on p.id = pl.proj_id
                                                     where
                                                           pl.leping_id = l.id
                                                       and (p.properties::JSONB ->> 'proj_kuni')::DATE >= current_date
                                                       and p.kood in (
                                                                         select
                                                                             l.properties::JSONB ->> 'proj'
                                                                         from
                                                                             palk.palk_kaart             pk
                                                                                 inner join libs.library l on l.id = pk.libid
                                                                         where
                                                                               pk.lepingid = l.id
                                                                           and l.properties::JSONB ->> 'proj' is not null
                                                                     )
                                                     order by (p.properties::jsonb ->> 'proj_alates')::date desc
                                                     limit 1
                                                 )    as proj_palk

                                             from
                                                 lepingud l,
                                                          params
                                 )


                             select
                                 palk.leping_id                                                as leping_id,
                                 p.period_start,
                                 p.period_finish,
                                 p.work_days_in_period,
                                 p.work_days_in_month,
                                 sum(p.work_days_in_period) over (partition by palk.leping_id) as arv_days,
                                 palk.puudumise_alg_kpv,
                                 palk.puudumise_lopp_kpv,
                                 coalesce(palk.proj_palk, palk.palk)                           as palk,
                                 round((coalesce(palk.proj_palk, palk.palk) / p.work_days_in_month), 2) *
                                 p.work_days_in_period                                         as arv_palk,
                                 'Period: ' || to_char(p.period_start, 'DD.MM.YYYY') || '-' ||
                                 to_char(p.period_finish, 'DD.MM.YYYY') || 'kuu tööpäevad:' ||
                                 p.work_days_in_month::text ||
                                 ' periodi tööpäevad:' || p.work_days_in_period::text          as selg
                             from
                                 palk,
                                 params,
                                 palk.fnc_get_periodis_from_date_range(params.jsonb_params) p
                             where
                                   coalesce(l_puudumine_id, 0) > 0
                                   -- только для заданных видов отсутствия
                               and l_palk_koodid @> l_vs_kooded
                         ),
*/ -- продолжение ЗП (новая версия, по часам)
            palk_leping as (
                             with
                                 palk as (
                                             select
                                                 l.id as leping_id,
                                                 params.puudumise_alg_kpv,
                                                 params.puudumise_lopp_kpv,
                                                 l.palk,
                                                 l.toopaev,
                                                 (
                                                     select
                                                         kuu_summa
                                                     from
                                                         libs.proj_laiendus          pl
                                                             inner join libs.library p on p.id = pl.proj_id
                                                     where
                                                           pl.leping_id = l.id
                                                       and (
                                                               p.properties::JSONB ->> 'proj_kuni')::DATE >=
                                                           current_date
                                                       and p.kood in (
                                                                         select
                                                                             l.properties::JSONB ->> 'proj'
                                                                         from
                                                                             palk.palk_kaart             pk
                                                                                 inner join libs.library l on l.id = pk.libid
                                                                         where
                                                                               pk.lepingid = l.id
                                                                           and l.properties::JSONB ->> 'proj' is not null
                                                                     )
                                                     order by
                                                         (
                                                             p.properties::jsonb ->> 'proj_alates')::date desc
                                                     limit 1
                                                 )    as proj_palk
                                             from
                                                 lepingud l,
                                                          params
                                         ),
                                 kuu as (
                                             select
                                                 coalesce(
                                                         t.result, 0)        as kuu_tunnid,
                                                 coalesce(
                                                         t.tahtpaeva_tunnid,
                                                         0)                  as tahtpaeva_tunnid,
                                                 8                           as baas_toopaev,
                                                 (
                                                     (
                                                         t.result::numeric + t.tahtpaeva_tunnid::numeric) /
                                                     8)                      as toopaevad,
                                                 l.toopaev,
                                                 (
                                                     (
                                                         t.result::numeric + t.tahtpaeva_tunnid::numeric) /
                                                     8)::numeric *
                                                 l.toopaev -
                                                 t.tahtpaeva_tunnid::numeric as lepingu_kuu_tunnid
                                             FROM
                                                 params,
                                                 lepingud l,
                                                 palk.sp_calc_taabel2(
                                                         jsonb_build_object(
                                                                 'kuu', month(
                                                                 params.puudumise_alg_kpv), 'aasta', year(
                                                                         params.puudumise_alg_kpv), 'lepingid', params.leping_id,'toograf',1)) t
                                         )

                             select
                                 palk.leping_id                                      as leping_id,
                                 p.period_start,
                                 p.period_finish,
                                 p.work_days_in_period,
                                 -- кол-во рабочих часов в периоде
                                 p.work_days_in_period * kuu.toopaev as periodi_puudu_tunnid,
                                 p.work_days_in_month,
                                 sum(
                                 p.work_days_in_period) over (
                                     partition by palk.leping_id)                    as arv_days,
                                 palk.puudumise_alg_kpv,
                                 palk.puudumise_lopp_kpv,
                                 coalesce(
                                         palk.proj_palk, palk.palk)                  as palk,
                                 'Period: ' || to_char(
                                         p.period_start, 'DD.MM.YYYY') || '-' ||
                                 to_char(
                                         p.period_finish, 'DD.MM.YYYY') || ' Kuu töötunnid:' ||
                                 kuu.kuu_tunnid::text ||
                                 ' periodi töötunnid:' || params.puudumise_tunnid_kokku::text ||
                                 'tunni hind: ' || coalesce(
                                                           palk.proj_palk, palk.palk) / kuu.kuu_tunnid
                                                                                     as selg,
                                 kuu.kuu_tunnid,
                                 kuu.baas_toopaev,
                                 kuu.tahtpaeva_tunnid,
                                 params.puudumise_tunnid_kokku                       as tootunnid_kokku,
                                 coalesce(
                                         palk.proj_palk, palk.palk) / kuu.kuu_tunnid as tunni_hind,
                                 (
                                     (
                                         coalesce(
                                                 palk.proj_palk, palk.palk) / kuu.kuu_tunnid) *
                                     params.puudumise_tunnid_kokku)                  as arv_palk -- новая сумма отпускных через часы
                             from
                                 palk,
                                 params,
                                 palk.fnc_get_periodis_from_date_range(
                                         params.jsonb_params) p,
                                 kuu
                             where
                                   coalesce(l_puudumine_id, 0) > 0
                                   -- только для заданных видов отсутствия
                               and l_palk_koodid @> l_vs_kooded
                               and p.work_days_in_month  > 0
                               and kuu.lepingu_kuu_tunnid > 0
                         )
                ,
            -- по договоренности
            kokkuleppe_summa as (
                             select
                                 l.id                                                 as leping_id,
                                 p.period_start,
                                 p.period_finish,
                                 p.work_days_in_period,
                                 p.work_days_in_month,
                                 sum(
                                 p.work_days_in_period) over (
                                     partition by l.id)                               as arv_days,
                                 params.puudumise_alg_kpv,
                                 params.puudumise_lopp_kpv,
                                 l_kokkulepe_summa,
                                 round(
                                         (
                                             l_kokkulepe_summa / p.work_days_in_month), 2) *
                                 p.work_days_in_period                                as arv_palk,
                                 'Period: ' || to_char(
                                         p.period_start, 'DD.MM.YYYY') || '-' ||
                                 to_char(
                                         p.period_finish, 'DD.MM.YYYY') || 'kuu tööpäevad:' ||
                                 p.work_days_in_month::text ||
                                 ' periodi tööpäevad:' || p.work_days_in_period::text as selg
                             from
                                 lepingud                     l,
                                                              params,
                                 palk.fnc_get_periodis_from_date_range(
                                         params.jsonb_params) p
                             where
                                   coalesce(
                                           l_puudumine_id
                                       , 0)
                                       > 0
                               and p.work_days_in_month
                                       > 0
                                   -- только для заданных видов отсутствия
                               and l_kokkulepe_koodid @> l_vs_kooded
                               and l_kokkulepe_summa is not null

                         )
                ,
            -- по договоренности
            miinimumpalk as (
                             select
                                 l.id                                                 as leping_id,
                                 p.period_start,
                                 p.period_finish,
                                 p.work_days_in_period,
                                 p.work_days_in_month,
                                 sum(
                                 p.work_days_in_period) over (
                                     partition by l.id)                               as arv_days,
                                 params.puudumise_alg_kpv,
                                 params.puudumise_lopp_kpv,
                                 l_min_palk                                           as summa,
                                 round(
                                         (
                                             l_min_palk / p.work_days_in_month), 2) *
                                 p.work_days_in_period                                as arv_palk,
                                 'Period: ' || to_char(
                                         p.period_start, 'DD.MM.YYYY') || '-' ||
                                 to_char(
                                         p.period_finish, 'DD.MM.YYYY') || 'kuu tööpäevad:' ||
                                 p.work_days_in_month::text ||
                                 ' periodi tööpäevad:' || p.work_days_in_period::text as selg
                             from
                                 lepingud                     l,
                                                              params,
                                 palk.fnc_get_periodis_from_date_range(
                                         params.jsonb_params) p
                             where
                                   coalesce(
                                           l_puudumine_id
                                       , 0)
                                       > 0
                               and p.work_days_in_month
                                       > 0
                                   -- только для заданных видов отсутствия
                               and l_minpalk_koodid @> l_vs_kooded
                                   -- только для учебных отпусков
                               and case
                                       when '{ÕP}' @> l_vs_kooded
                                           and l_puudumise_tyyp = 50
                                           then true
                                       when '{ÕP}' @> l_vs_kooded
                                           and l_puudumise_tyyp = 51
                                           then false
                                       when not '{ÕP}' @> l_vs_kooded
                                           then true
                                       else false
                                       end

                         )


        select
            qry.algoritm,
            qry.selg,
            qry.avg_paeva_summa,
            qry.puhkuse_summa,
            qry.arv_paevad_perioodis::NUMERIC,
            qry.leping_id,
            l_pohi_leping_id                          as pohi_leping_id,
            coalesce(
                    k.konto, '')::varchar(20)         as konto,
            coalesce(
                    qry.allikas, 'LE-P')::varchar(20) as allikas,
            qry.tegev,
            qry.artikkel,
            qry.tunnus,
            ''::varchar(20)                           as projekt,
            a.id                                      as isik_id,
            a.nimetus::varchar(254)                   as isik,
            amet.nimetus::varchar(254)                as amet,
            qry.eri_arvestus                          as eri_arvestus,
            0:: INTEGER                               as error_code,
            1:: INTEGER                               as result,
            null::text                                as error_message,
            qry.details::jsonb                        as data

        from
            (
                -- Tööandja 2-3 день, Tööandja 4-8 день  Sotsiaalkindlustusamet с 9 дня
                -- määr 70%
                select
                    'Arveldus (70%, teisel päeval)' ::varchar(100)                   as algoritm,
                    'Kalendripäevad ilma pühata periodis:' || p.kal_paevad_puhata::text ||
                    ' puudumised:' || p.puudumiste_periods ||
                    ', Arveldused kokku:' || round(
                            a.summa_kokku, 2)::text || ' kasutatud koodid: ' ||
                    array_to_string(
                            get_unique_value_from_array(
                                    a.used_palk_koodid), ',') ::text                 as selg,
                    round(
                            0.01 * l_puudumise_persent *
                            a.summa_kokku / p.kal_paevad_puhata, 2):: NUMERIC(12, 2) as avg_paeva_summa,
                    (
                        round(
                                0.01 * l_puudumise_persent * (
                                    a.summa_kokku / p.kal_paevad_puhata), 2) *
                        pd.arvestatud_paevad):: NUMERIC(12, 2)                       as puhkuse_summa,
                    p.kal_paevad_puhata::NUMERIC                                     as arv_paevad_perioodis,
                    a.lepingid:: INTEGER                                             as leping_id,
                    coalesce(
                            pd.allikas_e, a.allikas):: varchar(20)                   as allikas,
                    a.tegev:: varchar(20)                                            as tegev,
                    a.artikkel:: varchar(20)                                         as artikkel,
                    a.tunnus:: varchar(20)                                           as tunnus,
                    jsonb_build_object(
                            'details', a.details, 'lisa', a.lisa)::jsonb             as details,
                    false                                                            as eri_arvestus
                from
                    arveldus              a
                        inner join paevad p on p.lepingid = a.lepingid,
                                          params,
                    puudumine             pd
                where
                      p.kal_paevad_puhata > 0
                  and l_keskpalk_haiguse_koodid @> l_vs_kooded
                union all
                -- доп. источник, если задан
                select
                    'Arveldus (70%, teisel päeval)' ::varchar(100)                   as algoritm,
                    'Päevad ilma pühata periodis:' || p.kal_paevad_puhata::text ||
                    ' puudumised:' || p.puudumiste_periods ||
                    ', Arveldused kokku:' || round(
                            a.summa_kokku, 2)::text || ' kasutatud koodid: ' ||
                    array_to_string(
                            get_unique_value_from_array(
                                    a.used_palk_koodid), ',') ::text                 as selg,
                    0.7 * round(
                            a.summa_kokku / p.kal_paevad_puhata, 2):: NUMERIC(12, 2) as avg_paeva_summa,
                    (
                        0.7 * round(
                                (
                                    a.summa_kokku / p.kal_paevad_puhata), 2) *
                        pd.arvestatud_paevad_j):: NUMERIC(12, 2)                     as puhkuse_summa,
                    p.kal_paevad_puhata::NUMERIC                                     as arv_paevad_perioodis,
                    a.lepingid:: INTEGER                                             as leping_id,
                    coalesce(
                            pd.allikas_j, a.allikas):: varchar(20)                   as allikas,
                    a.tegev:: varchar(20)                                            as tegev,
                    a.artikkel:: varchar(20)                                         as artikkel,
                    a.tunnus:: varchar(20)                                           as tunnus,
                    jsonb_build_object(
                            'details', a.details, 'lisa', a.lisa)::jsonb             as details,
                    true                                                             as eri_arvestus
                from
                    arveldus              a
                        inner join paevad p on p.lepingid = a.lepingid,
                                          params,
                    puudumine             pd
                where
                      p.kal_paevad_puhata > 0
                  and l_keskpalk_haiguse_koodid @> l_vs_kooded
                  and coalesce(
                              pd.arvestatud_paevad_j, 0) > 0
                union all
                -- ручной расчет
                select
                    'Arveldus (käsitsi)' ::varchar(100)                              as algoritm,
                    '' ::text                                                        as selg,
                    round(
                            0.01 * l_puudumise_persent *
                            a.summa_kokku / p.kal_paevad_puhata, 2):: NUMERIC(12, 2) as avg_paeva_summa,
                    (
                        round(
                                0.01 * l_puudumise_persent * (
                                    a.summa_kokku / p.kal_paevad_puhata), 2) *
                        pd.arvestatud_paevad):: NUMERIC(12, 2)                       as puhkuse_summa,
                    pd.arvestatud_paevad::NUMERIC                          as arv_paevad_perioodis,
                    a.lepingid:: INTEGER                                             as leping_id,
                    '':: varchar(20)                                                 as allikas,
                    '':: varchar(20)                                                 as tegev,
                    '':: varchar(20)                                                 as artikkel,
                    '':: varchar(20)                                                 as tunnus,
                    jsonb_build_object(
                            'details', a.details, 'lisa', a.lisa)::jsonb             as details,
                    false                                                            as eri_arvestus
                from
                    arveldus              a
                        inner join paevad p on p.lepingid = a.lepingid,
                                          params,
                    puudumine             pd
                where
                      l_keskpalk_haiguse_koodid @> l_vs_kooded
                  and p.kal_paevad_puhata > 0
                  and not kas_virtual
                union all
                -- средний за календарный дни без праздников
                select
                    'Arveldus (v.a. pühad)' ::varchar(100)                    as algoritm,
                    'Kalendripäevad ilma pühata periodis:' || p.kal_paevad_puhata::text ||
                    ' puudumised:' || p.puudumiste_periods ||
                    ', Arveldused kokku:' || round(
                            a.summa_kokku, 2)::text || ' kasutatud koodid: ' ||
                    array_to_string(
                            get_unique_value_from_array(
                                    a.used_palk_koodid), ',') ::text          as selg,
                    round(
                            a.summa_kokku / p.kal_paevad_puhata, 2):: NUMERIC as avg_paeva_summa,
                    (
                        round(
                                (
                                    a.summa_kokku / p.kal_paevad_puhata), 2) *
                        params.puudumise_paevad)::numeric(12, 2)              as puhkuse_summa,
                    p.kal_paevad_puhata::NUMERIC                              as arv_paevad_perioodis,
                    a.lepingid:: INTEGER                                      as leping_id,
                    a.allikas:: varchar(20)                                   as allikas,
                    a.tegev:: varchar(20)                                     as tegev,
                    a.artikkel:: varchar(20)                                  as artikkel,
                    a.tunnus:: varchar(20)                                    as tunnus,
                    jsonb_build_object(
                            'details', a.details, 'lisa', a.lisa)::jsonb      as details,
                    false                                                     as eri_arvestus
                from
                    arveldus              a
                        inner join paevad p on p.lepingid = a.lepingid,
                                          params
                where
                      p.kal_paevad_puhata > 0
                  and l_keskpalk_puhata_koodid @> l_vs_kooded
                      -- только для учебных отпусков
                  and case
                          when '{ÕP}' @> l_vs_kooded and l_puudumise_tyyp = 5
                              then true
                          when not '{ÕP}' @> l_vs_kooded
                              then true
                          else false
                          end
                union all
                -- средний за календарный дни без праздников (ручной расчет)
                select
                    'Arveldus (käsitsi)' ::varchar(100)                       as algoritm,
                    '' ::text                                                 as selg,
                    round(
                            a.summa_kokku / p.kal_paevad_puhata, 2):: NUMERIC as avg_paeva_summa,
                    (
                        round(
                                (
                                    a.summa_kokku / p.kal_paevad_puhata), 2) *
                        params.puudumise_paevad)::numeric(12, 2)              as puhkuse_summa,
                    params.puudumise_paevad::NUMERIC                          as arv_paevad_perioodis,
                    a.lepingid:: INTEGER                                      as leping_id,
                    '':: varchar(20)                                          as allikas,
                    '':: varchar(20)                                          as tegev,
                    '':: varchar(20)                                          as artikkel,
                    '':: varchar(20)                                          as tunnus,
                    jsonb_build_object(
                            'details', a.details, 'lisa', a.lisa)::jsonb      as details,
                    false                                                     as eri_arvestus
                from
                    arveldus              a
                        inner join paevad p on p.lepingid = a.lepingid,
                                          params
                where
                      p.kal_paevad_puhata > 0
                  and l_keskpalk_puhata_koodid @> l_vs_kooded
                  and not kas_virtual

                      -- только для учебных отпусков
                  and case
                          when '{ÕP}' @> l_vs_kooded and l_puudumise_tyyp = 5
                              then true
                          when not '{ÕP}' @> l_vs_kooded
                              then true
                          else false
                          end
                union all
                select
                    'Arveldus (tööpäev)' ::varchar(100)              as algoritm,
                    'Tööpäevad periodis:' || p.toopaevad::text ||
                    ' puudumised:' || p.puudumiste_periods ||
                    ', Arveldused kokku:' || round(
                            a.summa_kokku, 2)::text || ' kasutatud koodid: ' ||
                    array_to_string(
                            get_unique_value_from_array(
                                    a.used_palk_koodid), ',') ::text as selg,
                    round(
                            a.summa_kokku / p.toopaevad,
                            2):: NUMERIC                             as avg_paeva_summa,
                    (
                        round(
                                (
                                    a.summa_kokku / p.toopaevad), 2) *
                        params.puudumise_paevad)::numeric(12, 2)     as puhkuse_summa,
                    p.toopaevad::NUMERIC                             as arv_paevad_perioodis,
                    a.lepingid:: INTEGER                             as leping_id,
                    a.allikas:: varchar(20)                          as allikas,
                    a.tegev:: varchar(20)                            as tegev,
                    a.artikkel:: varchar(20)                         as artikkel,
                    a.tunnus:: varchar(20)                           as tunnus,
                    jsonb_build_object(
                            'details', a.details, 'lisa',
                            a.lisa)::jsonb                           as details,
                    false                                            as eri_arvestus
                from
                    arveldus              a
                        inner join paevad p on p.lepingid = a.lepingid,
                                          params
                where
                      p.arvestatud_paevad > 0
                  and p.toopaevad > 0
                  and l_keskpalk_toopaev_koodid @> l_vs_kooded
/*                union all
                select
                    'Arveldus (Tunnid)' ::varchar(100)                                           as algoritm,
                    'Töötunnid periodis:' || tk.tunnid_kokku::text ||
                    ' puudumised:' || p.puudumiste_periods ||
                    ', Arveldused kokku:' || round(a.summa_kokku, 2)::text || ' kasutatud koodid: ' ||
                    array_to_string(get_unique_value_from_array(a.used_palk_koodid), ',') ::text as selg,
                    round(a.summa_kokku / tk.tunnid_kokku, 4):: NUMERIC                          as avg_paeva_summa,
                    (round((a.summa_kokku / tk.tunnid_kokku), 2) *
                     params.puudumise_too_aja_tunnid +
                        -- добавим переработку
                     round((a.summa_kokku / tk.tunnid_kokku), 2) *
                     ULEAJA_KOEF *
                     params.puudumise_uleaja_tunnid)::numeric(12, 2)                             as puhkuse_summa,
                    params.puudumise_tunnid_kokku::integer                                       as arv_paevad_perioodis,
                    a.lepingid:: INTEGER                                                         as leping_id,
                    a.allikas:: varchar(20)                                                      as allikas,
                    a.tegev:: varchar(20)                                                        as tegev,
                    a.artikkel:: varchar(20)                                                     as artikkel,
                    a.tunnus:: varchar(20)                                                       as tunnus,
                    jsonb_build_object('details', a.details, 'lisa', a.lisa)::jsonb              as details,
                    false                                                                        as eri_arvestus
                from
                    params,
                    arveldus a
                        inner join paevad p on p.lepingid = a.lepingid,
                    (
                        select
                            sum(kokku) as tunnid_kokku,
                            sum(too)   as tunnid_too
                        from
                            params,
                            palk.palk_taabel1 pt
                        where
                              pt.lepingid = params.leping_id
                          and make_date(pt.aasta, pt.kuu, 1) >= params.kpv1
                          and get_last_day(make_date(pt.aasta, pt.kuu, 1)) <= params.kpv2
                          and pt.status::text <> 'deleted'
                    ) as tk
                where
                      tk.tunnid_kokku > 0
                  and l_keskpalk_toopaev_tund_koodid @> l_vs_kooded
*/
                union all
-- Ручное корректирование
                select
                    'Arveldus (käsitsi)' ::varchar(100)          as algoritm,
                    '' ::text                                    as selg,
                    round(
                            a.summa_kokku / p.toopaevad,
                            2):: NUMERIC                         as avg_paeva_summa,
                    (
                        round(
                                (
                                    a.summa_kokku / p.toopaevad), 2) *
                        params.puudumise_paevad)::numeric(12, 2) as puhkuse_summa,
                    params.puudumise_paevad::integer             as arv_paevad_perioodis,
                    a.lepingid:: INTEGER                         as leping_id,
                    '':: varchar(20)                             as allikas,
                    '':: varchar(20)                             as tegev,
                    '':: varchar(20)                             as artikkel,
                    '':: varchar(20)                             as tunnus,
                    jsonb_build_object(
                            'details', a.details, 'lisa',
                            a.lisa)::jsonb                       as details,
                    false                                        as eri_arvestus
                from
                    arveldus              a
                        inner join paevad p on p.lepingid = a.lepingid,
                                          params
                where
                      l_keskpalk_toopaev_koodid @> l_vs_kooded
                  and not kas_virtual
                union all
                select
                    'Arveldus'::varchar(100)                                  as algoritm,
                    'Kalendri päevad periodis:' || p.kalendri_paevad::text || ' pidupäavad:' || p.pidu_paevad::text ||
                    ' puudumised:' || p.puudumiste_periods ||
                    ', Arveldused kokku:' || round(
                            a.summa_kokku, 2)::text || ' kasutatud koodid: ' ||
                    array_to_string(
                            get_unique_value_from_array(
                                    a.used_palk_koodid), ',') ::text          as selg,
                    round(
                            a.summa_kokku / p.arvestatud_paevad, 2):: NUMERIC as avg_paeva_summa,
                    (
                        round(
                                (
                                    a.summa_kokku / p.arvestatud_paevad), 2) *
                        params.puudumise_paevad)::numeric(12, 2)              as puhkuse_summa,
                    p.arvestatud_paevad::integer                              as arv_paevad_perioodis,
                    a.lepingid:: INTEGER                                      as leping_id,
                    a.allikas:: varchar(20)                                   as allikas,
                    a.tegev:: varchar(20)                                     as tegev,
                    a.artikkel:: varchar(20)                                  as artikkel,
                    a.tunnus:: varchar(20)                                    as tunnus,
                    jsonb_build_object(
                            'details', a.details, 'lisa', a.lisa)::jsonb      as details,
                    false                                                     as eri_arvestus
                from
                    arveldus              a
                        inner join paevad p
                                   on p.lepingid = a.lepingid,
                                          params
                where
                      1 = 1
                  and p.arvestatud_paevad > 0
                  and l_keskpalk_koodid @> l_vs_kooded
                union all
                select
                    'Arveldus (käsitsi)'::varchar(100)                                 as algoritm,
                    '' ::text                                                          as selg,
                    sum(
                            round(
                                    a.summa_kokku / p.arvestatud_paevad, 2)):: NUMERIC as avg_paeva_summa,
                    sum(
                            (
                                round(
                                        (
                                            a.summa_kokku / p.arvestatud_paevad), 2) *
                                params.puudumise_paevad))::numeric(12, 2)              as puhkuse_summa,
                    params.puudumise_paevad::integer                                   as arv_paevad_perioodis,
                    a.lepingid:: INTEGER                                               as leping_id,
                    '':: varchar(20)                                                   as allikas,
                    '':: varchar(20)                                                   as tegev,
                    '':: varchar(20)                                                   as artikkel,
                    '':: varchar(20)                                                   as tunnus,
                    jsonb_agg(
                            jsonb_build_object(
                                    'details', a.details, 'lisa', a.lisa))::jsonb      as details,
                    false                                                              as eri_arvestus
                from
                    arveldus              a
                        inner join paevad p
                                   on p.lepingid = a.lepingid,
                                          params
                where
                      p.arvestatud_paevad > 0
                  and l_keskpalk_koodid @> l_vs_kooded
                  and not kas_virtual
                group by a.lepingid, params.puudumise_paevad
                union
                --продолжение ЗП
                select *
                from
                    (
                        with
                            libs as (
                                        select
                                            max(
                                                    l.properties::jsonb ->> 'allikas')                    as allikas,
                                            max(
                                                    l.properties::jsonb ->> 'tegev')                      as tegev,
                                            max(
                                                    l.properties::jsonb ->> 'artikkel')                   as artikkel,
                                            max(
                                                    coalesce(
                                                            l.properties::jsonb ->> 'tunnus', pk.tunnus)) as tunnus,
                                            pk.lepingid,
                                            max(
                                                    pk.summa)                                             as summa,
                                            max(
                                                    pk.percent_)
                                        from
                                            palk.palk_kaart             pk
                                                inner join libs.library l on pk.libid = l.id
                                        where
                                              lepingid in (
                                                              select
                                                                  l.id
                                                              from
                                                                  lepingud l
                                                          )
                                          and (
                                                  l.properties::jsonb ->> 'liik')::integer = 1
                                          and l.properties::jsonb ->> 'konto' in (
                                                                                     select
                                                                                         unnest(
                                                                                                 pohi_palk_kontod)
                                                                                     from
                                                                                         palk.palk_kulu_kontod
                                                                                 )
                                          and pk.status = 1
                                        group by pk.lepingid
                            )
                        select
                            'Palk'::varchar(100)                     as algoritm,
                            array_to_string(
                                    a.selg, ',')                     as selg,
--                            round(a.arv_palk / a.arv_days, 2):: NUMERIC as avg_paeva_summa,
                            round(
                                    a.tunni_hind, 2):: NUMERIC       as avg_paeva_summa,
                            round(
                                    a.arv_palk, 2)                   as puhkuse_summa,
                            a.tootunnid_kokku::integer               as arv_paevad_perioodis,
                            a.leping_id:: INTEGER                    as leping_id,
                            coalesce(
                                    libs.allikas, ''):: varchar(20)  as allikas,
                            coalesce(
                                    libs.tegev, ''):: varchar(20)    as tegev,
                            coalesce(
                                    libs.artikkel, ''):: varchar(20) as artikkel,
                            coalesce(
                                    libs.tunnus, ''):: varchar(20)   as tunnus,
                            a.details,
                            false                                    as eri_arvestus
                        from
                            (
                                select
                                    p.leping_id,
                                    array_agg(
                                            p.selg)                as selg,
                                    max(
                                            p.arv_palk)            as arv_palk,
                                    max(
                                            p.arv_days)            as arv_days,
                                    max(
                                            p.tunni_hind)          as tunni_hind,
                                    max(
                                            p.tootunnid_kokku)     as tootunnid_kokku,
                                    jsonb_agg(
                                            jsonb_build_object(
                                                    'summa', round(
                                                    p.arv_palk, 2),
                                                    'paevad', p.work_days_in_period,
                                                    'period_start',p.period_start,
                                                    'tunnid', p.tootunnid_kokku,
                                                    'tunni_hind',p.tunni_hind,
                                                    'perioodi_puudu_tunnid',p.periodi_puudu_tunnid,
                                                    'perioodi_summa',round((p.tunni_hind * p.periodi_puudu_tunnid),2)

                                            )
                                    ) as details
                                from
                                    palk_leping p
                                group by p.leping_id
                            )           a
                                left outer join libs on libs.lepingid = a.leping_id,
                            pohi_leping pl
                        where
                              a.arv_days > 0
                          and case
                                  when l_vs_kooded <@ '{V}' and coalesce(
                                                                        pl.kas_ametnik, 0) = 1 then true
                                  when l_vs_kooded <@ '{V}' and coalesce(
                                                                        pl.kas_ametnik, 0) = 0 then false
                                  else true end
                    ) qry
                union
                -- kokkuleppe summa
                select *
                from
                    (
                        with
                            libs as (
                                        select
                                            max(
                                                    l.properties::jsonb ->> 'allikas')                    as allikas,
                                            max(
                                                    l.properties::jsonb ->> 'tegev')                      as tegev,
                                            max(
                                                    l.properties::jsonb ->> 'artikkel')                   as artikkel,
                                            max(
                                                    coalesce(
                                                            l.properties::jsonb ->> 'tunnus', pk.tunnus)) as tunnus,
                                            pk.lepingid,
                                            max(
                                                    pk.summa)                                             as summa,
                                            max(
                                                    pk.percent_)
                                        from
                                            palk.palk_kaart             pk
                                                inner join libs.library l on pk.libid = l.id
                                        where
                                              lepingid in (
                                                              select
                                                                  l.id
                                                              from
                                                                  lepingud l
                                                          )
                                          and (
                                                  l.properties::jsonb ->> 'liik')::integer = 1
                                          and l.properties::jsonb ->> 'konto' in (
                                                                                     select
                                                                                         unnest(
                                                                                                 pohi_palk_kontod)
                                                                                     from
                                                                                         palk.palk_kulu_kontod
                                                                                 )
                                          and pk.status = 1
                                        group by pk.lepingid
                            )
                        select
                            'Kokkuleppe summa'::varchar(100)              as algoritm,
                            array_to_string(
                                    a.selg, ',')                          as selg,
                            round(
                                    a.arv_palk / a.arv_days, 2):: NUMERIC as avg_paeva_summa,
                            round(
                                    a.arv_palk, 2)                        as puhkuse_summa,
                            a.arv_days::integer                           as arv_paevad_perioodis,
                            a.leping_id:: INTEGER                         as leping_id,
                            coalesce(
                                    libs.allikas, ''):: varchar(20)       as allikas,
                            coalesce(
                                    libs.tegev, ''):: varchar(20)         as tegev,
                            coalesce(
                                    libs.artikkel, ''):: varchar(20)      as artikkel,
                            coalesce(
                                    libs.tunnus, ''):: varchar(20)        as tunnus,
                            a.details,
                            false                                         as eri_arvestus
                        from
                            (
                                select
                                    p.leping_id,
                                    array_agg(
                                            p.selg)                  as selg,
                                    sum(
                                            p.arv_palk)              as arv_palk,
                                    max(
                                            p.arv_days)              as arv_days,
                                    jsonb_agg(
                                            jsonb_build_object(
                                                    'summa', round(
                                                    p.arv_palk, 2), 'paevad', p.work_days_in_period, 'period_start',
                                                    p.period_start)) as details
                                from
                                    kokkuleppe_summa p
                                group by p.leping_id
                            ) a
                                left outer join libs on libs.lepingid = a.leping_id
                        where
                            a.arv_days > 0
                    ) qry
                union all
                --минимальная ЗП

                select *
                from
                    (
                        with
                            libs as (
                                        select
                                            max(
                                                    l.properties::jsonb ->> 'allikas')                    as allikas,
                                            max(
                                                    l.properties::jsonb ->> 'tegev')                      as tegev,
                                            max(
                                                    l.properties::jsonb ->> 'artikkel')                   as artikkel,
                                            max(
                                                    coalesce(
                                                            l.properties::jsonb ->> 'tunnus', pk.tunnus)) as tunnus,
                                            pk.lepingid,
                                            max(
                                                    pk.summa)                                             as summa,
                                            max(
                                                    pk.percent_)
                                        from
                                            palk.palk_kaart             pk
                                                inner join libs.library l on pk.libid = l.id
                                        where
                                              lepingid in (
                                                              select
                                                                  l.id
                                                              from
                                                                  lepingud l
                                                          )
                                          and (
                                                  l.properties::jsonb ->> 'liik')::integer = 1
                                          and l.properties::jsonb ->> 'konto' in (
                                                                                     select
                                                                                         unnest(
                                                                                                 pohi_palk_kontod)
                                                                                     from
                                                                                         palk.palk_kulu_kontod
                                                                                 )
                                          and pk.status = 1
                                        group by pk.lepingid
                            )
                        select
                            'miinimunpalk'::varchar(100)                  as algoritm,
                            array_to_string(
                                    a.selg, ',')                          as selg,
                            round(
                                    a.arv_palk / a.arv_days, 2):: NUMERIC as avg_paeva_summa,
                            round(
                                    a.arv_palk, 2)                        as puhkuse_summa,
                            a.arv_days::integer                           as arv_paevad_perioodis,
                            a.leping_id:: INTEGER                         as leping_id,
                            coalesce(
                                    libs.allikas, ''):: varchar(20)       as allikas,
                            coalesce(
                                    libs.tegev, ''):: varchar(20)         as tegev,
                            coalesce(
                                    libs.artikkel, ''):: varchar(20)      as artikkel,
                            coalesce(
                                    libs.tunnus, ''):: varchar(20)        as tunnus,
                            a.details,
                            false                                         as eri_arvestus
                        from
                            (
                                select
                                    p.leping_id,
                                    array_agg(
                                            p.selg)                  as selg,
                                    sum(
                                            p.arv_palk)              as arv_palk,
                                    max(
                                            p.arv_days)              as arv_days,
                                    jsonb_agg(
                                            jsonb_build_object(
                                                    'summa', round(
                                                    p.arv_palk, 2), 'paevad', p.work_days_in_period, 'period_start',
                                                    p.period_start)) as details
                                from
                                    miinimumpalk p
                                group by p.leping_id
                            ) a
                                left outer join libs on libs.lepingid = a.leping_id
                        where
                            a.arv_days > 0
                    ) qry


            )                                  qry
                inner join      palk.tooleping t
                                on t.id = qry.leping_id
                inner join      libs.asutus    a on a.id = t.parentid
                inner join      libs.library   amet on amet.id = t.ametid
                left outer join kontod         k on k.lepingid = qry.leping_id;


END ;
$BODY$
    LANGUAGE 'plpgsql'
    VOLATILE
    COST 100;

GRANT EXECUTE ON FUNCTION palk.calc_avg_income_vacation(INTEGER, params JSON) TO dbkasutaja;
GRANT EXECUTE ON FUNCTION palk.calc_avg_income_vacation(INTEGER, params JSON) TO dbpeakasutaja;
GRANT EXECUTE ON FUNCTION palk.calc_avg_income_vacation(INTEGER, params JSON) TO dbvaatleja;


/*
select
    data -> 'details' as details,
    *
from
    palk.calc_avg_income_vacation(2477::INTEGER, '{
   "alg_kpv": "20250501",
      "lopp_kpv": "20251031",
      "puudumine_id": 161864,
      "isik_id": 28624,
      "kokkulepe_summa":2802.00
    }')
*/

/*
++ 156785

select * from ou.rekv where nimetus ilike '%sademe%'

select * from palk.puudumine order by id desc limit 10

select * from ou.userid where kasutaja = 'vlad' and rekvid = 113

select * from libs.asutus where regkood = '37201309511 '

select * from palk.palk_kaart where lepingid = 41217

select * from palk.puudumine where lepingid = 32747 order by id desc limit 10

select * from palk.tooleping where id = 28310

select * from palk.puudumine where lepingid = 28310 and kpv1 > '2025-01-01'
select *
from
    palk.calc_avg_income_vacation_(4824::INTEGER, '{
      "alg_kpv": "2025-01-01",
      "lopp_kpv": "2025-06-30",
      "isik_id": 30885,
      "puudumine_id": 153181

    }':: JSON)
order by avg_paeva_summa desc

*/
