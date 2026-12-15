-- =====================================================================================
-- PART DATA REDUCTION - FAST VERSION (set-based, no row-by-row deletes where avoidable)
-- =====================================================================================
-- Requires PostgreSQL 12+. Edit the run_config INSERT in section 1 and child mapping in section 2.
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
--   5. Child columns come from the explicit workbook mapping in section 2.
--      Non-FK child tables: ONLY the column named part_number (also "Part_Number" /
--      "Part Number") is used, and it is compared with part.code. All other non-FK
--      columns are ignored. Rows whose part_number is not a retained part code
--      (deleted parent or dangling value) are removed.
--      FK columns take the referenced parent column from the actual FK metadata (part.id).
--      Views are mapped to their base tables and are not modified directly. Workbook tables
--      absent from public are reported and skipped; missing columns on present tables abort.
--   6. Temp lookup tables are ANALYZEd and work_mem is raised.
--   Timed SQL steps print start/completion timestamps, duration and rows; the slowest steps
--   are listed at the end with start and finish timestamps.
--
-- Rows kept in the parent: proportional quota per combination of group_columns (at least 1
-- per complete combination), chosen deterministically by MD5(id). Rows with NULL in any
-- group column are not eligible. A child row is removed when ANY of its mapped non-NULL
-- references points to a parent value that is not retained (deleted parent or orphan value).
--
-- Single transaction: any error rolls everything back. Last statement is COMMIT.
-- =====================================================================================

BEGIN;

-- ------------------------------------------------------------------ 0. TIMING TOOLS
CREATE TEMP TABLE step_clock (t0 timestamptz NOT NULL, tprev timestamptz NOT NULL, n int NOT NULL) ON COMMIT DROP;
INSERT INTO step_clock VALUES (clock_timestamp(), clock_timestamp(), 0);

CREATE TEMP TABLE step_log (
    step_no int, started_at timestamptz, finished_at timestamptz,
    step text, duration interval, row_count bigint
) ON COMMIT DROP;

CREATE FUNCTION pg_temp.start_step(p_msg text)
RETURNS timestamptz LANGUAGE plpgsql AS $f$
DECLARE
    v_started_at timestamptz := clock_timestamp();
    v_step_no int;
BEGIN
    SELECT n + 1 INTO v_step_no FROM pg_temp.step_clock;
    RAISE NOTICE '[START] step % | % | at %',
        lpad(v_step_no::text, 3, '0'), p_msg,
        to_char(v_started_at, 'YYYY-MM-DD HH24:MI:SS.MS TZ');
    RETURN v_started_at;
END
$f$;

CREATE FUNCTION pg_temp.log_step(
    p_msg text, p_rows bigint DEFAULT NULL, p_started_at timestamptz DEFAULT NULL
)
RETURNS void LANGUAGE plpgsql AS $f$
DECLARE
    v_t0 timestamptz; v_prev timestamptz; v_n int;
    v_started_at timestamptz; v_now timestamptz := clock_timestamp();
BEGIN
    SELECT t0, tprev, n INTO v_t0, v_prev, v_n FROM pg_temp.step_clock;
    v_started_at := COALESCE(p_started_at, v_prev);
    UPDATE pg_temp.step_clock SET tprev = v_now, n = n + 1;
    INSERT INTO pg_temp.step_log
        VALUES (v_n + 1, v_started_at, v_now, p_msg, v_now - v_started_at, p_rows);
    RAISE NOTICE '[DONE] step % | % | started % | finished % | duration % | total elapsed % | row count %',
        lpad((v_n + 1)::text, 3, '0'), p_msg,
        to_char(v_started_at, 'YYYY-MM-DD HH24:MI:SS.MS TZ'),
        to_char(v_now, 'YYYY-MM-DD HH24:MI:SS.MS TZ'),
        to_char(v_now - v_started_at, 'HH24:MI:SS.MS'),
        to_char(v_now - v_t0, 'HH24:MI:SS.MS'),
        COALESCE(p_rows::text, 'n/a');
END
$f$;

CREATE FUNCTION pg_temp.exec_logged(p_msg text, p_sql text)
RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE
    n bigint;
    v_started_at timestamptz;
BEGIN
    v_started_at := pg_temp.start_step(p_msg);
    EXECUTE p_sql;
    GET DIAGNOSTICS n = ROW_COUNT;
    PERFORM pg_temp.log_step(p_msg, n, v_started_at);
    RETURN n;
END
$f$;

DO $do$
DECLARE
    v_started_at timestamptz;
BEGIN
    v_started_at := pg_temp.start_step('Initialize cleanup run');
    PERFORM pg_temp.log_step('Cleanup run initialized', NULL, v_started_at);
END
$do$;

-- ------------------------------------------------------------------ 1. CONFIGURATION (only place to edit)
-- Test with 6,000 retained rows; change target_rows to 60,000 for production.
CREATE TEMP TABLE run_config (
    parent_schema         name    NOT NULL,  -- parent table schema
    parent_table          name    NOT NULL,  -- parent table
    id_column             name    NOT NULL,  -- unique, not-null key of the parent
    match_column          name    NOT NULL,  -- parent column for child columns named part_number
    group_columns         text[]  NOT NULL,  -- columns defining the variety to preserve
    target_rows           bigint  NOT NULL,  -- parent rows to retain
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
    rebuild_min_delete_pct, disable_user_triggers,
    validate_children, work_mem, lock_timeout, statement_timeout
) VALUES (
    'public', 'part', 'id', 'code',
    ARRAY['pricing_admin_owner', 'product_bu', 'business_owner',
          'fin_business_code', 'fin_sub_business_code'],
    6000,
    25, true,
    true, '512MB', '10s', '0'
);

