

-- =====================================================================================
-- PART DATA REDUCTION - FAST VERSION (set-based, no row-by-row deletes where avoidable)
-- =====================================================================================
-- Requires PostgreSQL 12+.  Edit ONLY the run_config INSERT in section 1.
--
-- HOW IT IS FAST
--   1. One hash-join scan per child table (LEFT JOIN to a small lookup of retained values)
--      instead of correlated NOT EXISTS sub-selects.
--   2. Per table the cheapest method is chosen automatically:
--        REBUILD : copy the rows to KEEP into a temp table, TRUNCATE, reload.  Cost is
--                  proportional to the rows KEPT. No per-row delete, no triggers firing per
--                  row, no dead tuples, no VACUUM needed, indexes come out fresh.
--        DELETE  : used when only a small share of the table goes, or when the table cannot
--                  be truncated. Rows are removed via a TID array (one pass).
--        SKIP    : nothing to delete.
--   3. Tables linked by FKs are rebuilt together (one TRUNCATE, reloaded parent first).
--   4. User triggers are disabled during the work (config flag) so audit triggers do not
--      fire once per row. NOTE: this means DELETE/INSERT triggers do NOT run for this cleanup.
--   5. Temp lookup tables are ANALYZEd, work_mem is raised, candidate-column discovery reads
--      a bounded sample instead of whole tables.
--   Every step prints: [clock] #step | this step took | total so far | what | rows
--   and the slowest steps are listed at the end.
--
-- Rows kept in the parent: proportional quota per combination of group_columns (at least 1
-- per complete combination), chosen deterministically by MD5(id). Rows with NULL in any
-- group column are not eligible. A child row is removed when ANY of its mapped non-NULL
-- references points to a parent that is not retained (deleted parent or orphan value).
--
-- Single transaction: any error rolls everything back. Last statement is COMMIT.
-- =====================================================================================

BEGIN;

-- ------------------------------------------------------------------ 0. TIMING TOOLS
CREATE TEMP TABLE step_clock (t0 timestamptz NOT NULL, tprev timestamptz NOT NULL, n int NOT NULL) ON COMMIT DROP;
INSERT INTO step_clock VALUES (clock_timestamp(), clock_timestamp(), 0);

CREATE TEMP TABLE step_log (
    step_no int, finished_at timestamptz, step text, duration interval, rows_affected bigint
) ON COMMIT DROP;

