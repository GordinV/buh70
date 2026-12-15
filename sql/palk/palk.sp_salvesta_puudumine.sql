DROP FUNCTION IF EXISTS palk.sp_salvesta_puudumine(DATA JSON, userid INTEGER, user_rekvid INTEGER);

CREATE FUNCTION palk.sp_salvesta_puudumine(data JSON, userid INTEGER, user_rekvid INTEGER)
    RETURNS INTEGER
    LANGUAGE plpgsql
AS
$$
DECLARE
    puudumine_id                INTEGER;
    userName                    TEXT;
    doc_id                      INTEGER           = data ->> 'id';
    doc_data                    JSON              = data ->> 'data';
    doc_kpv1                    DATE              = doc_data ->> 'kpv1';
    doc_kpv2                    DATE              = doc_data ->> 'kpv2';
    doc_paevad                  INTEGER           = doc_data ->> 'paevad';
    doc_arvestatud_paevad       numeric(6, 3)     = case
                                                        when (doc_data ->> 'arvestatud_paevad')::text = '' then null::text
                                                        else (doc_data ->> 'arvestatud_paevad')::text end::numeric(6, 3); -- расчетные дни
    doc_puudumiste_liik         PUUDUMISTE_LIIGID = (doc_data ->> 'puudumiste_liik') :: TEXT;
    doc_tyyp                    INTEGER           = doc_data ->> 'tyyp';
    doc_lepingid                INTEGER           = doc_data ->> 'lepingid';
    doc_libid                   INTEGER           = doc_data ->> 'libid';
    doc_summa                   NUMERIC(14, 4)    = doc_data ->> 'summa';
    doc_uleajatunnid            numeric           = doc_data ->> 'uleajatunnid'; -- часы переработки для командировок
    doc_ule_tunnid              numeric           = doc_data ->> 'ule_tunnid'; -- расчетные часы переработки для koolitus
    doc_pidu_tunnid             numeric           = doc_data ->> 'pidu_tunnid'; -- расчетные часы работы в праздники для koolitus

    doc_muud                    TEXT              = doc_data ->> 'muud';
    doc_kas_arvesta_parandus    integer           = doc_data ->> 'kas_arvesta_parandus';
    doc_puudumiste_kood         text              = doc_data ->> 'puudumiste_kood'; -- код из вирософт
    doc_puudumise_tyyp          text              = doc_data ->> 'puudumise_tyyp'; -- E, J тип больничного (первичный или повторный)
    doc_eelmise_puudumine_id    integer           = doc_data ->> 'eelmise_puudumine_id'; -- ссылка на предыдущий документ
    doc_allikas_e               text              = doc_data ->> 'allikas_e'; -- источник (основной) для расчета
    doc_allikas_j               text              = doc_data ->> 'allikas_j'; -- источник (основной) для расчета
    doc_arvestatud_paevad_j     integer           = doc_data ->> 'arvestatud_paevad_j'; -- кол-во дней больничного со второго источника
    doc_VM_kpv                  date              = doc_data ->> 'vm_kpv';
    doc_uhendatud_pudumised     jsonb             = case
                                                        when nullif(btrim(doc_data ->> 'uhendatud_pudumised'), '') is null
                                                            then null::jsonb
                                                        else (doc_data ->> 'uhendatud_pudumised')::jsonb
        end; -- связанные отстуствия
    doc_uhendatud_puudumisega   integer           = nullif(btrim(doc_data ->> 'uhendatud_puudumisega'), '')::integer; -- участвует в обьединении (id главного отсутствия)
    new_history                 JSONB;
    v_puudumine                 RECORD;
    is_import                   BOOLEAN           = data ->> 'import';
    doc_details                 JSONB             = case
                                                        when nullif(btrim(doc_data ->> 'gridData'), '') is null
                                                            then '[]'::jsonb
                                                        else (doc_data ->> 'gridData')::jsonb
        end;
    kas_ainult_pk               boolean           = false; -- если есть прерывание и уже расчет, то делаем только прерываение

    json_data                   JSONB;
    v_pk                        record;
    v_palk_oper                 record;
    v_palk_oper_to_delete       record;
    l_puhkuse_summa             numeric(14, 4)    = 0;
    l_puhkuse_paevad            numeric           = 0;
    l_toopaevad                 integer           = 0;
    l_katkestuse_summa          numeric(14, 4)    = 0;
    i                           integer           = 0;
    l_palk_oper_lib_id          integer;
    l_function                  text;
    l_params                    json;
    tulemus                     record;
    l_tulemus_json              json;
    l_dok_id                    integer;
    l_save_params               jsonb;
    l_libs_ids                  integer[];
    l_leping_ids                integer[];
    l_isik_ids                  integer[];
    kas_alus                    boolean           = false;
    v_isik                      record;
    l_koolituse_paevad          numeric           = 0; -- преобразуем часы в дни согласно нагрузке
    kas_overlaps                boolean           = false; -- есть ли в данном периоде еще одно отсутствие
    v_katkestuse_alus_palk_oper record;
    kas_kustuta_katkestus       boolean           = false;
    l_success                   record;
