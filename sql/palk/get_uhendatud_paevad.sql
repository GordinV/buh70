DROP FUNCTION IF EXISTS palk.get_uhendatud_paevad(JSONB);

--tahtpaevad
CREATE FUNCTION palk.get_uhendatud_paevad(IN uhendatud_pudumised JSONB)
    RETURNS TABLE
            (
                uhendatud_tunnid NUMERIC,
                uhendatud_paevad NUMERIC
            )
as
$BODY$
select
    sum(pp.summa)::NUMERIC  as tunnid,
    sum(pp.paevad)::NUMERIC as paevad
from
    palk.puudumine pp
where uhendatud_pudumised is not null and
    to_jsonb(id) in (
                        select
                            jsonb_array_elements(uhendatud_pudumised)::jsonb
                    )

$BODY$
    LANGUAGE sql VOLATILE
                 COST 100;

GRANT EXECUTE ON FUNCTION palk.get_uhendatud_paevad( JSONB ) TO dbkasutaja;
GRANT EXECUTE ON FUNCTION palk.get_uhendatud_paevad( JSONB ) TO dbpeakasutaja;
GRANT EXECUTE ON FUNCTION palk.get_uhendatud_paevad( JSONB ) TO dbvaatleja;

-- lepingid, kuu, aasta, alg_kpv , lopp_kpv, toograf

/*
SELECT *
FROM palk.get_uhendatud_paevad( '[176326, 176327, 176328, 176329, 176330, 176331, 176332, 176333, 176334]'::jsonb );
*/