CREATE FUNCTION pg_temp.log_step(p_msg text, p_rows bigint DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $f$
DECLARE
    v_t0 timestamptz; v_prev timestamptz; v_n int; v_now timestamptz := clock_timestamp();
BEGIN
    SELECT t0, tprev, n INTO v_t0, v_prev, v_n FROM pg_temp.step_clock;
    UPDATE pg_temp.step_clock SET tprev = v_now, n = n + 1;
    INSERT INTO pg_temp.step_log VALUES (v_n + 1, v_now, p_msg, v_now - v_prev, p_rows);
    RAISE NOTICE '[%] #% | step % | total % | %',
        to_char(v_now, 'HH24:MI:SS.MS'), lpad((v_n + 1)::text, 3, '0'),
        to_char(v_now - v_prev, 'HH24:MI:SS.MS'), to_char(v_now - v_t0, 'HH24:MI:SS.MS'),
        p_msg || CASE WHEN p_rows IS NULL THEN '' ELSE format(' | rows %s', p_rows) END;
END
$f$;

CREATE FUNCTION pg_temp.exec_logged(p_msg text, p_sql text)
RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE n bigint;
BEGIN
    EXECUTE p_sql;
    GET DIAGNOSTICS n = ROW_COUNT;
    PERFORM pg_temp.log_step(p_msg, n);
    RETURN n;
END
$f$;

DO $do$ BEGIN PERFORM pg_temp.log_step('SCRIPT START'); END $do$;

-- ------------------------------------------------------------------ 1. CONFIGURATION (only place to edit)
CREATE TEMP TABLE run_config (
    parent_schema         name    NOT NULL,  -- parent table schema
    parent_table          name    NOT NULL,  -- parent table
    id_column             name    NOT NULL,  -- unique, not-null key of the parent
    match_column          name    NOT NULL,  -- parent column held by non-FK child columns (part number)
    group_columns         text[]  NOT NULL,  -- columns defining the variety to preserve
    target_rows           bigint  NOT NULL,  -- parent rows to retain
    child_schemas         text[]  NOT NULL,  -- schemas scanned for name-pattern child columns
    part_column_regex     text    NOT NULL,  -- child column names that may reference the parent
    min_match_pct         numeric NOT NULL,  -- % of sampled non-null values that must exist in parent.match_column
    candidate_sample_rows bigint  NOT NULL,  -- max rows sampled per candidate column
    exclude_tables        text[]  NOT NULL,  -- 'schema.table' ignored in discovery
    extra_refs            text[]  NOT NULL,  -- manual 'schema.table.column' additions
    rebuild_min_delete_pct numeric NOT NULL, -- table is REBUILT when at least this % of rows go
    disable_user_triggers boolean NOT NULL,  -- skip user triggers during the cleanup
    validate_children     boolean NOT NULL,  -- final re-scan of every child (safer, slower)
    work_mem              text    NOT NULL,
    lock_timeout          text    NOT NULL,
    statement_timeout     text    NOT NULL,
    parent_oid            oid
) ON COMMIT DROP;

INSERT INTO run_config (
    parent_schema, parent_table, id_column, match_column, group_columns, target_rows,
    child_schemas, part_column_regex, min_match_pct, candidate_sample_rows,
    exclude_tables, extra_refs, rebuild_min_delete_pct, disable_user_triggers,
    validate_children, work_mem, lock_timeout, statement_timeout
) VALUES (
    'public', 'part', 'id', 'code',
    ARRAY['pricing_admin_owner', 'product_bu', 'business_owner',
          'fin_business_code', 'fin_sub_business_code'],
    6000,
    ARRAY['public'],
    '(^|[_ ])part([_ ]?(number|no|num))?([_ ]code)?$|partno',
    1.0, 200000,
    ARRAY[]::text[],
    ARRAY['public.pvc_action.code'],
    25, true,
    true, '512MB', '10s', '0'
);

DO $do$
DECLARE
    cfg run_config;
    col text;
    n_total bigint; n_ids bigint; n_distinct bigint;
BEGIN
    UPDATE run_config
       SET parent_oid = to_regclass(format('%I.%I', parent_schema, parent_table))::oid;
    SELECT * INTO cfg FROM run_config;

    IF cfg.parent_oid IS NULL THEN
        RAISE EXCEPTION 'Parent table %.% does not exist', cfg.parent_schema, cfg.parent_table;
    END IF;
    IF cardinality(cfg.group_columns) = 0 OR cfg.target_rows <= 0 THEN
        RAISE EXCEPTION 'group_columns must not be empty and target_rows must be > 0';
    END IF;

    PERFORM set_config('lock_timeout', cfg.lock_timeout, true);
    PERFORM set_config('statement_timeout', cfg.statement_timeout, true);
    PERFORM set_config('work_mem', cfg.work_mem, true);

    FOREACH col IN ARRAY cfg.group_columns || ARRAY[cfg.id_column::text, cfg.match_column::text] LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_attribute
                       WHERE attrelid = cfg.parent_oid AND attname = col
                         AND attnum > 0 AND NOT attisdropped) THEN
            RAISE EXCEPTION 'Column % does not exist on %.%', col, cfg.parent_schema, cfg.parent_table;
        END IF;
    END LOOP;

    IF EXISTS (SELECT 1 FROM pg_constraint
               WHERE contype = 'f' AND confrelid = cfg.parent_oid AND cardinality(conkey) > 1) THEN
        RAISE EXCEPTION 'Composite foreign key to %.% found; only single-column FKs are supported',
            cfg.parent_schema, cfg.parent_table;
    END IF;
    PERFORM pg_temp.log_step('Config validated, work_mem/timeouts applied');

    EXECUTE format('SELECT COUNT(*), COUNT(%1$I), COUNT(DISTINCT %1$I) FROM %2$I.%3$I',
                   cfg.id_column, cfg.parent_schema, cfg.parent_table)
    INTO n_total, n_ids, n_distinct;
    IF n_ids <> n_total OR n_distinct <> n_total THEN
        RAISE EXCEPTION 'Parent id must be NOT NULL and unique: rows %, non-null %, distinct %',
            n_total, n_ids, n_distinct;
    END IF;
    PERFORM pg_temp.log_step(format('Parent baseline: %s rows, id unique and not null', n_total), n_total);
END
$do$;

-- ------------------------------------------------------------------ 2. DISCOVER CHILD REFERENCES
CREATE TEMP TABLE child_ref_map (
    child_schema name NOT NULL, child_table name NOT NULL, child_column name NOT NULL,
    parent_column name NOT NULL, source text NOT NULL, child_oid oid NOT NULL,
    PRIMARY KEY (child_oid, child_column)
) ON COMMIT DROP;

CREATE TEMP TABLE ref_candidates (
    child_schema name NOT NULL, child_table name NOT NULL, child_column name NOT NULL,
    child_oid oid NOT NULL, sampled_rows bigint, matching_rows bigint, match_pct numeric,
    decision text,
    PRIMARY KEY (child_oid, child_column)
) ON COMMIT DROP;

DO $do$
DECLARE
    cfg run_config;
    r record;
    v_rows bigint; v_match bigint; v_n bigint; v_pct numeric; v_decision text;
