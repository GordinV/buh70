DROP FUNCTION IF EXISTS eelarve.saldoandmik_aruanne(DATE, INTEGER, INTEGER, JSONB);


CREATE OR REPLACE FUNCTION eelarve.saldoandmik_aruanne(l_kpv DATE, l_rekvid INTEGER, l_kond INTEGER,
                                                        l_params JSONB DEFAULT NULL)
    RETURNS TABLE
            (
                rekv_id  INTEGER,
                konto    VARCHAR(20),
                tp       VARCHAR(20),
                tegev    VARCHAR(20),
                allikas  VARCHAR(20),
                rahavoog VARCHAR(20),
                deebet   NUMERIC(14, 2),
                kreedit  NUMERIC(14, 2),
                tyyp     INTEGER,
                docs_ids INTEGER[]
            )
AS
$BODY$
BEGIN
    -- Если запрос начинается с 2026 года, используем оптимизацию через MATERIALIZED VIEW
    IF l_kpv >= '2026-01-01'::DATE THEN
        raise notice 'Uus ';
        RETURN QUERY
            WITH
                qryParams AS (
                                 SELECT
                                     l_kpv::DATE                                              AS kpv,
                                     l_rekvid::INTEGER                                        AS rekvid,
                                     l_kond::INTEGER                                          AS kond,
                                     l_params::JSONB                                          AS jsonb_params,
                                     make_date(date_part('year', l_kpv::DATE)::INTEGER, 1, 1) AS alg_kpv,
                                     (
                                         select
                                             max(k.kpv) + 1
                                         from
                                             docs.asutus_kaibed k where k.kpv < l_kpv::DATE
                                     )                                                        as arh_kpv, -- дата архивных (замороженных) данных,
                                     case
                                         when make_date(date_part('year', l_kpv::DATE)::INTEGER, 1, 1) < '2026-01-01'::date
                                             then true
                                         else false end::boolean                              as kas_vana_version,
                                     (
                                         SELECT
                                             id
                                         FROM
                                             libs.library
                                         WHERE
                                               library.library = 'DOK'
                                           AND kood = 'JOURNAL'
                                         limit 1
                                     )                                                        as doc_type_id

                             ),

                rekv_ids AS (
                                 SELECT
                                     r.rekv_id
                                 FROM
                                     qryParams, public.get_asutuse_struktuur(qryParams.rekvid) r

                                 WHERE
                                     r.rekv_id = CASE
                                                   WHEN qryParams.kond = 1
                                                       THEN r.rekv_id
                                                   ELSE qryParams.rekvid END
                             )
            SELECT
                tmp.rekv_id,
                tmp.konto::VARCHAR(20),
                tmp.tp::VARCHAR(20),
                tmp.tegev::VARCHAR(20),
                tmp.allikas::VARCHAR(20),
                tmp.rahavoog::VARCHAR(20),
                sum(tmp.deebet)     AS deebet,
                sum(tmp.kreedit)    AS kreedit,
                tmp.tyyp::INTEGER   AS tyyp,
                null::INTEGER[] as docs_ids
            FROM
                (
                    WITH
                        qryKontod AS (
                                         (
                                             SELECT
                                                 l.kood,
                                                 NOT empty(l.tun1)                                                  AS is_tp,
                                                 NOT empty(l.tun2)                                                  AS is_tegev,
                                                 NOT empty(l.tun3)                                                  AS is_allikas,
                                                 NOT empty(l.tun4)                                                  AS is_rahavoog,
                                                 coalesce(l.tun5, 1)                                                AS tyyp,
                                                 --                     l.muud,
                                                 coalesce((l.properties::JSONB ->> 'tp_req')::CHAR(1), '')::CHAR(1) AS tp_req,
                                                 coalesce((l.properties::JSONB ->> 'tt_req')::CHAR(1), '')::CHAR(1) AS tt_req,
                                                 coalesce((l.properties::JSONB ->> 'a_req')::CHAR(1), '')::CHAR(1)  AS a_req,
                                                 coalesce((l.properties::JSONB ->> 'rv_req')::CHAR(1), '')::CHAR(1) AS rv_req

                                             FROM
                                                 libs.library l
                                             WHERE
                                                   l.library = 'KONTOD'
                                               AND l.status <> 3
                                         )
                                     ),
                        -- 1. Данные из архива (до 31.12.2025 включительно) через VIEW
                        archive_data AS (
                                         SELECT
                                             k.kpv                AS kpv,
                                             k.rekvid,
                                             k.deebet             AS deebet,
                                             k.kreedit,
                                             k.lisa_d             AS lisa_d,
                                             k.lisa_k             AS lisa_k,
                                             k.kood1              AS kood1,
                                             k.kood2              AS kood2,
                                             '00'::VARCHAR(20)    AS kood3,
                                             k.summa              AS summa,
                                             k.tunnus,
                                             k.proj,
                                             k.docs_id::integer[] as docs_ids
                                         FROM
                                             docs.asutus_kaibed       k
                                                 INNER JOIN rekv_ids  r ON k.rekvid = r.rekv_id
                                                 INNER JOIN qryParams p ON TRUE
                                         where
                                               not p.kas_vana_version -- для запросов c 2026 года
                                            and k.kpv = p.arh_kpv - 1 -- только последний архивный снимок
                                           and k.rekvid IN (
                                                               SELECT
                                                                   rekv_ids.rekv_id
                                                               FROM
                                                                   rekv_ids
                                                           )
                                     ),
                        -- 2. Журнал: движения после архивного снимка (arh_kpv - 1) и до отчётной даты. Универсально для любой даты kpv
                        journal_lines AS (
                                         SELECT
                                             j.rekvid,
                                             j1.deebet,
                                             j1.kreedit,
                                             j1.lisa_d,
                                             j1.lisa_k,
                                             j1.kood1,
                                             j1.kood2,
                                             -- rahavoog только для движений текущего года, прошлые годы как остаток '00'
                                             CASE
                                                 WHEN j.kpv >= p.alg_kpv THEN coalesce(j1.kood3, '')
                                                 ELSE '00' END::VARCHAR(20) AS rahavoog,
                                             j1.summa,
                                             j1.tunnus,
                                             j1.proj,
                                             d.id                           AS doc_id
                                         FROM
                                             docs.doc                     d
                                                 INNER JOIN docs.journal  j ON j.parentid = d.id
                                                 INNER JOIN docs.journal1 j1 ON j1.parentid = j.id
                                                 INNER JOIN qryParams     p ON TRUE
                                         WHERE
                                               NOT p.kas_vana_version -- для запросов c 2026 года
                                           AND d.doc_type_id = p.doc_type_id
                                           AND d.status <> 3
                                           AND d.rekvid IN (
                                                               SELECT
                                                                   rekv_ids.rekv_id
                                                               FROM
                                                                   rekv_ids
                                                           )
                                           AND j.kpv >= p.arh_kpv -- после архивного снимка
                                           AND j.kpv <= p.kpv::DATE -- до отчётной даты
                                             -- отсекаем проводку открытия, она дублирует архивный снимок
                                           AND NOT EXISTS (
                                             SELECT
                                                 1
                                             FROM
                                                 docs.alg_saldo a
                                             WHERE
                                                   a.journal_id = d.id
                                               AND a.kpv = (p.arh_kpv - 1)::DATE
                                         )
                                     ),
                        qryUusSaldoAndmik AS (
                                                 -- alg db kaived
                                         SELECT
                                             k.kpv                                               AS kpv,
                                             k.rekvid,
                                             k.deebet                                            AS konto,
                                             case
                                                 when l.tyyp in (3, 4) then ''
                                                 when
                                                     left(k.deebet, 6) = '155920'
                                                         and k.rekvid not in (130, 28)
                                                     then ''
                                                 else
                                                     coalesce(k.lisa_d, '')
                                                 end                                             AS tp,
                                             case when l.tyyp in (3, 4) then '' else k.kood1 end AS tegev,
                                             --                                 k.kood2                                              AS allikas,
                                             case when l.tyyp in (3, 4) then '' else k.kood2 end AS allikas,
                                             '00'::varchar(20)                                   AS rahavoog,
                                             k.summa                                             AS deebet,
                                             0 :: NUMERIC                                        AS kreedit,
                                             k.tunnus,
                                             k.proj,
                                             k.docs_ids                                            as docs_ids
                                         FROM
                                             archive_data             k
                                                 INNER JOIN qryKontod l ON ltrim(rtrim(l.kood)) = ltrim(rtrim(k.deebet)),
                                                                      qryParams
                                         WHERE
                                             not qryParams.kas_vana_version -- для запросов c 2026 года
                                          UNION ALL
                                          -- archive kr kaived
                                         SELECT
                                             k.kpv                                               AS kpv,
                                             k.rekvid,
                                             k.kreedit                                           AS konto,
                                             --                                 k.lisa_k           AS tp,
                                             case
                                                 when l.tyyp in (3, 4) then ''
                                                 when
                                                     left(k.kreedit, 6) = '155920'
                                                         and k.rekvid not in (130, 28)
                                                     then ''
                                                 else k.lisa_k end                               AS tp,

                                             case when l.tyyp in (3, 4) then '' else k.kood1 end AS tegev,
                                             case when l.tyyp in (3, 4) then '' else k.kood2 end AS allikas,
                                             '00'                                                AS rahavoog,
                                             0                                                   AS deebet,
                                             k.summa :: NUMERIC                                  AS kreedit,
                                             k.tunnus,
                                             k.proj,
                                             k.docs_ids                                            as docs_ids
                                         FROM
                                             archive_data             k
                                                 INNER JOIN qryKontod l ON ltrim(rtrim(l.kood)) = ltrim(rtrim(k.kreedit)),
                                                                      qryParams
                                         WHERE
                                             not qryParams.kas_vana_version -- для запросов c 2026 года
                                         UNION ALL
                                         -- журнал, дебет (любой период после архива)
                                         SELECT
                                             p.kpv                                 AS kpv,
                                             jl.rekvid,
                                             jl.deebet                             AS konto,
                                             jl.lisa_d                             AS tp,
                                             coalesce(jl.kood1, '')::VARCHAR(20)   AS tegev,
                                             coalesce(jl.kood2, '')::VARCHAR(20)   AS allikas,
                                             jl.rahavoog                           AS rahavoog,
                                             sum(jl.summa)                         AS deebet,
                                             0::NUMERIC                            AS kreedit,
                                             jl.tunnus,
                                             jl.proj,
                                             array_agg(jl.doc_id)                  AS docs_ids
                                         FROM
                                             journal_lines jl,
                                             qryParams     p
                                         GROUP BY
                                             p.kpv, jl.rekvid, jl.deebet, jl.lisa_d, jl.kood1, jl.kood2, jl.rahavoog,
                                             jl.tunnus, jl.proj
                                         UNION ALL
                                         -- журнал, кредит (любой период после архива)
                                         SELECT
                                             p.kpv                                 AS kpv,
                                             jl.rekvid,
                                             jl.kreedit                            AS konto,
                                             jl.lisa_k                             AS tp,
                                             coalesce(jl.kood1, '')::VARCHAR(20)   AS tegev,
                                             coalesce(jl.kood2, '')::VARCHAR(20)   AS allikas,
                                             jl.rahavoog                           AS rahavoog,
                                             0::NUMERIC                            AS deebet,
                                             sum(jl.summa)                         AS kreedit,
                                             jl.tunnus,
                                             jl.proj,
                                             array_agg(jl.doc_id)                  AS docs_ids
                                         FROM
                                             journal_lines jl,
                                             qryParams     p
                                         GROUP BY
                                             p.kpv, jl.rekvid, jl.kreedit, jl.lisa_k, jl.kood1, jl.kood2, jl.rahavoog,
                                             jl.tunnus, jl.proj
                                     )

                    SELECT
                        qry.rekv_id,
                        trim(qry.konto) :: VARCHAR(20)              AS konto,
                        trim(qry.tp):: VARCHAR(20)                  AS TP,
                        trim(qry.tegev) :: VARCHAR(20)              AS tegev,
                        trim(qry.allikas) :: VARCHAR(20)            AS allikas,
                        trim(qry.rahavoog) :: VARCHAR(20)           AS rahavoog,
                        sum(CASE
                                WHEN EMPTY(qry.tyyp) OR qry.tyyp = 1 OR qry.tyyp = 3 THEN qry.deebet - qry.kreedit
                                ELSE 0 END)::NUMERIC(14, 2)     AS deebet,
                        sum(
                                CASE
                                    WHEN qry.tyyp = 2 OR qry.tyyp = 4 THEN qry.kreedit - qry.deebet
                                    ELSE 0 END)::NUMERIC(14, 2) AS kreedit,
                        qry.tyyp::INTEGER
                    FROM
                        (
                            -- uus saldoandmik db
                            select
                                s.rekvid                    AS rekv_id,
                                s.konto::TEXT                 AS konto,
                                (CASE
                                    -- J.Tsekanina, 20.02.2025 (убрать ранние хвосты)
                                     WHEN left(s.konto, 6) IN ('155920')
                                         AND s.rahavoog = '00'
                                         and s.rekvid in (28)
                                         THEN ''
                                     WHEN left(s.konto, 6) IN ('155920')
                                         AND s.rahavoog = '00'
                                         and s.rekvid in (130, 28)
                                         THEN case when empty(s.tp) then '800599' else s.tp end
                                     WHEN l.is_tp AND
                                          (l.tp_req <> '*' OR
                                           ltrim(rtrim(coalesce(s.rahavoog, ''))) = '01')
                                         THEN s.tp
                                     ELSE '' END)::CHAR(20) AS tp,
                                CASE
                                    -- J.Tsekanina, 20.02.2025
                                    WHEN left(s.konto, 6) IN ('155920')
                                        AND s.rahavoog = '00'
                                        and s.rekvid in (28)
                                        THEN ''

                                    WHEN left(s.konto, 6) IN ('155920')
                                        AND s.rahavoog = '00'
                                        and s.rekvid in (130, 28)
                                        then case when empty(s.tegev) then '09110' else s.tegev end
                                    WHEN left(s.konto, 6) = '155920'
                                        AND s.rahavoog::text = '00'
                                        THEN ''
                                    WHEN l.is_tegev AND (l.tt_req <> '*' OR
                                                         ltrim(rtrim(s.rahavoog)) = '01')
                                        THEN s.tegev
                                    ELSE
                                        '' END::TEXT        AS tegev,
                                (CASE
                                     WHEN l.is_allikas AND (l.a_req <> '*' OR
                                                            ltrim(rtrim(s.rahavoog)) = '01')
                                         THEN s.allikas
                                     ELSE
                                         '' END)::TEXT      AS allikas,

                                (CASE
                                     WHEN l.is_rahavoog
                                         --                             THEN '00'
                                         then s.rahavoog
                                     ELSE
                                         '' END)::TEXT      AS rahavoog,
                                CASE
                                    WHEN l.tyyp IS NULL OR l.tyyp IN (0, 1, 3)
                                        THEN (s.deebet) - (s.kreedit)
                                    ELSE 0 END              AS deebet,
                                CASE
                                    WHEN l.tyyp IS NOT NULL AND l.tyyp IN (2, 4)
                                        THEN (s.kreedit) - (s.deebet)
                                    ELSE 0 END              AS kreedit,
                                l.tyyp                      AS tyyp

                            from
                                qryUusSaldoAndmik        s
                                    inner join qryKontod l on l.kood = s.konto,
                                                         qryParams
                            where
                                  s.konto NOT IN ('999999',
                                                '000000',
                                                '888888')
                              and s.konto not like '9%'
                              AND ((qryParams.jsonb_params::JSONB ->> 'tunnus') IS NULL OR
                                   coalesce(s.tunnus, '') ILIKE
                                   coalesce((qryParams.jsonb_params::JSONB ->> 'tunnus'), '') || '%')
                              AND ((qryParams.jsonb_params::JSONB ->> 'proj') IS NULL OR
                                   coalesce(s.proj, '') ILIKE
                                   coalesce((qryParams.jsonb_params::JSONB ->> 'proj'), '') || '%')

                        ) qry
                    WHERE
                        (
                            qry.deebet <> 0
                                OR qry.kreedit <> 0)

                    GROUP BY
                        qry.rekv_id
                      , trim(qry.konto)
                      , trim(qry.tp)
                      , trim(qry.tegev)
                      , trim(qry.allikas)
                      , trim(qry.rahavoog)
                      , qry.tyyp
                ) tmp

            WHERE
                 tmp.deebet <> 0
              OR tmp.kreedit <> 0
            GROUP BY
                tmp.rekv_id
              , tmp.konto
              , tmp.tp
              , tmp.tegev
              , tmp.allikas
              , tmp.rahavoog
              , tmp.tyyp;
    ELSE
        -- СТАРАЯ ЛОГИКА (Legacy) для запросов до 2026 года
        raise notice 'Vana ';
        RETURN QUERY
            select a.*
            from
                eelarve.saldoandmik_aruanne_vana(
                        l_kpv:: date,
                        l_rekvid:: integer,
                        l_kond:: integer,
                        l_params:: jsonb) a;
    end if;