DO $do$
DECLARE
    cfg run_config;
    col text;
    n_total bigint; n_ids bigint; n_distinct bigint;
    v_started_at timestamptz;
BEGIN
    v_started_at := pg_temp.start_step('Validate run configuration');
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
    PERFORM pg_temp.log_step('Configuration valid; session settings applied', NULL, v_started_at);

    v_started_at := pg_temp.start_step('Parent baseline row/id count');
    EXECUTE format('SELECT COUNT(*), COUNT(%1$I), COUNT(DISTINCT %1$I) FROM %2$I.%3$I',
                   cfg.id_column, cfg.parent_schema, cfg.parent_table)
    INTO n_total, n_ids, n_distinct;
    IF n_ids <> n_total OR n_distinct <> n_total THEN
        RAISE EXCEPTION 'Parent id must be NOT NULL and unique: rows %, non-null %, distinct %',
            n_total, n_ids, n_distinct;
    END IF;
    PERFORM pg_temp.log_step(
        format('Parent baseline: %s rows, id unique and not null', n_total), n_total, v_started_at);
END
$do$;

-- ------------------------------------------------------------------ 2. MAP CHILD REFERENCES
CREATE TEMP TABLE child_ref_map (
    child_schema name NOT NULL, child_table name NOT NULL, child_column name NOT NULL,
    parent_column name NOT NULL, source text NOT NULL, child_oid oid NOT NULL,
    PRIMARY KEY (child_oid, child_column)
) ON COMMIT DROP;

CREATE TEMP TABLE workbook_ref_map (
    child_schema name NOT NULL,
    child_table name NOT NULL,
    child_column name NOT NULL,
    link_type text NOT NULL CHECK (link_type IN ('FK', 'NON_FK')),
    child_oid oid,
    parent_column name,          -- NON_FK: 'code' for part_number columns, NULL = column ignored
    PRIMARY KEY (child_schema, child_table, child_column)
) ON COMMIT DROP;

CREATE TEMP TABLE workbook_view_ref_map (
    view_schema name NOT NULL,
    view_table name NOT NULL,
    view_column name NOT NULL,
    source_schema name NOT NULL,
    source_table name NOT NULL,
    source_column name NOT NULL,
    PRIMARY KEY (view_schema, view_table, view_column)
) ON COMMIT DROP;

INSERT INTO workbook_view_ref_map VALUES
    ('public', 'local_part_pricing_mds', 'part_number',
     'public', 'local_part_pricing', 'part_number'),
    ('public', 'local_part_pricing_mds', 'short_part_number',
     'public', 'local_part_pricing', 'short_part_number'),
    ('public', 'nrp_rpt_quotes_impact_analysis', 'part_number',
     'public', 'nrp_quotes_impact_helper', 'part_number');