BEGIN
    IF (doc_id IS NULL)
    THEN
        doc_id = doc_data ->> 'id';
    END IF;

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
        RAISE exception 'Viga: User not found %', userName;
    END IF;

    -- Проверка на отрицательное кол-во дней
    if doc_paevad < 0 then
        raise exception 'Viga: päevade arv on vale';
    end if;

    if doc_uleajatunnid is null and doc_ule_tunnid is not null then
        -- если часы переработки не заданы
        doc_uleajatunnid = doc_ule_tunnid;
    end if;

    -- контроль: нельзя править дочернее отсутствие, входящее в свод,
    -- а главную запись свода можно сохранить для снятия объединения (когда doc_uhendatud_pudumised IS NULL или пустой массив)
    if coalesce(doc_id, 0) > 0 and exists
    (
        select 1
        from
            palk.puudumine p
        where
              p.id = doc_id
          and (
                  -- дочернюю запись, входящую в чужой свод, править нельзя
                  coalesce(nullif(btrim(p.properties ->> 'uhendatud_puudumisega'), '')::integer, 0) > 0
                  -- главную запись свода нельзя править, если не снимается объединение
                  or (
                      jsonb_typeof(p.properties -> 'uhendatud_pudumised') = 'array'
                      and case
                              when jsonb_typeof(p.properties -> 'uhendatud_pudumised') = 'array'
                                  then jsonb_array_length(p.properties -> 'uhendatud_pudumised') > 0
                              else false
                          end
                      and doc_uhendatud_pudumised is not null
                      and case
                              when jsonb_typeof(doc_uhendatud_pudumised) = 'array'
                                  then jsonb_array_length(doc_uhendatud_pudumised) > 0
                              else true
                          end
                  )
              )
    )
    then
        raise exception 'Viga: Ühendatud puudumised paranda ei saa';
    end if;

    -- расчет или удаление прерывания отсутствия
    if coalesce(doc_kas_arvesta_parandus, 0) = 1 and (doc_details is null or jsonb_array_length(doc_details) = 0) then
        -- есть поправка на прерываение, но оно в удалении
        select
            p.properties -> 'pk'
        into doc_details
        from
            palk.puudumine p
        where
            p.id = doc_id;

        -- помечаем строки на удаление
        SELECT
            jsonb_agg(elem || '{
              "deleted": "1"
            }'::jsonb) AS updated_array
        into doc_details
        FROM
            jsonb_array_elements(
                    doc_details) AS elem;

        kas_kustuta_katkestus = true;
    end if;


    select
        a.regkood     as ik,
        trim(nimetus) as isik,
        t.toopaev
    into v_isik
    from
        palk.tooleping             t
            inner join libs.asutus a on t.parentid = a.id
    where
        t.id = doc_lepingid;

    if doc_puudumiste_liik = 'KOOLITUS' and v_isik.toopaev > 0 then
        l_koolituse_paevad = round((doc_summa / v_isik.toopaev), 4);
    end if;

    json_data =
            jsonb_build_object(
                    'arvestatud_paevad', doc_arvestatud_paevad,
                    'arvestatud_paevad_j', doc_arvestatud_paevad_j,
                    'pk', doc_details,
                    'kas_arvesta_parandus', doc_kas_arvesta_parandus,
                    'puudumiste_kood', doc_puudumiste_kood,
                    'puudumise_tyyp', doc_puudumise_tyyp,
                    'eelmise_puudumine_id', doc_eelmise_puudumine_id,
                    'allikas_e', doc_allikas_e,
                    'allikas_j', doc_allikas_j,
                    'arvestatud_paevad_j', doc_arvestatud_paevad_j,
                    'vm_kpv', doc_VM_kpv,
                    'uleajatunnid', doc_uleajatunnid,
                    'pidu_tunnid', doc_pidu_tunnid,
                    'koolituse_paevad', l_koolituse_paevad,
                    'uhendatud_pudumised', doc_uhendatud_pudumised
            );


    -- проверка на наличие отсутствия в периоде

    select
        case
            when
                (doc_kpv1::date::date, doc_kpv2::date::date) OVERLAPS (qry.kpv1::date, qry.kpv2::date)
                    and k_kpv1 is not null and k_kpv2 is not null
                    and
                not (doc_kpv1::date::date, doc_kpv2::date::date) OVERLAPS (qry.k_kpv1::date, qry.k_kpv2::date) then
                true
            else false end as kas_overlaps
    into kas_overlaps
    from
        (
            select
                p.id,
                p.lepingid,
                p.kpv1,
                p.kpv2,
                case
                    WHEN jsonb_typeof(p.properties -> 'pk') = 'array' THEN
                        (p.properties -> 'pk' -> 0 ->> 'kpv1')::DATE end as k_kpv1,
                case
                    WHEN jsonb_typeof(p.properties -> 'pk') = 'array' THEN
                        (p.properties -> 'pk' -> 0 ->> 'kpv1')::DATE end as k_kpv2
            from
                palk.puudumine                          p
                    INNER JOIN palk.com_puudumiste_tyyp tyyp ON tyyp.liik = p.puudumiste_liik AND p.tyyp = tyyp.id
            where
                  p.lepingid = doc_lepingid
              and (doc_kpv1::date, doc_kpv2::date) OVERLAPS (p.kpv1::date, p.kpv2::date)
              and coalesce(doc_id, 0) <> p.id
              and p.status <> 'deleted'
              and not array ['PH'] @> tyyp.vs_kooded
        ) qry;
    if kas_overlaps then
        raise exception 'Viga: Selles ajavahemikus töötaja juba puudub, nimi: %,lepingid: %, puudumise id: %', v_isik.isik, doc_lepingid, doc_id;
    end if;

    -- вставка или апдейт docs.doc

    IF doc_id IS NULL OR doc_id = 0
    THEN
        SELECT
            row_to_json(row)
        INTO new_history
        FROM
            (
                SELECT
                    now()    AS created,
                    userName AS user
            ) row;

        INSERT INTO
            palk.puudumine (lepingid, libid, summa, kpv1, kpv2, paevad, puudumiste_liik, tyyp, status, ajalugu, muud,
                            properties)
        VALUES
            (doc_lepingid, doc_libid, doc_summa, doc_kpv1, doc_kpv2, doc_paevad,
             doc_puudumiste_liik :: PUUDUMISTE_LIIGID,
             doc_tyyp, 'active',
             new_history, doc_muud, json_data)
        RETURNING id
            INTO puudumine_id;


    ELSE

        SELECT
            p.id,
            p.kpv1,
            p.kpv2,
            p.paevad,
            p.summa,
            p.muud,
            p.puudumiste_liik,
            p.tyyp,
            p.lepingid,
            (p.properties ->> 'palk_oper_id')::integer                    as palk_oper_id,
            t.parentid                                                    as isik_id,
            p.properties ->> 'algorithm'                                  as algorithm,
            ((p.properties ->> 'data')::jsonb -> 0 ->> 'paevad')::integer as arv_puhkuse_paevad,
            p.properties -> 'data'                                        as json_data,
            p.properties -> 'lisa'                                        as json_lisa,
