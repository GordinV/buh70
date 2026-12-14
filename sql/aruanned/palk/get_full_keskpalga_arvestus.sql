DROP FUNCTION IF EXISTS palk.get_full_keskpalga_arvestus(INTEGER, text, text);
DROP FUNCTION IF EXISTS palk.get_full_keskpalga_arvestus(INTEGER, text, text, jsonb);

CREATE OR
    REPLACE FUNCTION palk.get_full_keskpalga_arvestus(IN puudumise_id integer, kpv_1 text default null,
                                                      kpv_2 text default null, l_params jsonb default null)
    RETURNS TABLE
            (
                period_01_isku_summa numeric,
                period_02_isku_summa numeric,
                period_03_isku_summa numeric,
                period_04_isku_summa numeric,
                period_05_isku_summa numeric,
                period_06_isku_summa numeric,
                isik                 varchar(254),
                amet                 varchar(254),
                nimetus              varchar(254),
                period_01            varchar(20),
                period_02            varchar(20),
                period_03            varchar(20),
                period_04            varchar(20),
                period_05            varchar(20),
                period_06            varchar(20),
                kokku                varchar(20),
                allikas              varchar(20),
                artikkel             varchar(20),
                tegev                varchar(20),
                tunnus               varchar(20)
            )
AS
$BODY$
DECLARE
--    l_kpv_2       date  = case when coalesce(kpv_2, 'null') = 'null' then null else kpv_2 end::date;
    kas_virtual boolean = coalesce((l_params ->> 'kas_virtual')::boolean, false);
    l_isik_id   integer = l_params ->> 'isik_id';
    l_leping_id integer = l_params ->> 'pohi_leping_id';
