module.exports = {
    grid: {
        gridConfiguration: [
            {id: "id", name: "id", width: "1px", show: false},
            {id: "number", name: "Number", width: "3%", type: "text"},
            {id: "kpv", name: "Kuupaev", width: "5%", type: 'date', interval: true},
            {id: "asutus", name: "Maksja", width: "10%"},
            {id: "summa", name: "Summa", width: "5%", type: "number", interval: true},
            {id: "yksus", name: "Üksus", width: "7%"},
            {id: "nimi", name: "Nimi", width: "10%"},
            {id: "isikukood", name: "Isikukood", width: "7%"},
            {id: "viitenr", name: "Viitenr", width: "6%"},
            {id: "printimine", name: "Arve esitatakse", width: "10%"},
            {id: "select", name: "Valitud", width: "5%", show: false, type: 'boolean', hideFilter: true},
            {id: "esitatud", name: "Kas esitatud?", width: "5%", type: 'select', data: ['', 'Jah', 'Ei'], show: false},
            {id: "rekv_asutus", name: "Asutus", width: "10%"},

        ],
        sqlString: `WITH
                        struktuur AS (
                                         SELECT
                                             r.id      AS rekvid,
                                             r.nimetus AS rekv_asutus
                                         FROM
                                             get_asutuse_struktuur($1::INTEGER) s
                                                 INNER JOIN ou.rekv             r ON r.id = s.rekv_id
                                     ),
                        doc_type AS (
                                         SELECT
                                             id
                                         FROM
                                             libs.library
                                         WHERE
                                               library = 'DOK'
                                           AND kood = 'ARV'
                                     )
                    SELECT
                        $2                                                                                 as user_id,
                        d.id,
                        btrim(a.number)::TEXT                                                              AS number,
                        a.rekvid,
                        to_char(a.kpv, 'DD.MM.YYYY')::TEXT                                                 AS kpv,
                        round(a.summa, 2)                                                                  AS summa,
                        to_char(a.tahtaeg, 'DD.MM.YYYY')::TEXT                                             AS tahtaeg,
                        round(a.jaak, 2)                                                                   AS jaak,
                        a.lisa,
                        to_char(a.tasud::DATE, 'DD.MM.YYYY')::TEXT                                         AS tasud,
                        a.tasudok,
                        a.userid,
                        btrim(asutus.nimetus)::TEXT                                                        AS asutus,
                        btrim(asutus.regkood)::TEXT                                                        AS vanem_isikukood,
                        a.asutusid,
                        a.journalid,
                        a.muud                                                                             AS markused,
                        jid.number                                                                         AS lausnr,
                        d.docs_ids,
                        (a.properties ->> 'aa')::TEXT                                                      AS aa,
                        COALESCE(a.properties ->> 'viitenr', lapsed.get_viitenumber(d.rekvid, l.id))::TEXT AS viitenr,
                        l.isikukood,
                        l.nimi,
                        COALESCE(a.properties ->> 'tyyp', '')::TEXT                                        AS tyyp,
                        TRUE                                                                               AS select,
                        CASE
                            WHEN EXISTS
                            (
                                SELECT
                                    1
                                FROM
                                    jsonb_array_elements(d.history) elem
                                WHERE
                                    elem ?| ARRAY ['print', 'email', 'earve']
                            ) THEN 'JAH'
                            ELSE 'EI'
                            END::TEXT                                                                      AS esitatud,
                        btrim(va.properties ->> 'pank')::TEXT                                              AS pank,
                        (
                            CASE WHEN va.kas_email THEN 'email;' ELSE '' END ||
                            CASE WHEN va.kas_paberil THEN 'paber;' ELSE '' END ||
                            CASE btrim(va.properties ->> 'pank')
                                WHEN 'SEB' THEN 'SEB;'
                                WHEN 'SWED' THEN 'SWED;'
                                ELSE ''
                                END
                            )::TEXT                                                                        AS printimine,
                        a.id                                                                               AS arv_id,
                        y.yksus,
                        st.rekv_asutus
                    FROM
                        struktuur                            st
                            INNER JOIN docs.arv              a ON a.rekvid = st.rekvid
                            INNER JOIN docs.doc              d ON d.id = a.parentid
                            INNER JOIN doc_type              dt ON dt.id = d.doc_type_id
                            INNER JOIN lapsed.liidestamine   ld ON ld.docid = d.id
                            INNER JOIN lapsed.laps           l ON l.id = ld.parentid
                            INNER JOIN lapsed.vanem_arveldus va
                                       ON va.parentid = l.id
                                           AND va.asutusid = a.asutusid
                                           AND va.rekvid = a.rekvid
                            INNER JOIN libs.asutus           asutus ON asutus.id = a.asutusid
                            LEFT JOIN  docs.journal          j ON j.parentid = a.journalid
                            LEFT JOIN  docs.journalid        jid ON jid.journalid = j.id
                            LEFT JOIN  LATERAL (
                                           SELECT
                                               string_agg(DISTINCT a1.properties ->> 'yksus', ',') AS yksus
                                           FROM
                                               docs.arv1 a1
                                           WHERE
                                               a1.parentid = a.id
                                           )                 y ON TRUE
                    WHERE
                          d.status <> 3
                      AND COALESCE((va.properties ->> 'kas_earve')::BOOLEAN, FALSE) IS TRUE
                      AND NULLIF(btrim(va.properties ->> 'pank'), '') IS NOT NULL
                      AND NOT (
                        (a.properties ->> 'ettemaksu_period') IS NOT NULL
                            AND (a.properties ->> 'tyyp') IS NULL
                        )
                    ORDER BY
                        y.yksus`,     //  $1 всегда ид учреждения $2 - всегда ид пользователя
        params: '',
        alias: 'curLasteArved',
    },
    print: [
        {
            view: 'arve_register',
            params: 'sqlWhere'
        },
    ],
    earve: [
        {
            params: 'id',
            register: `UPDATE docs.doc
                       SET history = history ||
                                     (SELECT row_to_json(row)
                                      FROM (SELECT now()                                                AS earve,
                                                   (SELECT kasutaja FROM ou.userid WHERE id = $2)::TEXT AS user) row)::JSONB
                       WHERE id IN (
                           SELECT unnest(string_to_array($1::TEXT, ','::TEXT))::INTEGER
                       )`

        }
    ]

};