-- Explicit mapping transcribed from Part_Parent_Child_Tables (3).xlsx.
-- FK columns are verified against PostgreSQL constraints (they reference part.id).
-- NON_FK columns: only part_number is used (-> part.code); other columns are ignored.
INSERT INTO workbook_ref_map (child_schema, child_table, child_column, link_type)
SELECT 'public', m.child_table, c.child_column, m.link_type
FROM (VALUES
    ('base_price', ARRAY['part_number']::text[], 'FK'),
    ('channel_pricing', ARRAY['part_number']::text[], 'FK'),
    ('quote_detail', ARRAY['part_number']::text[], 'FK'),
    ('local_part_xref', ARRAY['global_part', 'local_part']::text[], 'FK'),
    ('part_oem', ARRAY['part_number', 'cross_reference_part']::text[], 'FK'),
    ('p_base_file_multiplier_part_xref', ARRAY['part_number', 'target_part_number']::text[], 'FK'),
    ('s_clear_published_price', ARRAY['part_number']::text[], 'FK'),
    ('xdn_pricing_additions', ARRAY['part_number']::text[], 'FK'),
    ('dn_pricing', ARRAY['part_number', 'previous_part_number']::text[], 'NON_FK'),
    ('local_part_pricing', ARRAY['part_number', 'short_part_number']::text[], 'NON_FK'),
    ('price_list_detail', ARRAY['part_number', 'short_part_number']::text[], 'NON_FK'),
    ('price_list_release', ARRAY['part_number', 'short_part_number']::text[], 'NON_FK'),
    ('p_pricing_action_detail', ARRAY['part_number']::text[], 'NON_FK'),
    ('p_pvc_action_detail', ARRAY['part_number']::text[], 'NON_FK'),
    ('pvc_action', ARRAY['code']::text[], 'NON_FK'),
    ('product_planning', ARRAY['current_part_number', 'previous_part_number', 'future_part_number',
                               'oem_part_number', 'c_part_number', 'd_part_number']::text[], 'NON_FK'),
    ('recon_product_action', ARRAY['new_part_number', 'rx_part_number', 'nx_part_number',
                                   'hx_part_number']::text[], 'NON_FK'),
    ('india_part_release', ARRAY['part_number', 'short_part_number', 'core_part_number']::text[], 'NON_FK'),
    ('s_goms_customer_part_xref', ARRAY['part_number', 'customer_part_number']::text[], 'NON_FK'),
    ('part_price_list_end_date', ARRAY['short_part_number']::text[], 'NON_FK'),
    ('xuptime_parts', ARRAY['part_number', 'previous_part_number', 'current_part_number',
                            'future_part_number']::text[], 'NON_FK'),
    ('xkit_components', ARRAY['parent_part_number', 'component_part_number']::text[], 'NON_FK'),
    ('xcore_xref', ARRAY['recon_part_number', 'core_part_number']::text[], 'NON_FK'),
    ('xpart_upload', ARRAY['part_number']::text[], 'NON_FK'),
    ('xbrazil_cust_xref', ARRAY['short_part_number', 'customer_part_number']::text[], 'NON_FK'),
    ('xcompetitive_data', ARRAY['cmi_part_number', 'competitor_part_number']::text[], 'NON_FK'),
    ('ces_dn_pricing', ARRAY['part_number', 'ces_part_number']::text[], 'NON_FK'),
    ('ces_pricing_history_leaf', ARRAY['part_number', 'ces_part_number']::text[], 'NON_FK'),
    ('ces_ebupart_xref_leaf', ARRAY['part_number', 'ces_part_number']::text[], 'NON_FK'),
    ('ces_tp_new_parts', ARRAY['part_number', 'ces_part_number']::text[], 'NON_FK'),
    ('inbound_stock_nrp_msbi_sales_volume', ARRAY['current_part_number']::text[], 'NON_FK'),
    ('dim_ctt_impact_quote', ARRAY['part_number_code']::text[], 'NON_FK'),
    ('pas_base_data_all_region', ARRAY['part_number', 'current_part_number']::text[], 'NON_FK'),
    ('pas_base_data_all_region_prf', ARRAY['part_number', 'current_part_number']::text[], 'NON_FK'),
    ('nrp_msbi_partmaster', ARRAY['part_number', 'current_part_number', 'future_part_number',
                                  'print_part_number']::text[], 'NON_FK'),
    ('nrp_msbi_part_all_configs', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_analytics_dn_pricing', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_analytics_dn_pricing_5_years_volume', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_analytics_dn_pricing_temp', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_analytics_quotes', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_quotes_impact_helper', ARRAY['part_number']::text[], 'NON_FK'),
    ('quotes_impact_helper', ARRAY['Part_Number']::text[], 'NON_FK'),
    ('nrp_rpt_quotes_impact_analysis', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_quotes_last_transaction_price', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_quotes_last_transaction_price_stg', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_factresultingcost', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_factresultingcost_local', ARRAY['part_number']::text[], 'NON_FK'),
    ('NRP_factResultingCost', ARRAY['Part Number']::text[], 'NON_FK'),
    ('dim_sales', ARRAY['part_number']::text[], 'NON_FK'),
    ('dim_sales_oem', ARRAY['part_number']::text[], 'NON_FK'),
    ('msbi_sales_oem_price', ARRAY['part_number']::text[], 'NON_FK'),
    ('local_part_pricing_mds', ARRAY['part_number', 'short_part_number']::text[], 'NON_FK'),
    ('mds_backup_base_price', ARRAY['part_number']::text[], 'NON_FK'),
    ('mds_backup_dn_pricing', ARRAY['part_number']::text[], 'NON_FK'),
    ('mds_backup_local_part_pricing', ARRAY['part_number']::text[], 'NON_FK'),
    ('pld_backup_mds', ARRAY['part_number', 'short_part_number']::text[], 'NON_FK'),
    ('temp_dn_pricing', ARRAY['part_number']::text[], 'NON_FK'),
    ('price_list_detail_staging', ARRAY['part_number', 'short_part_number']::text[], 'NON_FK'),
    ('xbrazil_cust_xref_temp', ARRAY['part_number']::text[], 'NON_FK'),
    ('part_temp', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_int_ob_pricelist', ARRAY['part']::text[], 'NON_FK'),
    ('nrp_int_ob_pricelist_archive', ARRAY['part']::text[], 'NON_FK'),
    ('nrp_int_ob_pricelist_error', ARRAY['part']::text[], 'NON_FK'),
    ('nrp_int_ob_ims_request_archive', ARRAY['part_number']::text[], 'NON_FK'),
    ('oracle_brazil_price_list_detail', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_brazil_parts', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_brazil_oracle_segmentation', ARRAY['part_number', 'long_part_number']::text[], 'NON_FK'),
    ('nrp_india_price_list', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_goms_sync_oem_update', ARRAY['part_number']::text[], 'NON_FK'),
    ('nrp_goms_customer_part_xref', ARRAY['customer_partno']::text[], 'NON_FK'),
    ('nrp_ebu_kit_components', ARRAY['parent_part_number', 'component_part_number']::text[], 'NON_FK'),
    ('cu_wc_ebom_kit_explosion', ARRAY['child_part_number']::text[], 'NON_FK'),
    ('cu_wc_mbom_kit_explosion', ARRAY['child_part_number']::text[], 'NON_FK'),
    ('cu_wc_history', ARRAY['part_number']::text[], 'NON_FK'),
    ('cu_wc_whereused_explosion_history', ARRAY['part_number', 'parent_part_number',
                                                 'child_part_number']::text[], 'NON_FK'),
    ('custom_commercial_exit', ARRAY['part_number', 'short_part_number']::text[], 'NON_FK'),
    ('custom_commercial_exit_2', ARRAY['part_number', 'short_part_number']::text[], 'NON_FK'),
    ('custom_palantir_part', ARRAY['part_number']::text[], 'NON_FK'),
    ('superseded_parts', ARRAY['part_number', 'previous_part_number']::text[], 'NON_FK')
) AS m(child_table, child_columns, link_type)
CROSS JOIN LATERAL unnest(m.child_columns) AS c(child_column);

DO $do$
DECLARE
    cfg run_config;
    r record;
    v_missing text;
    v_invalid_view_map text;
    v_started_at timestamptz;
    v_fk_count bigint;
    v_workbook_count bigint;
    v_skipped_tables bigint;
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

    SELECT string_agg(format('%I.%I.%I', w.child_schema, w.child_table, w.child_column), ', ' ORDER BY
                       w.child_schema, w.child_table, w.child_column)
      INTO v_missing
      FROM workbook_ref_map w
      JOIN pg_namespace n ON n.nspname = w.child_schema
      JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = w.child_table
     WHERE c.relkind = 'v'
       AND NOT EXISTS (SELECT 1 FROM workbook_view_ref_map v
                       WHERE v.view_schema = w.child_schema
                         AND v.view_table = w.child_table
                         AND v.view_column = w.child_column);
    IF v_missing IS NOT NULL THEN
        RAISE EXCEPTION 'Workbook maps view columns without a verified base-table mapping: %', v_missing;
    END IF;

    SELECT string_agg(format('%I.%I.%I -> %I.%I.%I',
                             v.view_schema, v.view_table, v.view_column,
                             v.source_schema, v.source_table, v.source_column), ', ' ORDER BY
                       v.view_schema, v.view_table, v.view_column)
      INTO v_invalid_view_map
      FROM workbook_view_ref_map v
      JOIN pg_namespace vn ON vn.nspname = v.view_schema
      JOIN pg_class vc ON vc.relnamespace = vn.oid AND vc.relname = v.view_table
      LEFT JOIN pg_attribute va ON va.attrelid = vc.oid AND va.attname = v.view_column
                              AND va.attnum > 0 AND NOT va.attisdropped
      LEFT JOIN pg_namespace sn ON sn.nspname = v.source_schema
      LEFT JOIN pg_class sc ON sc.relnamespace = sn.oid AND sc.relname = v.source_table
                            AND sc.relkind IN ('r', 'p') AND NOT sc.relispartition
      LEFT JOIN pg_attribute sa ON sa.attrelid = sc.oid AND sa.attname = v.source_column
                              AND sa.attnum > 0 AND NOT sa.attisdropped
     WHERE vc.relkind <> 'v' OR va.attnum IS NULL OR sc.oid IS NULL OR sa.attnum IS NULL
        OR NOT EXISTS (SELECT 1 FROM workbook_ref_map b
                       WHERE b.child_schema = v.source_schema
                         AND b.child_table = v.source_table
                         AND b.child_column = v.source_column
                         AND b.link_type = 'NON_FK');
    IF v_invalid_view_map IS NOT NULL THEN
        RAISE EXCEPTION 'View source mapping is invalid or its base reference is not mapped: %',
            v_invalid_view_map;
    END IF;

    FOR r IN
        SELECT v.view_schema, v.view_table, v.view_column,
               v.source_schema, v.source_table, v.source_column
        FROM workbook_view_ref_map v
        JOIN pg_namespace n ON n.nspname = v.view_schema
        JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = v.view_table
        WHERE c.relkind = 'v'
        ORDER BY v.view_schema, v.view_table, v.view_column
    LOOP
        RAISE NOTICE 'VIEW MAPPING | %.%.% is read from %.%.%; cleanup uses the base table',
            r.view_schema, r.view_table, r.view_column,
            r.source_schema, r.source_table, r.source_column;
    END LOOP;

    DELETE FROM workbook_ref_map w
    USING workbook_view_ref_map v, pg_namespace n, pg_class c
    WHERE w.child_schema = v.view_schema AND w.child_table = v.view_table
      AND w.child_column = v.view_column
      AND n.nspname = v.view_schema AND c.relnamespace = n.oid
      AND c.relname = v.view_table AND c.relkind = 'v';

    SELECT string_agg(format('%I.%I', w.child_schema, w.child_table), ', ' ORDER BY
                       w.child_schema, w.child_table)
      INTO v_missing
      FROM (SELECT DISTINCT child_schema, child_table FROM workbook_ref_map) w
      JOIN pg_namespace n ON n.nspname = w.child_schema
      JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = w.child_table
     WHERE c.relkind NOT IN ('r', 'p') OR c.relispartition;
    IF v_missing IS NOT NULL THEN
        RAISE EXCEPTION 'Workbook entries are not ordinary/partitioned tables in the configured schema: %',
            v_missing;
    END IF;

    SELECT COUNT(*) INTO v_skipped_tables
    FROM (
        SELECT DISTINCT w.child_schema, w.child_table
        FROM workbook_ref_map w
        WHERE NOT EXISTS (
            SELECT 1
            FROM pg_namespace n
            JOIN pg_class c ON c.relnamespace = n.oid
            WHERE n.nspname = w.child_schema AND c.relname = w.child_table
              AND c.relkind IN ('r', 'p') AND NOT c.relispartition
        )
    ) missing_tables;
    SELECT string_agg(format('%I.%I', w.child_schema, w.child_table), ', ' ORDER BY
                       w.child_schema, w.child_table)
      INTO v_missing
      FROM (SELECT DISTINCT child_schema, child_table FROM workbook_ref_map) w
     WHERE NOT EXISTS (
         SELECT 1
         FROM pg_namespace n
         JOIN pg_class c ON c.relnamespace = n.oid
         WHERE n.nspname = w.child_schema AND c.relname = w.child_table
           AND c.relkind IN ('r', 'p') AND NOT c.relispartition
     );
    IF v_missing IS NOT NULL THEN
        RAISE NOTICE 'MAPPING SKIPPED | these workbook tables are absent from the configured schema; no rows can be processed there: %',
            v_missing;
        DELETE FROM workbook_ref_map w
        WHERE NOT EXISTS (
            SELECT 1
            FROM pg_namespace n
            JOIN pg_class c ON c.relnamespace = n.oid
            WHERE n.nspname = w.child_schema AND c.relname = w.child_table
              AND c.relkind IN ('r', 'p') AND NOT c.relispartition
        );
    END IF;

    SELECT string_agg(format('%I.%I.%I', w.child_schema, w.child_table, w.child_column), ', ' ORDER BY
                       w.child_schema, w.child_table, w.child_column)
      INTO v_missing
      FROM workbook_ref_map w
      LEFT JOIN pg_namespace n ON n.nspname = w.child_schema
      LEFT JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = w.child_table
                          AND c.relkind IN ('r', 'p') AND NOT c.relispartition
      LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = w.child_column
                              AND a.attnum > 0 AND NOT a.attisdropped
     WHERE a.attnum IS NULL;
    IF v_missing IS NOT NULL THEN
        RAISE EXCEPTION 'Workbook child columns not found on existing tables: %', v_missing;
    END IF;

    UPDATE workbook_ref_map w
       SET child_oid = c.oid
      FROM pg_namespace n
      JOIN pg_class c ON c.relnamespace = n.oid
     WHERE n.nspname = w.child_schema AND c.relname = w.child_table;
    ALTER TABLE workbook_ref_map ALTER COLUMN child_oid SET NOT NULL;

    SELECT string_agg(format('%I.%I.%I', w.child_schema, w.child_table, w.child_column), ', ' ORDER BY
                       w.child_schema, w.child_table, w.child_column)
      INTO v_missing
      FROM workbook_ref_map w
     WHERE w.link_type = 'FK'
       AND NOT EXISTS (SELECT 1 FROM child_ref_map f
                       WHERE f.child_oid = w.child_oid AND f.child_column = w.child_column
                         AND f.source = 'FK');
    IF v_missing IS NOT NULL THEN
        RAISE EXCEPTION 'Workbook marks these columns as FK, but no FK to %.% was found: %',
            cfg.parent_schema, cfg.parent_table, v_missing;
    END IF;

    SELECT string_agg(format('%I.%I.%I', w.child_schema, w.child_table, w.child_column), ', ' ORDER BY
                       w.child_schema, w.child_table, w.child_column)
      INTO v_missing
      FROM workbook_ref_map w
     WHERE w.link_type = 'NON_FK'
       AND EXISTS (SELECT 1 FROM child_ref_map f
                   WHERE f.child_oid = w.child_oid AND f.child_column = w.child_column
                     AND f.source = 'FK');
    IF v_missing IS NOT NULL THEN
        RAISE EXCEPTION 'Workbook marks these columns NON_FK, but PostgreSQL has an FK to %.%: %',
            cfg.parent_schema, cfg.parent_table, v_missing;
    END IF;

    -- ---- Non-FK rule: ONLY part_number (also "Part_Number", "Part Number") -> part.code ----
    UPDATE workbook_ref_map w
       SET parent_column = cfg.match_column
     WHERE w.link_type = 'NON_FK'
       AND lower(replace(w.child_column, ' ', '_')) = 'part_number';

    -- every other non-FK column is ignored: report which ones
    SELECT string_agg(format('%I.%I.%I', w.child_schema, w.child_table, w.child_column), ', ' ORDER BY
                       w.child_schema, w.child_table, w.child_column)
      INTO v_missing
      FROM workbook_ref_map w
     WHERE w.link_type = 'NON_FK' AND w.parent_column IS NULL;
    IF v_missing IS NOT NULL THEN
        RAISE NOTICE 'IGNORED | non-FK columns other than part_number are not used for cleanup: %', v_missing;
    END IF;

    SELECT string_agg(DISTINCT format('%I.%I', w.child_schema, w.child_table), ', ' ORDER BY
                       format('%I.%I', w.child_schema, w.child_table))
      INTO v_missing
      FROM workbook_ref_map w
     WHERE w.link_type = 'NON_FK'
       AND NOT EXISTS (SELECT 1 FROM workbook_ref_map x
                       WHERE x.child_oid = w.child_oid AND x.parent_column IS NOT NULL);
    IF v_missing IS NOT NULL THEN
        RAISE NOTICE 'TABLES NOT CLEANED | no part_number column mapped, so these tables are left untouched: %', v_missing;
    END IF;

    FOR r IN
        SELECT w.child_schema, w.child_table, w.child_column, w.parent_column
        FROM workbook_ref_map w
        WHERE w.link_type = 'NON_FK' AND w.parent_column IS NOT NULL
        ORDER BY w.child_schema, w.child_table, w.child_column
    LOOP
        RAISE NOTICE 'COLUMN MAPPING | %.%.% -> %.%',
            r.child_schema, r.child_table, r.child_column, cfg.parent_table, r.parent_column;
    END LOOP;

    INSERT INTO child_ref_map
        (child_schema, child_table, child_column, parent_column, source, child_oid)
    SELECT w.child_schema, w.child_table, w.child_column, w.parent_column, 'WORKBOOK', w.child_oid
    FROM workbook_ref_map w
    WHERE w.link_type = 'NON_FK' AND w.parent_column IS NOT NULL
    ON CONFLICT DO NOTHING;

    SELECT COUNT(*) FILTER (WHERE source = 'FK'),
           COUNT(*) FILTER (WHERE source = 'WORKBOOK')
      INTO v_fk_count, v_workbook_count
      FROM child_ref_map;
    v_started_at := pg_temp.start_step('Summarize resolved child-reference mappings');
    PERFORM pg_temp.log_step(format(
        'Child-reference mapping ready | tables=%s | columns=%s | FK columns=%s | workbook non-FK columns=%s | absent workbook tables skipped=%s',
        (SELECT COUNT(DISTINCT child_oid) FROM child_ref_map),
        (SELECT COUNT(*) FROM child_ref_map), v_fk_count, v_workbook_count, v_skipped_tables),
        NULL, v_started_at);

    FOR r IN
        SELECT f.child_schema, f.child_table, f.child_column
        FROM child_ref_map f
        WHERE f.source = 'FK'
          AND NOT EXISTS (SELECT 1 FROM workbook_ref_map w
                          WHERE w.child_oid = f.child_oid AND w.child_column = f.child_column)
        ORDER BY f.child_schema, f.child_table, f.child_column
    LOOP
        RAISE NOTICE 'FK to parent included from database metadata (not listed in workbook): %.%.%',
            r.child_schema, r.child_table, r.child_column;
    END LOOP;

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
    v_started_at timestamptz;
BEGIN
    SELECT * INTO cfg FROM run_config;
    v_started_at := pg_temp.start_step(format('Lock %s.%s', cfg.parent_schema, cfg.parent_table));
    EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE', cfg.parent_schema, cfg.parent_table);
    PERFORM pg_temp.log_step(format('LOCK acquired on %s.%s', cfg.parent_schema, cfg.parent_table), NULL, v_started_at);
    FOR m IN SELECT DISTINCT child_schema, child_table FROM child_ref_map ORDER BY 1, 2 LOOP
        v_started_at := pg_temp.start_step(format('Lock %s.%s', m.child_schema, m.child_table));
        EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE', m.child_schema, m.child_table);
        PERFORM pg_temp.log_step(format('LOCK acquired on %s.%s', m.child_schema, m.child_table), NULL, v_started_at);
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
    v_started_at timestamptz;
BEGIN
    SELECT * INTO cfg FROM run_config;
    FOR col IN SELECT DISTINCT parent_column FROM child_ref_map ORDER BY 1 LOOP
        PERFORM pg_temp.exec_logged(format('keep_values for %s.%s', cfg.parent_table, col), format(
            'INSERT INTO pg_temp.keep_values
             SELECT %L::name, p.%I::text FROM %I.%I p
             JOIN pg_temp.keep_part_ids k ON k.id = p.%I
             WHERE p.%I IS NOT NULL GROUP BY p.%I::text',
            col, col, cfg.parent_schema, cfg.parent_table, cfg.id_column, col, col));

        v_started_at := pg_temp.start_step(format('Ambiguity scan for %s.%s', cfg.parent_table, col));
        EXECUTE format(
            'SELECT COUNT(*) FROM %I.%I p
             JOIN pg_temp.delete_part_ids d ON d.id = p.%I
             JOIN pg_temp.keep_values kv ON kv.parent_column = %L::name AND kv.parent_value = p.%I::text',
            cfg.parent_schema, cfg.parent_table, cfg.id_column, col, col)
        INTO n;
        IF n > 0 THEN
            IF col::text = ANY (ARRAY[cfg.id_column::text, cfg.match_column::text]) THEN
                -- id and code identify one part; sharing a value here means bad data
                RAISE EXCEPTION 'Parent column % has % deleted rows sharing a value with a retained row; child mapping would be ambiguous', col, n;
            ELSE
                -- non-unique descriptive columns (short_part_number, current_part_number, ...):
                -- a value is retained when at least one retained part holds it
                RAISE NOTICE 'AMBIGUITY ACCEPTED | %.% | % deleted parts share a value with a retained part; child rows with that value are KEPT',
                    cfg.parent_table, col, n;
            END IF;
        END IF;
        PERFORM pg_temp.log_step(
            format('Ambiguity check done for %s.%s (shared values with deleted parts: %s)',
                   cfg.parent_table, col, n), n, v_started_at);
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
    v_started_at timestamptz;
BEGIN
    SELECT * INTO cfg FROM run_config;

    -- parent first (so it is first in TRUNCATE / reload lists)
    v_started_at := pg_temp.start_step(format('Count parent %s.%s', cfg.parent_schema, cfg.parent_table));
    EXECUTE format('SELECT COUNT(*) FROM %I.%I', cfg.parent_schema, cfg.parent_table) INTO v_total;
    SELECT COUNT(*) INTO v_del FROM delete_part_ids;
    INSERT INTO work_plan (tbl_oid, schema_name, table_name, is_parent, relkind, total_rows, rows_to_delete)
    SELECT cfg.parent_oid, cfg.parent_schema, cfg.parent_table, true, c.relkind, v_total, v_del
    FROM pg_class c WHERE c.oid = cfg.parent_oid;
    PERFORM pg_temp.log_step(format('Plan parent %s.%s | total %s | keep %s | to delete %s',
        cfg.parent_schema, cfg.parent_table, v_total, v_total - v_del, v_del), v_total, v_started_at);

    SELECT COUNT(DISTINCT child_oid) INTO n_children FROM child_ref_map;
    FOR m IN SELECT DISTINCT s.child_schema, s.child_table, s.child_oid, c.relkind
             FROM child_ref_map s JOIN pg_class c ON c.oid = s.child_oid
             ORDER BY s.child_schema, s.child_table LOOP
        i := i + 1;
        SELECT * INTO q FROM pg_temp.child_sql(m.child_schema, m.child_table);
        v_started_at := pg_temp.start_step(format('Count and plan child %s.%s', m.child_schema, m.child_table));
        EXECUTE format('SELECT COUNT(*), COUNT(*) FILTER (WHERE %s) FROM %s', q.violate_sql, q.from_sql)
        INTO v_total, v_del;
        INSERT INTO work_plan (tbl_oid, schema_name, table_name, is_parent, relkind, total_rows, rows_to_delete)
        VALUES (m.child_oid, m.child_schema, m.child_table, false, m.relkind, v_total, v_del);
        PERFORM pg_temp.log_step(format('Analysed child %s/%s %s.%s | total %s | keep %s | to delete %s (%s%%)',
            i, n_children, m.child_schema, m.child_table, v_total, v_total - v_del, v_del,
            COALESCE(round(100.0 * v_del / NULLIF(v_total, 0), 1)::text, '0')), v_total, v_started_at);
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

    RAISE NOTICE '========== PRE-DELETE REVIEW: NO TABLE DATA HAS BEEN CHANGED YET ==========';
    RAISE NOTICE 'Review each table below. The script continues automatically; this is not a pause.';
    FOR r IN SELECT method, COUNT(*) AS c, SUM(rows_to_delete) AS del,
                     SUM(total_rows - rows_to_delete) AS kept, SUM(total_rows) AS tot
             FROM work_plan GROUP BY method ORDER BY method LOOP
        RAISE NOTICE 'PLAN SUMMARY | method=% | tables=% | rows_total=% | rows_keep=% | rows_delete=%',
            r.method, r.c, r.tot, r.kept, r.del;
    END LOOP;
    FOR r IN SELECT * FROM work_plan ORDER BY seq LOOP
        RAISE NOTICE 'TABLE PLAN | table=%.% | method=% | rows_total=% | rows_keep=% | rows_delete=% | user_triggers=%',
            r.schema_name, r.table_name, r.method, r.total_rows,
            r.total_rows - r.rows_to_delete, r.rows_to_delete, r.has_user_triggers;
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
    v_started_at timestamptz;
BEGIN
    SELECT * INTO cfg FROM run_config;

    RAISE NOTICE '========== APPLY START: deleting/rebuilding tables according to the plan ==========';

    -- 9a. triggers off (so nothing fires per row)
    IF cfg.disable_user_triggers THEN
        FOR m IN SELECT * FROM work_plan WHERE has_user_triggers AND method IN ('REBUILD', 'DELETE') ORDER BY seq LOOP
            v_started_at := pg_temp.start_step(format('Disable triggers on %s.%s', m.schema_name, m.table_name));
            EXECUTE format('ALTER TABLE %I.%I DISABLE TRIGGER USER', m.schema_name, m.table_name);
            PERFORM pg_temp.log_step(
                format('Triggers disabled on %s.%s', m.schema_name, m.table_name), NULL, v_started_at);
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
            v_started_at := pg_temp.start_step(format('Enable triggers on %s.%s', m.schema_name, m.table_name));
            EXECUTE format('ALTER TABLE %I.%I ENABLE TRIGGER USER', m.schema_name, m.table_name);
            PERFORM pg_temp.log_step(
                format('Triggers re-enabled on %s.%s', m.schema_name, m.table_name), NULL, v_started_at);
        END LOOP;
    END IF;

    -- 9f. fresh planner statistics for everything touched
    FOR m IN SELECT * FROM work_plan WHERE method IN ('REBUILD', 'DELETE') ORDER BY seq LOOP
        v_started_at := pg_temp.start_step(format('ANALYZE %s.%s', m.schema_name, m.table_name));
        EXECUTE format('ANALYZE %I.%I', m.schema_name, m.table_name);
        PERFORM pg_temp.log_step(format('ANALYZE %s.%s', m.schema_name, m.table_name), NULL, v_started_at);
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
    v_started_at timestamptz;
BEGIN
    SELECT * INTO cfg FROM run_config;

    FOR m IN SELECT * FROM work_plan WHERE method <> 'SKIP' ORDER BY seq LOOP
        v_started_at := pg_temp.start_step(format('Validate row count %s.%s', m.schema_name, m.table_name));
        EXECUTE format('SELECT COUNT(*) FROM %I.%I', m.schema_name, m.table_name) INTO n;
        IF n <> m.total_rows - m.rows_to_delete THEN
            RAISE EXCEPTION 'Final count for %.% is %, expected %',
                m.schema_name, m.table_name, n, m.total_rows - m.rows_to_delete;
        END IF;
        PERFORM pg_temp.log_step(format('Validated row count %s.%s', m.schema_name, m.table_name), n, v_started_at);
    END LOOP;
    v_started_at := pg_temp.start_step(format('Validate parent target count %s.%s', cfg.parent_schema, cfg.parent_table));
    EXECUTE format('SELECT COUNT(*) FROM %I.%I', cfg.parent_schema, cfg.parent_table) INTO n;
    IF n <> cfg.target_rows THEN
        RAISE EXCEPTION 'Final parent count is %, expected %', n, cfg.target_rows;
    END IF;
    PERFORM pg_temp.log_step('Validated parent target count', n, v_started_at);

    v_started_at := pg_temp.start_step('Validate retained group coverage');
    EXECUTE format(
        'SELECT COUNT(*) FROM pg_temp.original_groups g
         WHERE NOT EXISTS (SELECT 1 FROM pg_temp.keep_part_ids k
                           JOIN %I.%I p ON p.%I = k.id WHERE k.group_id = g.group_id)',
        cfg.parent_schema, cfg.parent_table, cfg.id_column) INTO n;
    IF n <> 0 THEN
        RAISE EXCEPTION 'Post-run: % groups have no retained row', n;
    END IF;
    PERFORM pg_temp.log_step('Validated retained group coverage', n, v_started_at);

    IF cfg.validate_children THEN
        FOR m IN SELECT * FROM work_plan WHERE NOT is_parent ORDER BY seq LOOP
            SELECT * INTO q FROM pg_temp.child_sql(m.schema_name, m.table_name);
            v_started_at := pg_temp.start_step(format('Validate references %s.%s', m.schema_name, m.table_name));
            EXECUTE format('SELECT COUNT(*) FROM %s WHERE %s', q.from_sql, q.violate_sql) INTO n;
            IF n <> 0 THEN
                RAISE EXCEPTION 'Post-run: %.% still has % non-retained references',
                    m.schema_name, m.table_name, n;
            END IF;
            PERFORM pg_temp.log_step(
                format('Validated %s.%s has no leftover references', m.schema_name, m.table_name), n, v_started_at);
        END LOOP;
    END IF;
    RAISE NOTICE 'VALIDATION PASSED | final row counts and retained groups are correct%s',
        CASE WHEN cfg.validate_children THEN ' | no invalid child references remain'
             ELSE ' | child-reference rescan was disabled' END;
END
$do$;

-- ------------------------------------------------------------------ 11. REPORTS
DO $do$
DECLARE
    r record;
BEGIN
    FOR r IN SELECT step_no, started_at, finished_at, step, duration, row_count FROM step_log
             ORDER BY duration DESC LIMIT 15 LOOP
        RAISE NOTICE 'SLOWEST TASK | duration=% | started=% | finished=% | step=% | task=%',
            to_char(r.duration, 'HH24:MI:SS.MS'),
            to_char(r.started_at, 'YYYY-MM-DD HH24:MI:SS.MS'),
            to_char(r.finished_at, 'YYYY-MM-DD HH24:MI:SS.MS'),
            lpad(r.step_no::text, 3, '0'), r.step;
    END LOOP;
    FOR r IN SELECT schema_name, table_name, total_rows, rows_to_delete FROM work_plan
             WHERE method = 'DELETE' ORDER BY rows_to_delete DESC LOOP
        RAISE NOTICE 'AFTER COMMIT ACTION | run VACUUM (ANALYZE) %.%; | rows_deleted=%',
            quote_ident(r.schema_name), quote_ident(r.table_name), r.rows_to_delete;
    END LOOP;
    PERFORM pg_temp.log_step('Final report complete; COMMIT is next');
END
$do$;

-- Retention per group (last result grid shows the slowest steps; scroll Messages for the rest)
SELECT w.seq, w.schema_name, w.table_name, w.method, w.total_rows,
       w.total_rows - w.rows_to_delete AS rows_to_keep,
       w.rows_to_delete, w.kept_rows, w.has_user_triggers
FROM work_plan w ORDER BY w.seq;

SELECT child_schema, child_table, child_column, parent_column, source
FROM child_ref_map
ORDER BY child_schema, child_table, child_column;

SELECT step_no, step, started_at, finished_at, duration, row_count
FROM step_log ORDER BY duration DESC;

COMMIT;