BEGIN
    SELECT * INTO cfg FROM run_config;

    PERFORM pg_temp.exec_logged('Discover FK references to parent', $q$
        INSERT INTO pg_temp.child_ref_map
            (child_schema, child_table, child_column, parent_column, source, child_oid)
        SELECT cn.nspname, cl.relname, ca.attname, pa.attname, 'FK', cl.oid
        FROM pg_temp.run_config cfg
        JOIN pg_constraint con ON con.contype = 'f' AND con.confrelid = cfg.parent_oid
        JOIN pg_class cl ON cl.oid = con.conrelid AND cl.relkind IN ('r', 'p')
                        AND NOT cl.relispartition AND cl.oid <> cfg.parent_oid
        JOIN pg_namespace cn ON cn.oid = cl.relnamespace
        JOIN pg_attribute ca ON ca.attrelid = con.conrelid AND ca.attnum = con.conkey[1]
        JOIN pg_attribute pa ON pa.attrelid = con.confrelid AND pa.attnum = con.confkey[1]
        WHERE cardinality(con.conkey) = 1
        ON CONFLICT DO NOTHING
    $q$);

    PERFORM pg_temp.exec_logged('Resolve extra_refs', $q$
        INSERT INTO pg_temp.child_ref_map
            (child_schema, child_table, child_column, parent_column, source, child_oid)
        SELECT n.nspname, c.relname, a.attname, cfg.match_column, 'EXTRA', c.oid
        FROM pg_temp.run_config cfg
        CROSS JOIN LATERAL unnest(cfg.extra_refs) e(ref)
        JOIN pg_namespace n ON n.nspname = split_part(e.ref, '.', 1)
        JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = split_part(e.ref, '.', 2)
                       AND c.relkind IN ('r', 'p')
        JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = split_part(e.ref, '.', 3)
                           AND a.attnum > 0 AND NOT a.attisdropped
        ON CONFLICT DO NOTHING
    $q$);
    SELECT COUNT(*) INTO v_n FROM child_ref_map WHERE source = 'EXTRA';
    IF v_n < cardinality(cfg.extra_refs) THEN
        RAISE NOTICE 'extra_refs: % of % entries added as EXTRA (others missing or already mapped as FK)',
            v_n, cardinality(cfg.extra_refs);
    END IF;

    PERFORM pg_temp.exec_logged('Find name-pattern candidate columns', $q$
        INSERT INTO pg_temp.ref_candidates (child_schema, child_table, child_column, child_oid)
        SELECT n.nspname, c.relname, a.attname, c.oid
        FROM pg_temp.run_config cfg
        JOIN pg_namespace n ON n.nspname = ANY (cfg.child_schemas)
        JOIN pg_class c ON c.relnamespace = n.oid AND c.relkind IN ('r', 'p')
                       AND NOT c.relispartition AND c.oid <> cfg.parent_oid
        JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
        WHERE a.attname ~* cfg.part_column_regex
          AND (n.nspname || '.' || c.relname) <> ALL (cfg.exclude_tables)
          AND NOT EXISTS (SELECT 1 FROM pg_temp.child_ref_map x
                          WHERE x.child_oid = c.oid AND x.child_column = a.attname)
    $q$);

    PERFORM pg_temp.exec_logged('Build parent_match_values', format(
        'CREATE TEMP TABLE parent_match_values ON COMMIT DROP AS
         SELECT DISTINCT p.%1$I::text AS v FROM %2$I.%3$I p WHERE p.%1$I IS NOT NULL',
        cfg.match_column, cfg.parent_schema, cfg.parent_table));
    PERFORM pg_temp.exec_logged('Index parent_match_values',
        'ALTER TABLE pg_temp.parent_match_values ADD PRIMARY KEY (v)');
    PERFORM pg_temp.exec_logged('ANALYZE parent_match_values', 'ANALYZE pg_temp.parent_match_values');

    -- Bounded sample per candidate: cost stays flat no matter how big the child table is.
    FOR r IN SELECT * FROM ref_candidates ORDER BY child_schema, child_table, child_column LOOP
        EXECUTE format(
            'SELECT COUNT(*), COUNT(m.v)
             FROM (SELECT c.%1$I::text AS v FROM %2$I.%3$I c WHERE c.%1$I IS NOT NULL LIMIT %4$s) s
             LEFT JOIN pg_temp.parent_match_values m ON m.v = s.v',
            r.child_column, r.child_schema, r.child_table, cfg.candidate_sample_rows)
        INTO v_rows, v_match;
        v_pct := CASE WHEN v_rows = 0 THEN NULL ELSE round(100.0 * v_match / v_rows, 2) END;
        v_decision := CASE
                        WHEN v_rows = 0 THEN 'EXCLUDED: no data'
                        WHEN v_pct < cfg.min_match_pct THEN 'EXCLUDED: values do not match parent'
                        ELSE 'REFERENCE'
                      END;
        UPDATE ref_candidates rc
           SET sampled_rows = v_rows, matching_rows = v_match, match_pct = v_pct, decision = v_decision
         WHERE rc.child_oid = r.child_oid AND rc.child_column = r.child_column;
        PERFORM pg_temp.log_step(format('Candidate %s.%s.%s | sampled %s | matching %s (%s%%) | %s',
            r.child_schema, r.child_table, r.child_column, v_rows, v_match,
            COALESCE(v_pct::text, 'n/a'), v_decision));
    END LOOP;

    PERFORM pg_temp.exec_logged('Add accepted candidates to child_ref_map', $q$
        INSERT INTO pg_temp.child_ref_map
            (child_schema, child_table, child_column, parent_column, source, child_oid)
        SELECT rc.child_schema, rc.child_table, rc.child_column, cfg.match_column, 'NAME_PATTERN', rc.child_oid
        FROM pg_temp.ref_candidates rc CROSS JOIN pg_temp.run_config cfg
        WHERE rc.decision = 'REFERENCE'
        ON CONFLICT DO NOTHING
    $q$);

    PERFORM pg_temp.log_step(format('Mapping resolved: %s child tables, %s reference columns',
        (SELECT COUNT(DISTINCT child_oid) FROM child_ref_map), (SELECT COUNT(*) FROM child_ref_map)));

    -- Informational warnings
    IF EXISTS (SELECT 1 FROM pg_trigger t WHERE NOT t.tgisinternal
               AND (t.tgrelid = cfg.parent_oid OR t.tgrelid IN (SELECT child_oid FROM child_ref_map))) THEN
        RAISE NOTICE 'NOTE: user triggers exist on affected tables (disable_user_triggers = %)', cfg.disable_user_triggers;
    END IF;
END
$do$;

-- ------------------------------------------------------------------ 3. LOCKS
DO $do$
DECLARE
    cfg run_config;
    m record;