--            ((p.properties ->> 'data')::jsonb -> 0 ->> 'summa')::numeric  as arv_puhkuse_summa,
            case
                when (p.properties ->> 'algorithm')::text ilike '%sitsi%'
                    then round((p.properties ->> 'arv_paevad_perioodis')::numeric *
                               (p.properties ->> 'avg_paeva_summa')::numeric, 2)

                when p.properties ->> 'puhkuse_summa' is not null and
                     (p.properties ->> 'puhkuse_summa')::numeric > 0
                    then (p.properties ->> 'puhkuse_summa')::numeric(12, 2)
                when p.properties -> 'data' is not null and
                     p.properties -> 'data' -> 0 is not null
                    then (p.properties -> 'data' -> 0 ->> 'summa')::numeric
                else
                    round((p.properties ->> 'avg_paeva_summa')::numeric *
                          (p.properties ->> 'arvestatud_paevad')::numeric,
                          2) end::numeric(12, 2)                          as arv_puhkuse_summa

        INTO v_puudumine
        FROM
            palk.puudumine                p
                inner join palk.tooleping t on t.id = p.lepingid
        WHERE
            p.id = doc_id;

        if v_puudumine.palk_oper_id is not null then
            kas_alus = true;
--            raise exception 'Viga, alus operatsioonpuudub';
        end if;

        -- снимем метку с отсутствий, которые раньше входили в этот свод, но были исключены
        update palk.puudumine
        set
            properties = properties - 'uhendatud_puudumisega'
        where
              (properties ->> 'uhendatud_puudumisega')::integer = doc_id
          and id not in (
                            select
                                elem::integer
                            from
                                jsonb_array_elements_text(
                                        case
                                            when jsonb_typeof(doc_uhendatud_pudumised) = 'array'
                                                then doc_uhendatud_pudumised
                                            else '[]'::jsonb
                                            end
                                ) as elem
                        );

        -- отметим отсутствия, которые вошли в свод (по PK id)
        if jsonb_typeof(doc_uhendatud_pudumised) = 'array' then
            update palk.puudumine
            set
                properties = coalesce(properties, '{}'::jsonb) || jsonb_build_object('uhendatud_puudumisega', doc_id)
            where
                  id in (
                            select
                                elem::integer
                            from
                                jsonb_array_elements_text(doc_uhendatud_pudumised) as elem
                        )
              and id <> doc_id
              and coalesce((properties ->> 'uhendatud_puudumisega')::integer, 0) <> doc_id;
        end if;

        -- check for puudumine katkestus
        if jsonb_array_length(doc_details::jsonb) > 0 then
            -- базовая операция отпускные
            for v_pk in
                select *
                from
                    jsonb_to_recordset((doc_details)
                    ) as x(kpv1 date, kpv2 date, paevad integer, toopaevad integer, summa numeric, alus text,
                           palk_oper_id integer,
                           deleted text)
                where
                    paevad > 0
                loop
                    -- дорасчет календарных дней
                    if v_pk.toopaevad is null or v_pk.toopaevad = 0 and v_pk.deleted::text <> '1' then
                        l_toopaevad = palk.get_work_days(jsonb_build_object('kuu', extract(month from v_pk.kpv1),
                                                                            'aasta', extract(year from v_pk.kpv1),
                                                                            'paev', extract(day from v_pk.kpv1),
                                                                            'lopp',
                                                                            extract(day from v_pk.kpv2)) :: JSON);

                        doc_details = jsonb_set(doc_details, array [i::text,'toopaevad'], to_jsonb(l_toopaevad));

                    end if;

                    raise notice 'doc_kas_arvesta_parandus %, v_pk.palk_oper_id %, kas_alus %, doc_kas_arvesta_parandus %',doc_kas_arvesta_parandus, v_pk.palk_oper_id, kas_alus, doc_kas_arvesta_parandus;

                    if kas_alus and coalesce(v_pk.palk_oper_id, 0) = 0 and doc_kas_arvesta_parandus = 1 and
                       coalesce(v_pk.deleted, '0')::text <> '1' then
                        select
                            po.summa,
                            v_puudumine.paevad,
                            v_puudumine.arv_puhkuse_summa / v_puudumine.paevad * v_pk.paevad,
                            po.libid
                        into l_puhkuse_summa, l_puhkuse_paevad , l_katkestuse_summa, l_palk_oper_lib_id
                        from
                            palk.palk_oper po
                        where
                            po.parentid = v_puudumine.palk_oper_id::integer;