BEGIN
    return query
        with
            puudumine as (
                             select
                                 p.id,
                                 p.kpv1,
                                 p.kpv2,
                                 tl.parentid as isik_id,
                                 tl.rekvid
                             from
                                 palk.puudumine                p
                                     inner join palk.tooleping tl on tl.id = p.lepingid
                             where
                                   p.id = puudumise_id
                               and not kas_virtual
                             union all
                             select
                                 0,
                                 current_date     as kpv1,
                                 current_date + 1 as kpv2,
                                 l_isik_id        as isik_id,
                                 t.rekvid
                             from
                                 palk.tooleping t
                             where
                                   kas_virtual
                               and t.id = l_leping_id

                         ),
            result as (
                             select --pp.*
                                    tl.id                                                                as leping_id,
                                    tl.ametid                                                            as amet_id,
                                    tl.parentid                                                          as isik_id,
                                    (to_jsonb(palk.get_keskpalga_details(coalesce(pp.id::integer, p.id), kpv_1::text,
                                                                         kpv_2::text, l_params::JSONB))) as arv,
                                    coalesce(pp.id, p.id)                                                as puudumine_id

                             from
                                 puudumine                     p,
                                 palk.tooleping                tl
                                     inner join palk.puudumine pp
                                                on tl.id = pp.lepingid
                             where
                                   tl.parentid = p.isik_id
                               and tl.rekvid = p.rekvid
                               and pp.kpv1 = p.kpv1
                               and pp.kpv2 = p.kpv2
                               and pp.status <> 'deleted'
                               and not kas_virtual
                             union all
                             select --pp.*
                                    tl.id                                                                as leping_id,
                                    tl.ametid                                                            as amet_id,
                                    tl.parentid                                                          as isik_id,
                                    (to_jsonb(palk.get_keskpalga_details(p.id, kpv_1::text,
                                                                         kpv_2::text, l_params::JSONB))) as arv,
                                    p.id                                                                 as puudumine_id

                             from
                                 puudumine      p,
                                 palk.tooleping tl
                             where
                                   tl.parentid = p.isik_id
                               and tl.rekvid = p.rekvid
                               and kas_virtual

                         ),
            agg as (
                             select
                                 jsonb_agg(r.arv) as arv,
                                 r.amet_id,
                                 r.isik_id,
                                 r.puudumine_id
                             from
                                 result r
                             group by
                                 r.amet_id, r.puudumine_id, r.isik_id
                         )
        select
                    sum((case
                             when elem ->> 'nimetus' ilike 'summa%' and coalesce(elem ->> 'period_01', '') <> ''
                                 then elem ->> 'period_01'
                             else '00000.00' end)::numeric)
                    over (partition by isik_id)::numeric                         as period_01_isku_summa,
                    sum((case
                             when elem ->> 'nimetus' ilike 'summa%' and coalesce(elem ->> 'period_02', '') <> ''
                                 then elem ->> 'period_02'
                             else '00000.00' end)::numeric)
                    over (partition by isik_id)::numeric                         as period_02_isku_summa,
                    sum((case
                             when elem ->> 'nimetus' ilike 'summa%' and coalesce(elem ->> 'period_03', '') <> ''
                                 then elem ->> 'period_03'
                             else '00000.00' end)::numeric)
                    over (partition by isik_id)::numeric                         as period_03_isku_summa,
                    sum((case
                             when elem ->> 'nimetus' ilike 'summa%' and coalesce(elem ->> 'period_04', '') <> ''
                                 then elem ->> 'period_04'
                             else '00000.00' end)::numeric)
                    over (partition by isik_id)::numeric                         as period_04_isku_summa,
                    sum((case
                             when elem ->> 'nimetus' ilike 'summa%' and coalesce(elem ->> 'period_05', '') <> ''
                                 then elem ->> 'period_05'
                             else '00000.00' end)::numeric)
                    over (partition by isik_id)::numeric                         as period_05_isku_summa,
                    sum((case
                             when elem ->> 'nimetus' ilike 'summa%' and coalesce(elem ->> 'period_06', '') <> ''
                                 then elem ->> 'period_06'
                             else '00000.00' end)::numeric)
                    over (partition by isik_id)::numeric                         as period_06_isku_summa,

                    isik.nimetus::varchar(254)                                   as isik,
                    (trim(amet.kood) || ' ' || trim(amet.nimetus))::varchar(254) as amet,
                    (elem ->> 'nimetus')::varchar(254)                           as nimetus,
                    (elem ->> 'period_01')::varchar(20)                          as period_01,
                    (elem ->> 'period_02')::varchar(20)                          as period_02,
                    (elem ->> 'period_03')::varchar(20)                          as period_03,
                    (elem ->> 'period_04')::varchar(20)                          as period_04,
                    (elem ->> 'period_05')::varchar(20)                          as period_05,
                    (elem ->> 'period_06')::varchar(20)                          as period_06,
                    coalesce((elem ->> 'kokku'), '')::varchar(20)                as kokku,
                    coalesce((elem ->> 'allikas'), '')::varchar(20)              as allikas,
                    coalesce((elem ->> 'artikkel'), '')::varchar(20)             as artikkel,
                    coalesce((elem ->> 'tegev'), '')::varchar(20)                as tegev,
                    coalesce((elem ->> 'tunnus'), '')::varchar(20)               as tunnus

        from
            libs.library                  as amet,
            libs.asutus                   as isik,
                                             agg,
            jsonb_array_elements(agg.arv) as elem
        where
              amet.id = agg.amet_id
          and isik.id = agg.isik_id;
END ;
$BODY$ LANGUAGE 'plpgsql'
    VOLATILE
    COST 100;

GRANT EXECUTE ON FUNCTION palk.get_full_keskpalga_arvestus(integer, TEXT, TEXT, JSONB) TO dbkasutaja;
GRANT EXECUTE ON FUNCTION palk.get_full_keskpalga_arvestus(integer, TEXT, TEXT, JSONB) TO dbpeakasutaja;

/*
select
len(amet),
*
from
    palk.get_full_keskpalga_arvestus(166505, '20250901', '20260228');
*/

-- 152069
/*
select *
from
    palk.get_full_keskpalga_arvestus(152069, '20250101','20250630');
*/
/*

select * from palk.tooleping where id = 27377
select * from palk.puudumine
where id = 156315
order by id desc limit 10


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