BEGIN
    SELECT * INTO cfg FROM run_config;
    EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE', cfg.parent_schema, cfg.parent_table);
    PERFORM pg_temp.log_step(format('LOCK acquired on %s.%s', cfg.parent_schema, cfg.parent_table));
    FOR m IN SELECT DISTINCT child_schema, child_table FROM child_ref_map ORDER BY 1, 2 LOOP
        EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE', m.child_schema, m.child_table);
        PERFORM pg_temp.log_step(format('LOCK acquired on %s.%s', m.child_schema, m.child_table));
    END LOOP;
END
$do$;

-- ------------------------------------------------------------------ 4. SELECT ROWS TO KEEP / DELETE
DO $do$
DECLARE
    cfg run_config;
    grp_cols text; grp_notnull text; grp_json text;
    n bigint; group_count bigint; eligible_count bigint;
BEGIN
    SELECT * INTO cfg FROM run_config;

    SELECT string_agg(format('p.%I::text', c), ', ' ORDER BY ord),
           string_agg(format('p.%I IS NOT NULL', c), ' AND ' ORDER BY ord),
           string_agg(format('%L, p.%I::text', c, c), ', ' ORDER BY ord)
    INTO grp_cols, grp_notnull, grp_json
    FROM unnest(cfg.group_columns) WITH ORDINALITY u(c, ord);

    PERFORM pg_temp.exec_logged('Build eligible_parts (complete group values only)', format(
        'CREATE TEMP TABLE eligible_parts ON COMMIT DROP AS
         SELECT p.%1$I AS id,
                DENSE_RANK() OVER (ORDER BY %2$s) AS group_id,
                MD5(p.%1$I::text) AS stable_order,
                jsonb_build_object(%3$s) AS group_values
         FROM %4$I.%5$I p WHERE %6$s',
        cfg.id_column, grp_cols, grp_json, cfg.parent_schema, cfg.parent_table, grp_notnull));
    PERFORM pg_temp.exec_logged('Index eligible_parts',
        'CREATE UNIQUE INDEX eligible_parts_id_idx ON pg_temp.eligible_parts (id)');

    PERFORM pg_temp.exec_logged('Build original_groups',
        'CREATE TEMP TABLE original_groups ON COMMIT DROP AS
         SELECT group_id, (ARRAY_AGG(group_values))[1] AS group_values, COUNT(*)::bigint AS group_size
         FROM pg_temp.eligible_parts GROUP BY group_id');
    PERFORM pg_temp.exec_logged('Index original_groups',
        'ALTER TABLE pg_temp.original_groups ADD PRIMARY KEY (group_id)');

    SELECT COUNT(*), COALESCE(SUM(group_size), 0) INTO group_count, eligible_count FROM original_groups;
    IF group_count = 0 OR group_count > cfg.target_rows OR eligible_count < cfg.target_rows THEN
        RAISE EXCEPTION 'Sampling not feasible: groups %, eligible rows %, target %',
            group_count, eligible_count, cfg.target_rows;
    END IF;
    PERFORM pg_temp.log_step(format('Feasibility OK: %s groups, %s eligible rows, target %s',
        group_count, eligible_count, cfg.target_rows));

    PERFORM pg_temp.exec_logged('Build group_allocation (1 per group + proportional remainder)', $q$
        CREATE TEMP TABLE group_allocation ON COMMIT DROP AS
        WITH cfg AS (SELECT target_rows FROM pg_temp.run_config),
        totals AS (
            SELECT COUNT(*)::bigint AS group_count, SUM(group_size)::bigint AS eligible_count
            FROM pg_temp.original_groups
        ),
        exact_slots AS (
            SELECT g.group_id, g.group_size,
                   1::numeric + CASE WHEN t.eligible_count = t.group_count THEN 0
                       ELSE (cfg.target_rows - t.group_count)::numeric * (g.group_size - 1)::numeric
                            / (t.eligible_count - t.group_count)::numeric END AS exact_keep
            FROM pg_temp.original_groups g CROSS JOIN totals t CROSS JOIN cfg
        ),
        floored AS (
            SELECT *, FLOOR(exact_keep)::bigint AS base_keep, exact_keep - FLOOR(exact_keep) AS remainder
            FROM exact_slots
        ),
        ranked AS (
            SELECT *, SUM(base_keep) OVER () AS base_total,
                   ROW_NUMBER() OVER (ORDER BY remainder DESC, group_size DESC, group_id) AS remainder_rank
            FROM floored
        )
        SELECT group_id, group_size,
               base_keep + CASE WHEN remainder_rank <= (SELECT target_rows FROM pg_temp.run_config) - base_total
                                THEN 1 ELSE 0 END AS keep_count
        FROM ranked
    $q$);
    PERFORM pg_temp.exec_logged('Index group_allocation',
        'ALTER TABLE pg_temp.group_allocation ADD PRIMARY KEY (group_id)');

    PERFORM pg_temp.exec_logged('Build keep_part_ids (deterministic MD5 pick inside each quota)',
        'CREATE TEMP TABLE keep_part_ids ON COMMIT DROP AS
         SELECT r.id, r.group_id
         FROM (SELECT e.id, e.group_id,
                      ROW_NUMBER() OVER (PARTITION BY e.group_id ORDER BY e.stable_order, e.id) AS rk
               FROM pg_temp.eligible_parts e) r
         JOIN pg_temp.group_allocation a USING (group_id)
         WHERE r.rk <= a.keep_count');
    PERFORM pg_temp.exec_logged('Index keep_part_ids', 'ALTER TABLE pg_temp.keep_part_ids ADD PRIMARY KEY (id)');

    SELECT COUNT(*) INTO n FROM keep_part_ids;
    IF n <> cfg.target_rows THEN
        RAISE EXCEPTION 'Selection produced % rows, target is %', n, cfg.target_rows;
    END IF;

    PERFORM pg_temp.exec_logged('Build delete_part_ids', format(
        'CREATE TEMP TABLE delete_part_ids ON COMMIT DROP AS
         SELECT p.%1$I AS id FROM %2$I.%3$I p
         WHERE NOT EXISTS (SELECT 1 FROM pg_temp.keep_part_ids k WHERE k.id = p.%1$I)',
        cfg.id_column, cfg.parent_schema, cfg.parent_table));
    PERFORM pg_temp.exec_logged('Index delete_part_ids', 'ALTER TABLE pg_temp.delete_part_ids ADD PRIMARY KEY (id)');
END
$do$;

CREATE TEMP TABLE keep_values (
    parent_column name NOT NULL, parent_value text NOT NULL,
    PRIMARY KEY (parent_column, parent_value)
) ON COMMIT DROP;

DO $do$
DECLARE
    cfg run_config;
    col name;
    n bigint;
BEGIN
    SELECT * INTO cfg FROM run_config;
    FOR col IN SELECT DISTINCT parent_column FROM child_ref_map ORDER BY 1 LOOP
        PERFORM pg_temp.exec_logged(format('keep_values for %s.%s', cfg.parent_table, col), format(
            'INSERT INTO pg_temp.keep_values
             SELECT %L::name, p.%I::text FROM %I.%I p
             JOIN pg_temp.keep_part_ids k ON k.id = p.%I
             WHERE p.%I IS NOT NULL GROUP BY p.%I::text',
            col, col, cfg.parent_schema, cfg.parent_table, cfg.id_column, col, col));

        EXECUTE format(
            'SELECT COUNT(*) FROM %I.%I p
             JOIN pg_temp.delete_part_ids d ON d.id = p.%I
             JOIN pg_temp.keep_values kv ON kv.parent_column = %L::name AND kv.parent_value = p.%I::text',
            cfg.parent_schema, cfg.parent_table, cfg.id_column, col, col)
        INTO n;
        IF n > 0 THEN
            RAISE EXCEPTION 'Parent column % has % deleted rows sharing a value with a retained row; child mapping would be ambiguous', col, n;
        END IF;
        PERFORM pg_temp.log_step(format('Ambiguity check passed for %s.%s', cfg.parent_table, col));
    END LOOP;
    PERFORM pg_temp.exec_logged('ANALYZE keep_values', 'ANALYZE pg_temp.keep_values');
END
$do$;

-- ------------------------------------------------------------------ 5. SQL BUILDERS
-- from_sql     : FROM child c LEFT JOIN keep_values k1 ... (one hash join per reference column)
-- violate_sql  : TRUE for a child row that must go (any non-NULL reference not retained)
-- notexists_sql: same rule without joins (only used for partitioned tables)
CREATE FUNCTION pg_temp.child_sql(p_schema name, p_table name,
                                  OUT from_sql text, OUT violate_sql text, OUT notexists_sql text)
LANGUAGE plpgsql AS $f$
BEGIN
    SELECT format('%I.%I c', p_schema, p_table) || ' ' ||
           COALESCE(string_agg(format(
               'LEFT JOIN pg_temp.keep_values k%1$s ON k%1$s.parent_column = %2$L::name AND k%1$s.parent_value = c.%3$I::text',
               i, parent_column, child_column), ' ' ORDER BY i), ''),
           string_agg(format('(c.%1$I IS NOT NULL AND k%2$s.parent_value IS NULL)', child_column, i), ' OR ' ORDER BY i),
           string_agg(format(
               '(c.%1$I IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_temp.keep_values x WHERE x.parent_column = %2$L::name AND x.parent_value = c.%1$I::text))',
               child_column, parent_column), ' OR ' ORDER BY i)
    INTO from_sql, violate_sql, notexists_sql
    FROM (SELECT child_column, parent_column,
                 ROW_NUMBER() OVER (ORDER BY child_column) AS i
          FROM pg_temp.child_ref_map
          WHERE child_schema = p_schema AND child_table = p_table) x;
END
$f$;

-- Insertable (non-generated) columns of a table, optional prefix such as 'c.'
CREATE FUNCTION pg_temp.col_list(p_oid oid, p_prefix text DEFAULT '')
RETURNS text LANGUAGE sql AS $f$
    SELECT string_agg(p_prefix || quote_ident(attname), ', ' ORDER BY attnum)
    FROM pg_attribute
    WHERE attrelid = p_oid AND attnum > 0 AND NOT attisdropped AND attgenerated = ''
$f$;

-- ------------------------------------------------------------------ 6. ANALYSE: one scan per child
CREATE TEMP TABLE work_plan (
    seq               int GENERATED ALWAYS AS IDENTITY,
    tbl_oid           oid PRIMARY KEY,
    schema_name       name NOT NULL,
    table_name        name NOT NULL,
    is_parent         boolean NOT NULL,
    relkind           "char" NOT NULL,
    total_rows        bigint,
    rows_to_delete    bigint,
    method            text,
    blocked           boolean NOT NULL DEFAULT false,
    has_user_triggers boolean NOT NULL DEFAULT false,
    rb_table          text,
    kept_rows         bigint
) ON COMMIT DROP;

DO $do$
DECLARE
    cfg run_config;
    m record;
    q record;
    v_total bigint; v_del bigint; n_children int; i int := 0;
BEGIN
    SELECT * INTO cfg FROM run_config;

    -- parent first (so it is first in TRUNCATE / reload lists)
    EXECUTE format('SELECT COUNT(*) FROM %I.%I', cfg.parent_schema, cfg.parent_table) INTO v_total;
    SELECT COUNT(*) INTO v_del FROM delete_part_ids;
    INSERT INTO work_plan (tbl_oid, schema_name, table_name, is_parent, relkind, total_rows, rows_to_delete)
    SELECT cfg.parent_oid, cfg.parent_schema, cfg.parent_table, true, c.relkind, v_total, v_del
    FROM pg_class c WHERE c.oid = cfg.parent_oid;
    PERFORM pg_temp.log_step(format('Plan parent %s.%s | total %s | to delete %s',
        cfg.parent_schema, cfg.parent_table, v_total, v_del), v_total);

    SELECT COUNT(DISTINCT child_oid) INTO n_children FROM child_ref_map;
    FOR m IN SELECT DISTINCT s.child_schema, s.child_table, s.child_oid, c.relkind
             FROM child_ref_map s JOIN pg_class c ON c.oid = s.child_oid
             ORDER BY s.child_schema, s.child_table LOOP
        i := i + 1;
        SELECT * INTO q FROM pg_temp.child_sql(m.child_schema, m.child_table);
        EXECUTE format('SELECT COUNT(*), COUNT(*) FILTER (WHERE %s) FROM %s', q.violate_sql, q.from_sql)
        INTO v_total, v_del;
        INSERT INTO work_plan (tbl_oid, schema_name, table_name, is_parent, relkind, total_rows, rows_to_delete)
        VALUES (m.child_oid, m.child_schema, m.child_table, false, m.relkind, v_total, v_del);
        PERFORM pg_temp.log_step(format('Analysed child %s/%s %s.%s | total %s | to delete %s (%s%%)',
            i, n_children, m.child_schema, m.child_table, v_total, v_del,
            COALESCE(round(100.0 * v_del / NULLIF(v_total, 0), 1)::text, '0')), v_total);
    END LOOP;
END
$do$;

-- ------------------------------------------------------------------ 7. CHOOSE METHOD PER TABLE
DO $do$
DECLARE
    cfg run_config;
    n_add bigint; n_drop bigint; r record;
BEGIN
    SELECT * INTO cfg FROM run_config;

    UPDATE work_plan w SET
        has_user_triggers = EXISTS (SELECT 1 FROM pg_trigger t WHERE t.tgrelid = w.tbl_oid AND NOT t.tgisinternal),
        method = CASE
            WHEN rows_to_delete = 0 THEN 'SKIP'
            WHEN relkind = 'r' AND 100.0 * rows_to_delete / NULLIF(total_rows, 0) >= cfg.rebuild_min_delete_pct
                THEN 'REBUILD'
            ELSE 'DELETE' END;

    -- A table can only be TRUNCATEd together with every table that has an FK to it.
    LOOP
        -- pull FK-referencing mapped tables into the rebuild set
        UPDATE work_plan w SET method = 'REBUILD'
        WHERE w.method <> 'REBUILD' AND NOT w.blocked AND w.relkind = 'r'
          AND EXISTS (SELECT 1 FROM pg_constraint con
                      JOIN work_plan rb ON rb.tbl_oid = con.confrelid AND rb.method = 'REBUILD'
                      WHERE con.contype = 'f' AND con.conrelid = w.tbl_oid AND con.confrelid <> con.conrelid);
        GET DIAGNOSTICS n_add = ROW_COUNT;

        -- a rebuild table referenced by anything that is not itself rebuilt cannot be truncated
        UPDATE work_plan w SET method = CASE WHEN rows_to_delete = 0 THEN 'SKIP' ELSE 'DELETE' END, blocked = true
        WHERE w.method = 'REBUILD'
          AND EXISTS (SELECT 1 FROM pg_constraint con
                      WHERE con.contype = 'f' AND con.confrelid = w.tbl_oid AND con.conrelid <> w.tbl_oid
                        AND NOT EXISTS (SELECT 1 FROM work_plan x
                                        WHERE x.tbl_oid = con.conrelid AND x.method = 'REBUILD'));
        GET DIAGNOSTICS n_drop = ROW_COUNT;
        EXIT WHEN n_add = 0 AND n_drop = 0;
    END LOOP;

    FOR r IN SELECT method, COUNT(*) AS c, SUM(rows_to_delete) AS del, SUM(total_rows) AS tot
             FROM work_plan GROUP BY method ORDER BY method LOOP
        RAISE NOTICE 'PLAN %: % tables | rows total % | rows to delete %', r.method, r.c, r.tot, r.del;
    END LOOP;
    FOR r IN SELECT * FROM work_plan ORDER BY seq LOOP
        RAISE NOTICE 'PLAN % | %.% | total % | delete % | triggers %',
            rpad(r.method, 7), r.schema_name, r.table_name, r.total_rows, r.rows_to_delete, r.has_user_triggers;
    END LOOP;
    PERFORM pg_temp.log_step('Method chosen per table (REBUILD / DELETE / SKIP)');
END
$do$;

-- ------------------------------------------------------------------ 8. STASH ROWS TO KEEP (REBUILD tables)
DO $do$
DECLARE
    cfg run_config;
    m record;
    q record;
    sql text;
    rb text;
    n bigint;
BEGIN
    SELECT * INTO cfg FROM run_config;
    FOR m IN SELECT * FROM work_plan WHERE method = 'REBUILD' ORDER BY seq LOOP
        rb := 'rb_' || m.seq;
        IF m.is_parent THEN
            sql := format('CREATE TEMP TABLE %I ON COMMIT DROP AS
                           SELECT %s FROM %I.%I c JOIN pg_temp.keep_part_ids k ON k.id = c.%I',
                          rb, pg_temp.col_list(m.tbl_oid, 'c.'), m.schema_name, m.table_name, cfg.id_column);
        ELSE
            SELECT * INTO q FROM pg_temp.child_sql(m.schema_name, m.table_name);
            sql := format('CREATE TEMP TABLE %I ON COMMIT DROP AS SELECT %s FROM %s WHERE NOT (%s)',
                          rb, pg_temp.col_list(m.tbl_oid, 'c.'), q.from_sql, q.violate_sql);
        END IF;
        n := pg_temp.exec_logged(format('STASH kept rows of %s.%s', m.schema_name, m.table_name), sql);
        UPDATE work_plan SET rb_table = rb, kept_rows = n WHERE tbl_oid = m.tbl_oid;
        IF n <> m.total_rows - m.rows_to_delete THEN
            RAISE EXCEPTION 'Stash count mismatch for %.%: stashed %, expected %',
                m.schema_name, m.table_name, n, m.total_rows - m.rows_to_delete;
        END IF;
    END LOOP;
END
$do$;

-- ------------------------------------------------------------------ 9. APPLY
DO $do$
DECLARE
    cfg run_config;
    m record;
    q record;
    sql text;
    n bigint;
    trunc_list text;
    loaded oid[] := ARRAY[]::oid[];
    remaining int;
    before_cnt int;
BEGIN
    SELECT * INTO cfg FROM run_config;

    -- 9a. triggers off (so nothing fires per row)
    IF cfg.disable_user_triggers THEN
        FOR m IN SELECT * FROM work_plan WHERE has_user_triggers AND method IN ('REBUILD', 'DELETE') ORDER BY seq LOOP
            EXECUTE format('ALTER TABLE %I.%I DISABLE TRIGGER USER', m.schema_name, m.table_name);
            PERFORM pg_temp.log_step(format('Triggers disabled on %s.%s', m.schema_name, m.table_name));
        END LOOP;
    END IF;

    -- 9b. DELETE-method children (parent handled last)
    FOR m IN SELECT * FROM work_plan WHERE method = 'DELETE' AND NOT is_parent ORDER BY seq LOOP
        SELECT * INTO q FROM pg_temp.child_sql(m.schema_name, m.table_name);
        IF m.relkind = 'p' THEN
            sql := format('DELETE FROM %I.%I c WHERE %s', m.schema_name, m.table_name, q.notexists_sql);
        ELSE
            sql := format('DELETE FROM %I.%I WHERE ctid = ANY (ARRAY(SELECT c.ctid FROM %s WHERE %s))',
                          m.schema_name, m.table_name, q.from_sql, q.violate_sql);
        END IF;
        n := pg_temp.exec_logged(format('DELETE rows from %s.%s', m.schema_name, m.table_name), sql);
        IF n <> m.rows_to_delete THEN
            RAISE EXCEPTION 'Delete count mismatch for %.%: deleted %, expected %',
                m.schema_name, m.table_name, n, m.rows_to_delete;
        END IF;
    END LOOP;

    -- 9c. REBUILD: one TRUNCATE for the whole FK-linked set, then reload parents first
    SELECT string_agg(format('%I.%I', schema_name, table_name), ', ' ORDER BY seq), COUNT(*)
    INTO trunc_list, remaining
    FROM work_plan WHERE method = 'REBUILD';

    IF trunc_list IS NOT NULL THEN
        PERFORM pg_temp.exec_logged(format('TRUNCATE %s table(s)', remaining), 'TRUNCATE TABLE ' || trunc_list);

        WHILE remaining > 0 LOOP
            before_cnt := remaining;
            FOR m IN
                SELECT w.* FROM work_plan w
                WHERE w.method = 'REBUILD' AND NOT (w.tbl_oid = ANY (loaded))
                  AND NOT EXISTS (SELECT 1 FROM pg_constraint con
                                  JOIN work_plan r ON r.tbl_oid = con.confrelid AND r.method = 'REBUILD'
                                  WHERE con.contype = 'f' AND con.conrelid = w.tbl_oid
                                    AND con.confrelid <> w.tbl_oid
                                    AND NOT (con.confrelid = ANY (loaded)))
                ORDER BY w.seq
            LOOP
                n := pg_temp.exec_logged(format('RELOAD %s.%s', m.schema_name, m.table_name), format(
                    'INSERT INTO %I.%I (%s) OVERRIDING SYSTEM VALUE SELECT %s FROM pg_temp.%I',
                    m.schema_name, m.table_name, pg_temp.col_list(m.tbl_oid),
                    pg_temp.col_list(m.tbl_oid), m.rb_table));
                IF n <> m.kept_rows THEN
                    RAISE EXCEPTION 'Reload count mismatch for %.%: inserted %, expected %',
                        m.schema_name, m.table_name, n, m.kept_rows;
                END IF;
                loaded := loaded || m.tbl_oid;
                remaining := remaining - 1;
            END LOOP;
            IF remaining = before_cnt THEN
                RAISE EXCEPTION 'Cannot order table reload (circular FK dependency among rebuilt tables)';
            END IF;
        END LOOP;
    END IF;

    -- 9d. parent via DELETE only if it could not be rebuilt
    FOR m IN SELECT * FROM work_plan WHERE method = 'DELETE' AND is_parent LOOP
        n := pg_temp.exec_logged(format('DELETE rows from parent %s.%s', m.schema_name, m.table_name), format(
            'DELETE FROM %I.%I p USING pg_temp.delete_part_ids d WHERE p.%I = d.id',
            m.schema_name, m.table_name, cfg.id_column));
        IF n <> m.rows_to_delete THEN
            RAISE EXCEPTION 'Parent delete mismatch: deleted %, expected %', n, m.rows_to_delete;
        END IF;
    END LOOP;

    -- 9e. triggers back on
    IF cfg.disable_user_triggers THEN
        FOR m IN SELECT * FROM work_plan WHERE has_user_triggers AND method IN ('REBUILD', 'DELETE') ORDER BY seq LOOP
            EXECUTE format('ALTER TABLE %I.%I ENABLE TRIGGER USER', m.schema_name, m.table_name);
            PERFORM pg_temp.log_step(format('Triggers re-enabled on %s.%s', m.schema_name, m.table_name));
        END LOOP;
    END IF;

    -- 9f. fresh planner statistics for everything touched
    FOR m IN SELECT * FROM work_plan WHERE method IN ('REBUILD', 'DELETE') ORDER BY seq LOOP
        EXECUTE format('ANALYZE %I.%I', m.schema_name, m.table_name);
        PERFORM pg_temp.log_step(format('ANALYZE %s.%s', m.schema_name, m.table_name));
    END LOOP;
END
$do$;

-- ------------------------------------------------------------------ 10. VALIDATE BEFORE COMMIT
DO $do$
DECLARE
    cfg run_config;
    m record;
    q record;
    n bigint;
BEGIN
    SELECT * INTO cfg FROM run_config;

    FOR m IN SELECT * FROM work_plan WHERE method <> 'SKIP' ORDER BY seq LOOP
        EXECUTE format('SELECT COUNT(*) FROM %I.%I', m.schema_name, m.table_name) INTO n;
        IF n <> m.total_rows - m.rows_to_delete THEN
            RAISE EXCEPTION 'Final count for %.% is %, expected %',
                m.schema_name, m.table_name, n, m.total_rows - m.rows_to_delete;
        END IF;
    END LOOP;
    EXECUTE format('SELECT COUNT(*) FROM %I.%I', cfg.parent_schema, cfg.parent_table) INTO n;
    IF n <> cfg.target_rows THEN
        RAISE EXCEPTION 'Final parent count is %, expected %', n, cfg.target_rows;
    END IF;

    EXECUTE format(
        'SELECT COUNT(*) FROM pg_temp.original_groups g
         WHERE NOT EXISTS (SELECT 1 FROM pg_temp.keep_part_ids k
                           JOIN %I.%I p ON p.%I = k.id WHERE k.group_id = g.group_id)',
        cfg.parent_schema, cfg.parent_table, cfg.id_column) INTO n;
    IF n <> 0 THEN
        RAISE EXCEPTION 'Post-run: % groups have no retained row', n;
    END IF;
    PERFORM pg_temp.log_step('Validated final row counts and group coverage');

    IF cfg.validate_children THEN
        FOR m IN SELECT * FROM work_plan WHERE NOT is_parent ORDER BY seq LOOP
            SELECT * INTO q FROM pg_temp.child_sql(m.schema_name, m.table_name);
            EXECUTE format('SELECT COUNT(*) FROM %s WHERE %s', q.from_sql, q.violate_sql) INTO n;
            IF n <> 0 THEN
                RAISE EXCEPTION 'Post-run: %.% still has % non-retained references',
                    m.schema_name, m.table_name, n;
            END IF;
            PERFORM pg_temp.log_step(format('Validated %s.%s has no leftover references', m.schema_name, m.table_name));
        END LOOP;
    END IF;
END
$do$;

-- ------------------------------------------------------------------ 11. REPORTS
DO $do$
DECLARE
    r record;
BEGIN
    FOR r IN SELECT step_no, step, duration, rows_affected FROM step_log
             ORDER BY duration DESC LIMIT 15 LOOP
        RAISE NOTICE 'SLOWEST | % | #% | %', to_char(r.duration, 'HH24:MI:SS.MS'), lpad(r.step_no::text, 3, '0'), r.step;
    END LOOP;
    FOR r IN SELECT schema_name, table_name, total_rows, rows_to_delete FROM work_plan
             WHERE method = 'DELETE' ORDER BY rows_to_delete DESC LOOP
        RAISE NOTICE 'RUN AFTER COMMIT: VACUUM (ANALYZE) %.%;   -- % rows deleted (REBUILD tables need no vacuum)',
            quote_ident(r.schema_name), quote_ident(r.table_name), r.rows_to_delete;
    END LOOP;
    PERFORM pg_temp.log_step('SCRIPT END - committing');
END
$do$;

-- Retention per group (last result grid shows the slowest steps; scroll Messages for the rest)
SELECT w.seq, w.schema_name, w.table_name, w.method, w.total_rows, w.rows_to_delete, w.kept_rows, w.has_user_triggers
FROM work_plan w ORDER BY w.seq;

SELECT step_no, step, duration, rows_affected FROM step_log ORDER BY duration DESC;

COMMIT;