-- Сделала отзыв на 6 и 7 сентября - это 2 выходных дня. На них отпускные не начислялись, соответственно и снимать не надо ничего. VB 16.09.2025
                        if coalesce(v_puudumine.algorithm, 'Null') = 'Palk' then

                            -- берем дни из расчета (без учета выходных
                            l_toopaevad = (
                                              select
                                                  p.too_paevad
                                              from
                                                  palk.arvuta_puudumise_paevad(jsonb_build_object('alg_kpv', v_pk.kpv1, 'lopp_kpv', v_pk.kpv2)) p
                                          );
                            l_katkestuse_summa =
                                    v_puudumine.arv_puhkuse_summa / v_puudumine.paevad * l_toopaevad;
                        end if;


                        doc_details = jsonb_set(doc_details, array [i::text,'summa'], to_jsonb(l_katkestuse_summa));

                        -- создаем операцию
                        -- расчет
                        if doc_puudumiste_liik in ('PUHKUS') and doc_kas_arvesta_parandus = 1 and
                           l_katkestuse_summa > 0 and v_puudumine.palk_oper_id is not null then
                            -- Готовим параметры для расчета
                            select
                                po.doklausid as dokpropid,
                                po.kood1,
                                po.kood2,
                                po.kood5,
                                po.konto,
                                po.tunnus,
                                po.proj,
                                po.tp,
                                po.tululiik,
                                po.libid
                            into v_palk_oper
                            from
                                palk.palk_oper po
                            where
                                po.parentid = v_puudumine.palk_oper_id;

                            -- ищем операцию предоплаты в периоде, на которые попадает прерываение. Если такой есть, то дополняем операцию предоплатой и периодом предоплаты
                            select
                                (po.properties ->> 'ettemaksu_periood')::date as ettemaksu_periood,
                                (po.properties ->> 'kas_ettemaks')::boolean   as kas_ettemaks
                            from
                                palk.palk_oper po,
                                palk.puudumine p
                            where
                                  po.lepingid = v_puudumine.lepingid
                              and (po.properties ->> 'puudumise_id')::integer = v_puudumine.id
                              and p.id = v_puudumine.id
                              and po.libid = v_palk_oper.libid -- используем операцию, на которой есть отпускные
                              and (po.properties ->> 'ettemaksu_periood')::date = get_last_day(v_pk.kpv1::date)
                            order by po.summa desc
                            limit 1
                            into v_katkestuse_alus_palk_oper;


                            SELECT
                                row_to_json(row)
                            INTO l_params
                            FROM
                                (
                                    SELECT
                                        v_pk.kpv1               AS kpv,
                                        user_rekvid             AS rekvid,
                                        doc_lepingid            AS lepingid,
                                        l_palk_oper_lib_id      AS libid,
                                        -1 * l_katkestuse_summa as alus_summa
                                ) row;

                            -- определяем расчетную процедуру
                            l_function = 'palk.sp_calc_arv';

                            -- вызов процедура расчета

                            EXECUTE 'select * from ' || l_function || '($1, $2)'
                                INTO STRICT tulemus
                                USING userid, l_params;

                            l_tulemus_json = row_to_json(tulemus);

                            IF tulemus.summa IS NOT NULL AND tulemus.summa <> 0
                            THEN

                                SELECT
                                    0 :: INTEGER                                                       AS id,
                                    v_pk.kpv1                                                          AS kpv,
                                    v_pk.kpv1                                                          as maksekpv,
                                    doc_lepingid                                                       AS lepingid,
                                    l_palk_oper_lib_id                                                 AS libid,
                                    tulemus.summa                                                      AS summa,
                                    v_palk_oper.dokpropid                                              AS dokpropid,
                                    v_palk_oper.kood1                                                  AS kood1,
                                    v_palk_oper.kood2                                                  AS kood2,
                                    v_palk_oper.kood5                                                  AS kood5,
                                    null                                                               AS kood4,
                                    v_palk_oper.konto                                                  AS konto,
                                    v_palk_oper.tunnus                                                 AS tunnus,
                                    null                                                               AS korrkonto,
                                    v_palk_oper.proj                                                   AS proj,
                                    v_palk_oper.tp :: TEXT                                             AS tp,
                                    coalesce((l_tulemus_json ->> 'tm') :: NUMERIC, 0) :: NUMERIC       AS tulumaks,
                                    coalesce((l_tulemus_json ->> 'sm') :: NUMERIC, 0) :: NUMERIC       AS sotsmaks,
                                    coalesce((l_tulemus_json ->> 'tki') :: NUMERIC, 0) :: NUMERIC      AS tootumaks,
                                    coalesce((l_tulemus_json ->> 'tka') :: NUMERIC, 0) :: NUMERIC      AS tka,
                                    coalesce((l_tulemus_json ->> 'pm') :: NUMERIC, 0) :: NUMERIC       AS pensmaks,
                                    coalesce((l_tulemus_json ->> 'mvt') :: NUMERIC, 0) :: NUMERIC      AS tulubaas,
                                    v_palk_oper.tululiik                                               AS tululiik,
                                    l_tulemus_json ->> 'selg' :: TEXT                                  AS muud,
                                    TRUE                                                               AS kas_lausend,
                                    FALSE                                                              AS kas_kas_arvesta_saldo,
                                    v_puudumine.id                                                     as puudumise_id,
                                    coalesce(v_katkestuse_alus_palk_oper.kas_ettemaks, false)::boolean as kas_ettemaks,
                                    v_katkestuse_alus_palk_oper.ettemaksu_periood                      as ettemaksu_periood
                                INTO v_palk_oper;

                                l_save_params = row_to_json(v_palk_oper)::JSONB;

                                -- save results
                                l_dok_id =
                                        palk.sp_salvesta_palk_oper(
                                                json_build_object('data', l_save_params, 'kas_lausend', true) :: JSON,
                                                userid,
                                                user_rekvid);

                                doc_details =
                                        jsonb_set(doc_details, array [i::text,'palk_oper_id'], to_jsonb(l_dok_id));

                                -- расчет налогов
                                select
                                    array_agg(pk.libid)
                                into l_libs_ids
                                from
                                    palk.palk_kaart             pk
                                        inner join libs.library l on l.id = pk.libid
                                where
                                      pk.lepingid = doc_lepingid
                                  and pk.status = 1
                                  and (l.properties::jsonb ->> 'liik')::integer in (2, 3, 4, 5, 7, 8);

                                -- готовим параметры

                                SELECT
                                    row_to_json(row)
                                INTO l_params
                                FROM
                                    (
                                        SELECT
                                            array_append(l_leping_ids, doc_lepingid)      AS leping_ids,
                                            l_libs_ids                                    AS lib_ids,
                                            array_append(l_isik_ids, v_puudumine.isik_id) as isik_ids,
                                            array []::integer[]                           as osakond_ids,
                                            v_pk.kpv1                                     AS kpv,
                                            v_pk.kpv1::date                               as maksekpv,
                                            v_palk_oper.dokpropid                         AS dokprop,
                                            FALSE                                         AS is_delete_prev_oper,
                                            false                                         as kas_arvesta_minsots
                                    ) row;


                                PERFORM palk.gen_palkoper(userid, l_params:: JSON);


                            end if;
                        end if;
                    else
                        raise notice 'v_pk.deleted %, doc_details %',v_pk.deleted, doc_details;
                        if v_pk.deleted = '1' then
                            select result into l_dok_id from palk.sp_delete_palk_oper(userid, v_pk.palk_oper_id);
                            if coalesce(l_dok_id, 0) = 1 then
                                doc_details =
                                        jsonb_set(doc_details, array [i::text,'palk_oper_id'], to_jsonb(null::integer));
                            end if;

                        end if;
                    end if;

                    if coalesce(v_pk.deleted, '0')::text = '1' then
                        --удаляем связанные операции отмены
                        for v_palk_oper_to_delete in
                            select
                                parentid as doc_id
                            from
                                palk.palk_oper po
                            where
                                  po.lepingid = v_puudumine.lepingid
                              and (po.parentid = v_pk.palk_oper_id or ((
                                jsonb_typeof(po.properties -> 'alus_oper_ids') = 'array'
                                    AND (po.properties -> 'alus_oper_ids') @>
                                        ('[]'::jsonb || to_jsonb(v_pk.palk_oper_id)::jsonb)
                                )
                                ))
                            loop
                                l_success =
                                        palk.sp_delete_palk_oper(userid::INTEGER, v_palk_oper_to_delete.doc_id, true,
                                                                 true);

                                raise notice 'l_success %',l_success;
                            end loop;


                        doc_details = (
                                          SELECT
                                              coalesce(
                                                      (
                                                          SELECT
                                                              jsonb_agg(elem)
                                                          FROM
                                                              jsonb_array_elements(doc_details) AS elem
                                                          WHERE
                                                              elem ->> 'deleted' IS DISTINCT FROM '1'
                                                      ),
                                                      '[]'::jsonb)
                                      );

                        raise notice 'deleted doc_details %',doc_details;
                    end if;

                    i = i + 1;
                end loop;

            if kas_alus then
                -- создаем расчет

                select *,
                       po.doklausid as dokpropid
                into v_palk_oper
                from
                    palk.palk_oper po
                where
                    parentid = v_puudumine.palk_oper_id;
            end if;

        end if;

        -- контроль на пересохранением
        if v_puudumine.palk_oper_id is not null and exists
        (
            select
                id
            from
                palk.palk_oper
            where
                parentid = v_puudumine.palk_oper_id
        ) then

            raise notice 'kas_ainult_pk %, doc_details %',kas_ainult_pk, doc_details;

            if not kas_kustuta_katkestus and jsonb_array_length(doc_details::jsonb) = 0 then
                -- прерывание разрешено
                raise exception 'Viga: puudumist ei saa muuta, sest sellega on seotud palgaoperatsioone. Kustuta enne seotud palgaoperatsioonid';
            else
                kas_ainult_pk = true;
            end if;

            SELECT
                row_to_json(row)
            INTO new_history
            FROM
                (
                    SELECT
                        now()       AS updated,
                        userName    AS user,
                        v_puudumine AS puudumine
                ) row;
        end if;

        if kas_ainult_pk then
            -- вносим изменения только в части прерывания отпуска
            json_data =
                    jsonb_build_object(
                            'pk', doc_details,
                            'kas_arvesta_parandus', doc_kas_arvesta_parandus,
                            'data', v_puudumine.json_data,
                            'lisa', v_puudumine.json_lisa
                    );

            UPDATE palk.puudumine
            SET
                ajalugu    = '[]'::jsonb || coalesce(ajalugu, '[]'::jsonb) || new_history,
                properties = coalesce(properties, '{}'::jsonb) || json_data
            WHERE
                id = doc_id
            RETURNING id
                INTO puudumine_id;

        else

            UPDATE palk.puudumine
            SET
                libid           = doc_libid,
                summa           = doc_summa,
                ajalugu         = '[]'::jsonb || coalesce(ajalugu, '[]'::jsonb) || new_history,
                kpv1            = doc_kpv1,
                kpv2            = doc_kpv2,
                paevad          = doc_paevad,
                puudumiste_liik = doc_puudumiste_liik :: PUUDUMISTE_LIIGID,
                tyyp            = doc_tyyp,
                muud            = doc_muud,
                properties      = coalesce(properties, '{}'::jsonb) || json_data
            WHERE
                id = doc_id
            RETURNING id
                INTO puudumine_id;
        end if;


    END IF;
    RETURN puudumine_id;
END;
$$;

/*
SELECT palk.sp_salvesta_puudumine(
    '{"id":157910,"data":{"algorithm":"Arveldus","allikas":"LE-P","amet":"Varustaja","artikkel":"5002","arvestatud_paevad":14,"arv_paevad_perioodis":102,"avg_paeva_summa":22.650000,"doc_type_id":"PUUDUMINE","id":157910,"kas_arvesta_parandus":1,"kpv1":"20250915","kpv2":"20250928","lepingid":30766,"libid":0,"muud":null,"paevad":14,"palk_oper_id":0,"params_kpv1":"20250201","params_kpv2":"20250731","parentid":11019,"pt_nimetus":"Korraline puhkus","puudumiste_liik":"PUHKUS","selg":"Kalendri paevad periodis:181 pidupaavad:7 puudumised:21.04.2025 - 25.04.2025, paevad:5,23.05.2025 - 31.05.2025, paevad:9,01.06.2025 - 30.06.2025, paevad:27,01.07.2025 - 31.07.2025, paevad:31, Arveldused kokku:2309.93 kasutatud koodid: PPALK-KESK-09110","status":"active","summa":60,"tegev":"09110","tunnus":"0911032","tyyp":1,"userid":4824,"vs_kooded":"{P}","gridData":[{"alus":"test","deleted":"0","kpv1":"20250918","kpv2":"20250922","paevad":5,"palk_oper_id":0,"summa":0,"toopaevad":3,"userid":4824}]}}',
    4824, 96)
*/