end;
$BODY$
    LANGUAGE plpgsql
    VOLATILE
    COST 100;

GRANT EXECUTE ON FUNCTION eelarve.saldoandmik_aruanne(DATE, INTEGER, INTEGER, JSONB) TO dbkasutaja;
GRANT EXECUTE ON FUNCTION eelarve.saldoandmik_aruanne(DATE, INTEGER, INTEGER, JSONB) TO dbpeakasutaja;
GRANT EXECUTE ON FUNCTION eelarve.saldoandmik_aruanne(DATE, INTEGER, INTEGER, JSONB) TO eelaktsepterja;
GRANT EXECUTE ON FUNCTION eelarve.saldoandmik_aruanne(DATE, INTEGER, INTEGER, JSONB) TO dbvaatleja;

/*
select
    sum(db1) over () as db1_kokku,
    sum(db2) over () as db2_kokku,
    sum(kr1) over () as kr1_kokku,
    sum(kr2) over () as kr2_kokku,
    *
from
    (
        SELECT
            qry1.deebet   as db1,
            qry2.deebet   as db2,
            qry1.kreedit  as kr1,
            qry2.kreedit  as kr2,
            qry1.konto    as konto1,
            qry2.konto    as konto2,
            qry1.tegev    as tegev1,
            qry2.tegev    as tegev2,
            qry1.allikas  as allikas1,
            qry2.allikas  as allikas2,
            qry1.rahavoog as rv1,
            qry2.rahavoog as rv2,
            qry1.tp       as tp1,
            qry2.tp       as tp2

        FROM
            eelarve.saldoandmik_aruanne_('2026-02-28' :: DATE, 63 :: INTEGER, 1 ::integer)                    qry1
                full outer join eelarve.saldoandmik_aruanne('2026-02-28' :: DATE, 63 :: INTEGER, 1 ::integer) qry2
                                on qry1.rekv_id = qry2.rekv_id
                                    and qry1.konto = qry2.konto
                                    and qry1.tegev = qry2.tegev
                                    and qry1.allikas = qry2.allikas
                                    and qry1.rahavoog = qry2.rahavoog
                                    and qry1.tp = qry2.tp
    ) qry
where
     db1 <> db2
  or kr1 <> kr2
  or konto1 <> konto2
  or tegev1 <> tegev2
  or allikas1 <> allikas2
  or rv1 <> rv2
  or tp1 <> tp2
*/
/*

select 1, * from eelarve.saldoandmik_aruanne_('2026-03-31' :: DATE, 63 :: INTEGER, 0 ::integer)
--where konto = '613060'
union all
select 2, * from eelarve.saldoandmik_aruanne('2026-03-31' :: DATE, 119 :: INTEGER, 1 ::integer)
--where konto = '613060'


select * from
522779.36 1 row retrieved starting from 1 in 25 s 195 ms (execution: 25 s 109 ms, fetching: 86 ms)
*/