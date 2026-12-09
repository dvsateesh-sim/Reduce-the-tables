-- PART DATA REDUCTION - SINGLE-TRANSACTION, DRY-RUN-FIRST SCRIPT
--
-- Target: retain 6,000 rows in public.part with variety across:
--   pricing_admin_owner, product_bu, business_owner,
--   fin_business_code, fin_sub_business_code
--
-- Sampling uses proportional quotas across the five grouping columns only.
-- Rows within each group are chosen deterministically by MD5(id).
-- Incomplete grouping rows (NULL in any of the five grouping columns) are not
-- eligible to be retained.
--
-- Child mappings come from the supplied cleanup workbook: 79 tables / 123
-- mapped reference columns, including shorthand column names expanded below.
-- Actual FK keys and actions are inspected from PostgreSQL catalogs.
--
-- SAFETY:
--   * Dry run is the default. No persistent rows are deleted by default.
--   * Dry-run does not take writer-conflicting table locks; it reads from the
--     transaction snapshot. Table locks are acquired only for execution.
--   * Execution requires all approval flags below AND changing the final
--     ROLLBACK to COMMIT after review.
--   * Do not run against production until rehearsed and approved by the DBA.
--   * Run the entire file in ONE PostgreSQL session.
--   * This script intentionally stops on unconfigured/ambiguous dependencies.
--   * Missing mapped relations and views are reported during dry-run. Execution
--     remains blocked until every mapped child is resolved as a real table.
--
-- Expected counts from the supplied export (must be revalidated live):
--   part rows: 61,339; NULL grouping rows: 502; eligible rows: 60,837;
--   complete combinations: 163; target retained rows: 6,000.

BEGIN;
SET TRANSACTION ISOLATION LEVEL SERIALIZABLE;
SET LOCAL lock_timeout = '10s';
SET LOCAL statement_timeout = '60min';

CREATE TEMP TABLE run_config (
    execute_changes boolean NOT NULL,
    fk_review_approved boolean NOT NULL,
    indirect_dependency_review_approved boolean NOT NULL,
    trigger_review_approved boolean NOT NULL,
    backup_review_approved boolean NOT NULL,
    expected_part_rows bigint NOT NULL,
    expected_null_group_rows bigint NOT NULL,
    expected_complete_groups bigint NOT NULL,
    target_rows bigint NOT NULL,
    backup_schema name NOT NULL
) ON COMMIT DROP;

INSERT INTO run_config VALUES (
    false,  -- Set true only after all review gates pass.
    false,  -- DBA reviewed actual direct FK constraints and actions.
    false,  -- DBA reviewed indirect FK dependencies; see report below.
    false,  -- DBA reviewed triggers on affected tables.
    false,  -- Verified backup storage and restore plan are approved.
    61339, 502, 163, 6000, 'part_cleanup_backup'
);

DO $$
DECLARE
    cfg run_config;
BEGIN
    SELECT * INTO cfg FROM run_config;
    IF cfg.execute_changes THEN
        LOCK TABLE public.part IN SHARE ROW EXCLUSIVE MODE;
    END IF;
END
$$;

CREATE TEMP TABLE attribute_roles (
    column_name text PRIMARY KEY,
    role text NOT NULL CHECK (role IN ('selection', 'validation', 'identifier'))
) ON COMMIT DROP;

INSERT INTO attribute_roles VALUES
    ('id', 'identifier'),
    ('code', 'identifier'),
    ('name', 'selection'),
    ('pricing_admin_owner', 'selection'),
    ('product_bu', 'selection'),
    ('business_owner', 'selection'),
    ('part_owner', 'selection'),
    ('brand', 'selection'),
    ('brand_minor', 'selection'),
    ('lead_plant', 'selection'),
    ('ecc', 'selection'),
    ('suggested_engine_model', 'selection'),
    ('engine_model', 'selection'),
    ('suggested_certification_level', 'selection'),
    ('suggested_displacement_liters', 'selection'),
    ('suggested_market_application', 'selection'),
    ('suggested_engine_type', 'selection'),
    ('suggested_fuel_system_type', 'selection'),
    ('previous_part_number', 'selection'),
    ('current_part_number', 'selection'),
    ('future_part_number', 'selection'),
    ('sales_status_code', 'selection'),
    ('sales_status_effective_date', 'selection'),
    ('future_sales_status_code', 'selection'),
    ('future_sales_status_effective_date', 'selection'),
    ('apm_code', 'selection'),
    ('swapp_program_analysis_code', 'selection'),
    ('supplier_code', 'selection'),
    ('cdrx_flag', 'selection'),
    ('qty_in_carton', 'selection'),
    ('engine_families', 'selection'),
    ('resulting_cost', 'selection'),
    ('resulting_cost_flag', 'selection'),
    ('idn', 'selection'),
    ('annual_volume', 'selection'),
    ('fin_responsibility_code', 'selection'),
    ('saleable', 'selection'),
    ('configuration', 'selection'),
    ('ims_configs_by_part_rpt', 'selection'),
    ('kit_config_rpt', 'selection'),
    ('new_price_request', 'selection'),
    ('new_price_request_date', 'selection'),
    ('fin_business_code', 'selection'),
    ('fin_sub_business_code', 'selection'),
    ('holset_assembly_number', 'selection'),
    ('kit_where_used', 'selection'),
    ('kit_bom_prices_and_costs', 'selection'),
    ('parent_pdc', 'selection'),
    ('super_family_code', 'selection'),
    ('part_picture', 'selection'),
    ('model_year_in', 'selection'),
    ('model_year_out', 'selection'),
    ('base_part', 'selection'),
    ('suggested_stocking_cert', 'selection'),
    ('suggested_stocking_segment', 'selection'),
    ('short_part_number', 'selection'),
    ('unit_of_measure', 'selection'),
    ('local_resulting_brazil_cost', 'selection'),
    ('local_resulting_india_cost', 'selection'),
    ('unique_common', 'validation'),
    ('effective_pvc_code', 'validation'),
    ('wpt', 'validation'),
    ('segment_type', 'validation'),
    ('ecc_minor', 'validation'),
    ('certification_level', 'validation'),
    ('displacement_liters', 'validation'),
    ('market_application', 'validation'),
    ('engine_type', 'validation'),
    ('jv_identifier', 'validation'),
    ('turbo_tech', 'validation'),
    ('turbo_series', 'validation'),
    ('material', 'validation'),
    ('turbo_size', 'validation'),
    ('turbo_cooling', 'validation'),
    ('air_handling_type', 'validation'),
    ('fuel_system_type', 'validation'),
    ('compressor_brand', 'validation'),
    ('compressor_cycles', 'validation'),
    ('compressor_output', 'validation'),
    ('ecm', 'validation'),
    ('information', 'validation'),
    ('engine_output_hp', 'validation'),
    ('recon_engines_stocking_category', 'validation'),
    ('recon_engines_content', 'validation'),
    ('electric_output', 'validation'),
    ('electric_technology', 'validation'),
    ('electric_voltage', 'validation'),
    ('electrical_interface', 'validation'),
    ('number_of_charge_ports', 'validation'),
    ('pantograph', 'validation'),
    ('ac_charge_ports', 'validation'),
    ('energy', 'validation'),
    ('capacity', 'validation'),
    ('electrification_program', 'validation'),
    ('genset_model', 'validation'),
    ('genset_usage', 'validation'),
    ('controller_model', 'validation'),
    ('controller_feature_1', 'validation'),
    ('controller_feature_2', 'validation'),
    ('manufacturer', 'validation'),
    ('transmission_model', 'validation'),
    ('ready_for_segmentation', 'validation'),
    ('notes', 'validation'),
    ('request_ims_info', 'validation'),
    ('prevent_dn_pricing_creation', 'validation'),
    ('accenture_part', 'validation'),
    ('priority', 'validation'),
    ('cpm_initial_price', 'validation'),
    ('pricing_associate', 'validation'),
    ('additive_manufactured', 'validation'),
    ('ltb_flag', 'validation'),
    ('ignorexrefvalues', 'validation'),
    ('comment', 'validation'),
    ('stocking_segment', 'validation'),
    ('stocking_segment_change_reason', 'validation'),
    ('stocking_segment_notes', 'validation'),
    ('stocking_cert', 'validation'),
    ('ces_oes_paccar_unique', 'validation'),
    ('dtna_part_flag', 'validation'),
    ('dtna_sod_part_flag', 'validation'),
    ('proposed_wpt', 'validation'),
    ('proposed_wpt_impact', 'validation'),
    ('wpt_approval', 'validation'),
    ('segment', 'validation'),
    ('ecc_major', 'validation'),
    ('suggestion_rpt', 'validation'),
    ('all_engine_models', 'validation'),
    ('all_certification_levels', 'validation'),
    ('cpm', 'validation'),
    ('swapp', 'validation'),
    ('cjv', 'validation'),
    ('paccar_part', 'validation'),
    ('suggested_paccar', 'validation'),
    ('suggested_unique_common', 'validation'),
    ('ims_info_date', 'validation'),
    ('source', 'validation'),
    ('cpm_assignment_rank', 'validation'),
    ('lifecycle', 'validation'),
    ('sales_velocity', 'validation'),
    ('uptime_part', 'validation'),
    ('created_on', 'validation'),
    ('status', 'validation'),
    ('segment_nppv', 'validation'),
    ('all_market_application', 'validation'),
    ('all_displacement_liters', 'validation'),
    ('gpl_priority', 'validation'),
    ('updated_by', 'validation'),
    ('updated_date', 'validation'),
    ('validationstatus', 'validation'),
    ('is_valid', 'validation'),
    ('created_date', 'validation'),
    ('created_by', 'validation'),
    ('all_stocking_cert_levels', 'validation'),
    ('uuid', 'validation');

-- Each mapping row lists a public child table, its mapped reference columns,
-- and whether the workbook says those columns should have enforced FKs to part.
CREATE TEMP TABLE child_table_map (
    child_schema name NOT NULL,
    child_table name NOT NULL,
    child_columns text[] NOT NULL,
    expected_fk boolean NOT NULL,
    PRIMARY KEY (child_schema, child_table)
) ON COMMIT DROP;

INSERT INTO child_table_map VALUES
    ('public', 'base_price', ARRAY['part_number'], true),
    ('public', 'channel_pricing', ARRAY['part_number'], true),
    ('public', 'quote_detail', ARRAY['part_number'], true),
    ('public', 'local_part_xref', ARRAY['global_part', 'local_part'], true),
    ('public', 'part_oem', ARRAY['part_number', 'cross_reference_part'], true),
    ('public', 'p_base_file_multiplier_part_xref', ARRAY['part_number', 'target_part_number'], true),
    ('public', 's_clear_published_price', ARRAY['part_number'], true),
    ('public', 'xdn_pricing_additions', ARRAY['part_number'], true),
    ('public', 'dn_pricing', ARRAY['part_number', 'previous_part_number'], false),
    ('public', 'local_part_pricing', ARRAY['part_number', 'short_part_number'], false),
    ('public', 'price_list_detail', ARRAY['part_number', 'short_part_number'], false),
    ('public', 'price_list_release', ARRAY['part_number', 'short_part_number'], false),
    ('public', 'p_pricing_action_detail', ARRAY['part_number'], false),
    ('public', 'p_pvc_action_detail', ARRAY['part_number'], false),
    -- The workbook notes that pvc_action.code stores a part number.
    ('public', 'pvc_action', ARRAY['code'], false),
    ('public', 'product_planning', ARRAY['current_part_number', 'previous_part_number', 'future_part_number', 'oem_part_number', 'c_part_number', 'd_part_number'], false),
    ('public', 'recon_product_action', ARRAY['new_part_number', 'rx_part_number', 'nx_part_number', 'hx_part_number'], false),
    ('public', 'india_part_release', ARRAY['part_number', 'short_part_number', 'core_part_number'], false),
    ('public', 's_goms_customer_part_xref', ARRAY['part_number', 'customer_part_number'], false),
    ('public', 'part_price_list_end_date', ARRAY['short_part_number'], false),
    ('public', 'xuptime_parts', ARRAY['part_number', 'previous_part_number', 'current_part_number', 'future_part_number'], false),
    ('public', 'xkit_components', ARRAY['parent_part_number', 'component_part_number'], false),
    ('public', 'xcore_xref', ARRAY['recon_part_number', 'core_part_number'], false),
    ('public', 'xpart_upload', ARRAY['part_number'], false),
    ('public', 'xbrazil_cust_xref', ARRAY['short_part_number', 'customer_part_number'], false),
    ('public', 'xcompetitive_data', ARRAY['cmi_part_number', 'competitor_part_number'], false),
    ('public', 'ces_dn_pricing', ARRAY['part_number', 'ces_part_number'], false),
    ('public', 'ces_pricing_history_leaf', ARRAY['part_number', 'ces_part_number'], false),
    ('public', 'ces_ebupart_xref_leaf', ARRAY['part_number', 'ces_part_number'], false),
    ('public', 'ces_tp_new_parts', ARRAY['part_number', 'ces_part_number'], false),
    ('public', 'inbound_stock_nrp_msbi_sales_volume', ARRAY['current_part_number'], false),
    ('public', 'pas_base_data_all_region', ARRAY['part_number', 'current_part_number'], false),
    ('public', 'pas_base_data_all_region_prf', ARRAY['part_number', 'current_part_number'], false),
    ('public', 'nrp_msbi_partmaster', ARRAY['part_number', 'current_part_number', 'future_part_number', 'print_part_number'], false),
    ('public', 'nrp_msbi_part_all_configs', ARRAY['part_number'], false),
    ('public', 'nrp_analytics_dn_pricing', ARRAY['part_number'], false),
    ('public', 'nrp_analytics_dn_pricing_5_years_volume', ARRAY['part_number'], false),
    ('public', 'nrp_analytics_dn_pricing_temp', ARRAY['part_number'], false),
    ('public', 'nrp_analytics_quotes', ARRAY['part_number'], false),
    ('public', 'nrp_quotes_impact_helper', ARRAY['part_number'], false),
    ('public', 'quotes_impact_helper', ARRAY['Part_Number'], false),
    ('public', 'nrp_rpt_quotes_impact_analysis', ARRAY['part_number'], false),
    ('public', 'nrp_quotes_last_transaction_price', ARRAY['part_number'], false),
    ('public', 'nrp_quotes_last_transaction_price_stg', ARRAY['part_number'], false),
    ('public', 'nrp_factresultingcost', ARRAY['part_number'], false),
    ('public', 'nrp_factresultingcost_local', ARRAY['part_number'], false),
    ('public', 'NRP_factResultingCost', ARRAY['Part Number'], false),
    ('public', 'dim_sales', ARRAY['part_number'], false),
    ('public', 'dim_sales_oem', ARRAY['part_number'], false),
    ('public', 'dim_ctt_impact_quote', ARRAY['part_number_code'], false),
    ('public', 'msbi_sales_oem_price', ARRAY['part_number'], false),
    ('public', 'local_part_pricing_mds', ARRAY['part_number', 'short_part_number'], false),
    ('public', 'mds_backup_base_price', ARRAY['part_number'], false),
    ('public', 'mds_backup_dn_pricing', ARRAY['part_number'], false),
    ('public', 'mds_backup_local_part_pricing', ARRAY['part_number'], false),
    ('public', 'pld_backup_mds', ARRAY['part_number', 'short_part_number'], false),
    ('public', 'temp_dn_pricing', ARRAY['part_number'], false),
    ('public', 'price_list_detail_staging', ARRAY['part_number', 'short_part_number'], false),
    ('public', 'xbrazil_cust_xref_temp', ARRAY['part_number'], false),
    ('public', 'part_temp', ARRAY['part_number'], false),
    ('public', 'nrp_int_ob_pricelist', ARRAY['part'], false),
    ('public', 'nrp_int_ob_pricelist_archive', ARRAY['part'], false),
    ('public', 'nrp_int_ob_pricelist_error', ARRAY['part'], false),
    ('public', 'nrp_int_ob_ims_request_archive', ARRAY['part_number'], false),
    ('public', 'oracle_brazil_price_list_detail', ARRAY['part_number'], false),
    ('public', 'nrp_brazil_parts', ARRAY['part_number'], false),
    ('public', 'nrp_brazil_oracle_segmentation', ARRAY['part_number', 'long_part_number'], false),
    ('public', 'nrp_india_price_list', ARRAY['part_number'], false),
    ('public', 'nrp_goms_sync_oem_update', ARRAY['part_number'], false),
    ('public', 'nrp_goms_customer_part_xref', ARRAY['customer_partno'], false),
    ('public', 'nrp_ebu_kit_components', ARRAY['parent_part_number', 'component_part_number'], false),
    ('public', 'cu_wc_ebom_kit_explosion', ARRAY['child_part_number'], false),
    ('public', 'cu_wc_mbom_kit_explosion', ARRAY['child_part_number'], false),
    ('public', 'cu_wc_history', ARRAY['part_number'], false),
    ('public', 'cu_wc_whereused_explosion_history', ARRAY['part_number', 'parent_part_number', 'child_part_number'], false),
    ('public', 'custom_commercial_exit', ARRAY['part_number', 'short_part_number'], false),
    ('public', 'custom_commercial_exit_2', ARRAY['part_number', 'short_part_number'], false),
    ('public', 'custom_palantir_part', ARRAY['part_number'], false),
    ('public', 'superseded_parts', ARRAY['part_number', 'previous_part_number'], false);

CREATE TEMP TABLE child_ref_map (
    child_schema name NOT NULL,
    child_table name NOT NULL,
    child_column text NOT NULL,
    expected_fk boolean NOT NULL,
    parent_column name,
    child_oid oid NOT NULL
) ON COMMIT DROP;

CREATE TEMP TABLE skipped_child_mappings (
    child_schema name NOT NULL,
    child_table name NOT NULL,
    reason text NOT NULL,
    PRIMARY KEY (child_schema, child_table)
) ON COMMIT DROP;

CREATE TEMP TABLE keep_part_ids (
    id text PRIMARY KEY,
    group_id bigint NOT NULL
) ON COMMIT DROP;

CREATE TEMP TABLE delete_part_ids (
    id text PRIMARY KEY,
    code text
) ON COMMIT DROP;

CREATE TEMP TABLE part_reference_state (
    parent_column name NOT NULL,
    parent_value text NOT NULL,
    references_deleted boolean NOT NULL,
    references_retained boolean NOT NULL,
    PRIMARY KEY (parent_column, parent_value)
) ON COMMIT DROP;

CREATE TEMP TABLE child_preview (
    child_schema name NOT NULL,
    child_table name NOT NULL,
    total_rows bigint NOT NULL,
    rows_referencing_deleted_parts bigint NOT NULL,
    rows_with_orphan_references bigint NOT NULL,
    rows_with_multiple_nonnull_references bigint NOT NULL,
    rows_mixing_retained_and_deleted_refs bigint NOT NULL,
    rows_mixing_retained_and_orphan_refs bigint NOT NULL,
    distinct_rows_to_delete bigint NOT NULL,
    PRIMARY KEY (child_schema, child_table)
) ON COMMIT DROP;

CREATE TEMP TABLE child_delete_stage (
    child_schema name NOT NULL,
    child_table name NOT NULL,
    row_tableoid oid NOT NULL,
    row_tid tid NOT NULL,
    PRIMARY KEY (child_schema, child_table, row_tableoid, row_tid)
) ON COMMIT DROP;

-- Baseline, ID, and mapping checks.
DO $$
DECLARE
    cfg run_config;
    parent_oid oid;
    actual_rows bigint;
    nonnull_ids bigint;
    distinct_ids bigint;
    null_groups bigint;
    complete_groups bigint;
    eligible_rows bigint;
    mapped_tables bigint;
    mapped_columns bigint;
    m record;
    child_oid oid;
    child_attnum smallint;
    fk_count bigint;
    fk_arity integer;
    parent_key name;
    col text;
    child_kind "char";
BEGIN
    SELECT * INTO cfg FROM run_config;
    parent_oid := to_regclass('public.part');
    IF parent_oid IS NULL THEN
        RAISE EXCEPTION 'Required parent table public.part does not exist';
    END IF;

    SELECT COUNT(*), COUNT(id), COUNT(DISTINCT id)
    INTO actual_rows, nonnull_ids, distinct_ids
    FROM public.part;
    IF actual_rows <> cfg.expected_part_rows
       OR nonnull_ids <> actual_rows
       OR distinct_ids <> actual_rows THEN
        RAISE EXCEPTION
            'Baseline/ID validation failed: total %, non-NULL ids %, distinct ids %, expected total %',
            actual_rows, nonnull_ids, distinct_ids, cfg.expected_part_rows;
    END IF;

    SELECT COUNT(*) INTO null_groups
    FROM public.part
    WHERE pricing_admin_owner IS NULL
       OR product_bu IS NULL
       OR business_owner IS NULL
       OR fin_business_code IS NULL
       OR fin_sub_business_code IS NULL;
    IF null_groups <> cfg.expected_null_group_rows THEN
        RAISE EXCEPTION 'Expected % NULL-group rows; found %',
            cfg.expected_null_group_rows, null_groups;
    END IF;

    SELECT COUNT(*) INTO complete_groups
    FROM (
        SELECT 1
        FROM public.part
        WHERE pricing_admin_owner IS NOT NULL
          AND product_bu IS NOT NULL
          AND business_owner IS NOT NULL
          AND fin_business_code IS NOT NULL
          AND fin_sub_business_code IS NOT NULL
        GROUP BY pricing_admin_owner, product_bu, business_owner,
                 fin_business_code, fin_sub_business_code
    ) g;
    SELECT COUNT(*) INTO eligible_rows
    FROM public.part
    WHERE pricing_admin_owner IS NOT NULL
      AND product_bu IS NOT NULL
      AND business_owner IS NOT NULL
      AND fin_business_code IS NOT NULL
      AND fin_sub_business_code IS NOT NULL;
    IF complete_groups <> cfg.expected_complete_groups
       OR complete_groups > cfg.target_rows
       OR eligible_rows < cfg.target_rows THEN
        RAISE EXCEPTION
            'Sampling feasibility failed: complete groups %, eligible rows %, target %',
            complete_groups, eligible_rows, cfg.target_rows;
    END IF;

    SELECT COUNT(*), SUM(cardinality(child_columns))
    INTO mapped_tables, mapped_columns
    FROM child_table_map;
    IF mapped_tables <> 79 OR mapped_columns <> 123 THEN
        RAISE EXCEPTION
            'Child mapping count mismatch: tables %, reference columns %; expected 79 and 123',
            mapped_tables, mapped_columns;
    END IF;

    -- Resolve every mapped reference. FK keys come from pg_constraint; the
    -- workbook's non-FK part-number columns are matched against part.code.
    FOR m IN SELECT * FROM child_table_map ORDER BY child_schema, child_table LOOP
        child_oid := to_regclass(format('%I.%I', m.child_schema, m.child_table));
        IF child_oid IS NULL THEN
            INSERT INTO skipped_child_mappings
                (child_schema, child_table, reason)
            VALUES
                (m.child_schema, m.child_table, 'Mapped relation does not exist');
            IF cfg.execute_changes THEN
                RAISE EXCEPTION
                    'Execution blocked: mapped child table %.% does not exist',
                    m.child_schema, m.child_table;
            END IF;
            RAISE NOTICE 'Mapped child table %.% does not exist; skipped in dry-run.',
                m.child_schema, m.child_table;
            CONTINUE;
        END IF;
        SELECT relkind INTO child_kind FROM pg_class WHERE oid = child_oid;
        IF child_kind NOT IN ('r', 'p') THEN
            INSERT INTO skipped_child_mappings
                (child_schema, child_table, reason)
            VALUES
                (m.child_schema, m.child_table,
                 format('Not a regular/partitioned table (relkind %s)', child_kind));
            IF cfg.execute_changes THEN
                RAISE EXCEPTION
                    'Execution blocked: mapped child relation %.% is not a regular/partitioned table (relkind %)',
                    m.child_schema, m.child_table, child_kind;
            END IF;
            RAISE NOTICE
                'Mapped child relation %.% is not a regular/partitioned table (relkind %); skipped in dry-run.',
                m.child_schema, m.child_table, child_kind;
            CONTINUE;
        END IF;

        FOREACH col IN ARRAY m.child_columns LOOP
            SELECT attnum INTO child_attnum
            FROM pg_attribute
            WHERE attrelid = child_oid
              AND attname = col
              AND attnum > 0
              AND NOT attisdropped;
            IF NOT FOUND THEN
                RAISE EXCEPTION 'Mapped child column %.%.% does not exist',
                    m.child_schema, m.child_table, col;
            END IF;

            SELECT COUNT(DISTINCT con.oid),
                   MIN(parent_att.attname::text)::name,
                   MIN(cardinality(con.conkey))
            INTO fk_count, parent_key, fk_arity
            FROM pg_constraint con
            CROSS JOIN LATERAL generate_subscripts(con.conkey, 1) pos(i)
            JOIN pg_attribute child_att
              ON child_att.attrelid = con.conrelid
             AND child_att.attnum = con.conkey[pos.i]
            JOIN pg_attribute parent_att
              ON parent_att.attrelid = con.confrelid
             AND parent_att.attnum = con.confkey[pos.i]
            WHERE con.contype = 'f'
              AND con.conrelid = child_oid
              AND con.confrelid = parent_oid
              AND child_att.attnum = child_attnum;

            IF fk_count > 1 OR (fk_count = 1 AND fk_arity <> 1) THEN
                RAISE EXCEPTION
                    'Multiple/composite FK for %.%.%; DBA mapping required',
                    m.child_schema, m.child_table, col;
            END IF;
            IF m.expected_fk AND fk_count <> 1 THEN
                RAISE EXCEPTION
                    'Workbook expects an FK for %.%.%, but exactly one FK was not found',
                    m.child_schema, m.child_table, col;
            END IF;
            IF NOT m.expected_fk AND fk_count <> 0 THEN
                RAISE EXCEPTION
                    'Workbook marks %.%.% non-FK but a direct FK exists; reconcile mapping',
                    m.child_schema, m.child_table, col;
            END IF;
            IF fk_count = 0 THEN
                parent_key := 'code';
            END IF;

            INSERT INTO child_ref_map
                (child_schema, child_table, child_column, expected_fk,
                 parent_column, child_oid)
            VALUES
                (m.child_schema, m.child_table, col, m.expected_fk,
                 parent_key, child_oid);
        END LOOP;
    END LOOP;

    -- Any direct FK to part that is absent from the workbook mapping is a hard
    -- stop. Composite FKs are also rejected pending explicit DBA treatment.
    IF EXISTS (
        SELECT 1
        FROM pg_constraint con
        CROSS JOIN LATERAL generate_subscripts(con.conkey, 1) pos(i)
        JOIN pg_class parent_rel ON parent_rel.oid = con.confrelid
        JOIN pg_namespace parent_ns ON parent_ns.oid = parent_rel.relnamespace
        JOIN pg_attribute child_att
          ON child_att.attrelid = con.conrelid
         AND child_att.attnum = con.conkey[pos.i]
        WHERE con.contype = 'f'
          AND parent_ns.nspname = 'public'
          AND parent_rel.relname = 'part'
          AND (
              cardinality(con.conkey) <> 1
              OR NOT EXISTS (
                  SELECT 1
                  FROM child_ref_map r
                  WHERE r.child_oid = con.conrelid
                    AND r.child_column = child_att.attname
                    AND r.parent_column IS NOT NULL
              )
          )
    ) THEN
        RAISE EXCEPTION
            'Unmapped or composite FK to public.part found; review catalog report and update mapping';
    END IF;

END
$$;

-- Lock validated physical child tables only for execution. Dry-run reads do
-- not need writer-conflicting locks; the transaction snapshot keeps the
-- preview internally consistent.
DO $$
DECLARE
    cfg run_config;
    m record;
BEGIN
    SELECT * INTO cfg FROM run_config;
    IF cfg.execute_changes THEN
        FOR m IN
            SELECT DISTINCT child_schema, child_table
            FROM child_ref_map
            ORDER BY child_schema, child_table
        LOOP
            EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE',
                           m.child_schema, m.child_table);
        END LOOP;
    END IF;
END
$$;

-- Deterministic business-group IDs and eligible population.
CREATE TEMP TABLE eligible_parts ON COMMIT DROP AS
SELECT
    p.id::text AS id,
    p.code::text AS code,
    p.pricing_admin_owner::text AS pricing_admin_owner,
    p.product_bu::text AS product_bu,
    p.business_owner::text AS business_owner,
    p.fin_business_code::text AS fin_business_code,
    p.fin_sub_business_code::text AS fin_sub_business_code,
    DENSE_RANK() OVER (
        ORDER BY p.pricing_admin_owner::text,
                 p.product_bu::text,
                 p.business_owner::text,
                 p.fin_business_code::text,
                 p.fin_sub_business_code::text
    ) AS group_id,
    MD5(p.id::text) AS stable_order
FROM public.part p
WHERE p.pricing_admin_owner IS NOT NULL
  AND p.product_bu IS NOT NULL
  AND p.business_owner IS NOT NULL
  AND p.fin_business_code IS NOT NULL
  AND p.fin_sub_business_code IS NOT NULL;

CREATE UNIQUE INDEX eligible_parts_id_idx ON eligible_parts (id);

CREATE TEMP TABLE original_groups ON COMMIT DROP AS
SELECT
    group_id,
    MIN(pricing_admin_owner) AS pricing_admin_owner,
    MIN(product_bu) AS product_bu,
    MIN(business_owner) AS business_owner,
    MIN(fin_business_code) AS fin_business_code,
    MIN(fin_sub_business_code) AS fin_sub_business_code,
    COUNT(*)::bigint AS group_size
FROM eligible_parts
GROUP BY group_id;
ALTER TABLE original_groups ADD PRIMARY KEY (group_id);

-- Group quotas: retain at least one in each group; distribute the remaining
-- slots proportionally to each group's additional available rows (largest
-- remainder method). This balances groups while reflecting population size.
CREATE TEMP TABLE group_allocation ON COMMIT DROP AS
WITH totals AS (
    SELECT COUNT(*)::bigint AS group_count, SUM(group_size)::bigint AS eligible_count
    FROM original_groups
),
exact_slots AS (
    SELECT
        g.group_id,
        g.group_size,
        1::bigint
          + (s.target_rows - t.group_count)::numeric
            * (g.group_size - 1)::numeric
            / NULLIF((t.eligible_count - t.group_count)::numeric, 0) AS exact_keep
    FROM original_groups g
    CROSS JOIN totals t
    CROSS JOIN run_config s
),
floored AS (
    SELECT
        *,
        FLOOR(exact_keep)::bigint AS base_keep,
        exact_keep - FLOOR(exact_keep) AS remainder
    FROM exact_slots
),
ranked AS (
    SELECT
        *,
        SUM(base_keep) OVER () AS base_total,
        ROW_NUMBER() OVER (
            ORDER BY remainder DESC, group_size DESC, group_id
        ) AS remainder_rank
    FROM floored
)
SELECT
    group_id,
    group_size,
    base_keep
      + CASE WHEN remainder_rank <=
          (SELECT target_rows FROM run_config) - base_total
        THEN 1 ELSE 0 END AS keep_count
FROM ranked;
ALTER TABLE group_allocation ADD PRIMARY KEY (group_id);

-- Choose a deterministic sample within each approved five-field group quota.
INSERT INTO keep_part_ids (id, group_id)
SELECT id, group_id
FROM (
    SELECT
        e.id,
        e.group_id,
        ROW_NUMBER() OVER (
            PARTITION BY e.group_id
            ORDER BY e.stable_order, e.id
        ) AS group_rank
    FROM eligible_parts e
) ranked
JOIN group_allocation a USING (group_id)
WHERE ranked.group_rank <= a.keep_count;

INSERT INTO delete_part_ids (id, code)
SELECT p.id::text, p.code::text
FROM public.part p
WHERE NOT EXISTS (
    SELECT 1 FROM keep_part_ids k WHERE k.id = p.id::text
);

-- Verify ambiguous non-FK codes after the keep/delete sets exist.
DO $$
BEGIN
    IF EXISTS (
        SELECT p.code
        FROM public.part p
        LEFT JOIN keep_part_ids k ON k.id = p.id::text
        LEFT JOIN delete_part_ids d ON d.id = p.id::text
        GROUP BY p.code
        HAVING p.code IS NOT NULL
           AND BOOL_OR(k.id IS NOT NULL)
           AND BOOL_OR(d.id IS NOT NULL)
    ) THEN
        RAISE EXCEPTION
            'A part.code is shared by retained and deleted rows; non-FK child mapping is ambiguous';
    END IF;
END
$$;

-- Build an indexed lookup once instead of repeatedly scanning public.part
-- inside correlated child-row checks.
DO $$
DECLARE
    parent_col name;
BEGIN
    FOR parent_col IN
        SELECT DISTINCT parent_column
        FROM child_ref_map
        ORDER BY parent_column
    LOOP
        EXECUTE format(
            'INSERT INTO pg_temp.part_reference_state
             SELECT %L::name, p.%I::text,
                    BOOL_OR(d.id IS NOT NULL),
                    BOOL_OR(k.id IS NOT NULL)
             FROM public.part p
             LEFT JOIN pg_temp.delete_part_ids d ON d.id = p.id::text
             LEFT JOIN pg_temp.keep_part_ids k ON k.id = p.id::text
             WHERE p.%I IS NOT NULL
             GROUP BY p.%I::text',
            parent_col::text, parent_col, parent_col, parent_col);
    END LOOP;
END
$$;

ANALYZE part_reference_state;

-- Direct/indirect FK and trigger reports for DBA review.
SELECT
    child_ns.nspname AS child_schema,
    child_tbl.relname AS child_table,
    con.conname AS constraint_name,
    pg_get_constraintdef(con.oid) AS definition,
    con.convalidated AS validated,
    con.condeferrable AS deferrable,
    con.condeferred AS initially_deferred,
    CASE con.confdeltype
        WHEN 'a' THEN 'NO ACTION'
        WHEN 'r' THEN 'RESTRICT'
        WHEN 'c' THEN 'CASCADE'
        WHEN 'n' THEN 'SET NULL'
        WHEN 'd' THEN 'SET DEFAULT'
    END AS on_delete
FROM pg_constraint con
JOIN pg_class parent_tbl ON parent_tbl.oid = con.confrelid
JOIN pg_namespace parent_ns ON parent_ns.oid = parent_tbl.relnamespace
JOIN pg_class child_tbl ON child_tbl.oid = con.conrelid
JOIN pg_namespace child_ns ON child_ns.oid = child_tbl.relnamespace
WHERE con.contype = 'f'
  AND parent_ns.nspname = 'public'
  AND parent_tbl.relname = 'part'
ORDER BY 1, 2, 3;

SELECT
    source_ns.nspname AS referencing_schema,
    source_tbl.relname AS referencing_table,
    con.conname AS constraint_name,
    target_ns.nspname AS referenced_schema,
    target_tbl.relname AS referenced_table,
    pg_get_constraintdef(con.oid) AS definition,
    CASE con.confdeltype
        WHEN 'a' THEN 'NO ACTION'
        WHEN 'r' THEN 'RESTRICT'
        WHEN 'c' THEN 'CASCADE'
        WHEN 'n' THEN 'SET NULL'
        WHEN 'd' THEN 'SET DEFAULT'
    END AS on_delete
FROM pg_constraint con
JOIN pg_class target_tbl ON target_tbl.oid = con.confrelid
JOIN pg_namespace target_ns ON target_ns.oid = target_tbl.relnamespace
JOIN pg_class source_tbl ON source_tbl.oid = con.conrelid
JOIN pg_namespace source_ns ON source_ns.oid = source_tbl.relnamespace
WHERE con.contype = 'f'
  AND target_ns.nspname = 'public'
  AND target_tbl.relname IN (SELECT child_table::text FROM child_table_map)
ORDER BY 1, 2, 3;

SELECT
    n.nspname AS table_schema,
    c.relname AS table_name,
    t.tgname AS trigger_name,
    t.tgenabled AS enabled_state,
    pg_get_triggerdef(t.oid) AS definition
FROM pg_trigger t
JOIN pg_class c ON c.oid = t.tgrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE NOT t.tgisinternal
  AND (
      (n.nspname = 'public' AND c.relname = 'part')
      OR EXISTS (
          SELECT 1 FROM child_table_map m
          WHERE m.child_schema = n.nspname AND m.child_table = c.relname
      )
  )
ORDER BY 1, 2, 3;

-- Construct candidate child rows. A row is selected when ANY mapped,
-- non-NULL reference is orphaned OR points to a parent selected for deletion.
DO $$
DECLARE
    t record;
    r record;
    removed_expr text;
    orphan_expr text;
    retained_expr text;
    nonnull_expr text;
    removed_parts text;
    orphan_parts text;
    retained_parts text;
    ref_count_expr text;
BEGIN
    FOR t IN
        SELECT DISTINCT child_schema, child_table
        FROM child_ref_map
        ORDER BY child_schema, child_table
    LOOP
        removed_parts := '';
        orphan_parts := '';
        retained_parts := '';
        ref_count_expr := '';

        FOR r IN
            SELECT child_column, parent_column
            FROM child_ref_map
            WHERE child_schema = t.child_schema
              AND child_table = t.child_table
            ORDER BY child_column
        LOOP
            IF removed_parts <> '' THEN
                removed_parts := removed_parts || ' OR ';
                orphan_parts := orphan_parts || ' OR ';
                retained_parts := retained_parts || ' OR ';
                ref_count_expr := ref_count_expr || ' + ';
            END IF;
            removed_parts := removed_parts || format(
                '(c.%I IS NOT NULL AND EXISTS (SELECT 1 FROM pg_temp.part_reference_state s WHERE s.parent_column = %L::name AND s.parent_value = c.%I::text AND s.references_deleted))',
                r.child_column, r.parent_column::text, r.child_column);
            orphan_parts := orphan_parts || format(
                '(c.%I IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_temp.part_reference_state s WHERE s.parent_column = %L::name AND s.parent_value = c.%I::text))',
                r.child_column, r.parent_column::text, r.child_column);
            retained_parts := retained_parts || format(
                '(c.%I IS NOT NULL AND EXISTS (SELECT 1 FROM pg_temp.part_reference_state s WHERE s.parent_column = %L::name AND s.parent_value = c.%I::text AND s.references_retained))',
                r.child_column, r.parent_column::text, r.child_column);
            ref_count_expr := ref_count_expr || format(
                '(CASE WHEN c.%I IS NOT NULL THEN 1 ELSE 0 END)',
                r.child_column);
        END LOOP;

        INSERT INTO child_preview (
            child_schema, child_table, total_rows,
            rows_referencing_deleted_parts, rows_with_orphan_references,
            rows_with_multiple_nonnull_references,
            rows_mixing_retained_and_deleted_refs,
            rows_mixing_retained_and_orphan_refs,
            distinct_rows_to_delete
        )
        SELECT t.child_schema, t.child_table, 0, 0, 0, 0, 0, 0, 0;

        EXECUTE format(
            'WITH classified AS (
                 SELECT c.tableoid AS row_tableoid,
                        c.ctid AS row_tid,
                        (%s) AS references_deleted,
                        (%s) AS has_orphan_reference,
                        (%s) AS reference_count,
                        (%s) AS has_retained_reference
                 FROM %I.%I c
             ),
             staged AS (
                 INSERT INTO pg_temp.child_delete_stage
                     (child_schema, child_table, row_tableoid, row_tid)
                 SELECT %L, %L, row_tableoid, row_tid
                 FROM classified
                 WHERE references_deleted OR has_orphan_reference
                 RETURNING 1
             ),
             stats AS (
                 SELECT COUNT(*) AS total_rows,
                        COUNT(*) FILTER (WHERE references_deleted) AS deleted_rows,
                        COUNT(*) FILTER (WHERE has_orphan_reference) AS orphan_rows,
                        COUNT(*) FILTER (WHERE reference_count > 1) AS multiple_rows,
                        COUNT(*) FILTER (
                            WHERE has_retained_reference AND references_deleted
                        ) AS mixed_deleted,
                        COUNT(*) FILTER (
                            WHERE has_retained_reference AND has_orphan_reference
                        ) AS mixed_orphan,
                        (SELECT COUNT(*) FROM staged) AS candidate_rows
                 FROM classified
             )
             UPDATE pg_temp.child_preview cp SET
                 total_rows = x.total_rows,
                 rows_referencing_deleted_parts = x.deleted_rows,
                 rows_with_orphan_references = x.orphan_rows,
                 rows_with_multiple_nonnull_references = x.multiple_rows,
                 rows_mixing_retained_and_deleted_refs = x.mixed_deleted,
                 rows_mixing_retained_and_orphan_refs = x.mixed_orphan,
                 distinct_rows_to_delete = x.candidate_rows
             FROM stats x
             WHERE cp.child_schema = %L AND cp.child_table = %L',
            removed_parts, orphan_parts, ref_count_expr, retained_parts,
            t.child_schema, t.child_table, t.child_schema, t.child_table,
            t.child_schema, t.child_table);
    END LOOP;
END
$$;

-- Preview parent selection and number of child rows affected.
SELECT
    (SELECT COUNT(*) FROM public.part) AS parts_before,
    (SELECT COUNT(*) FROM eligible_parts) AS eligible_parts,
    (SELECT COUNT(*) FROM keep_part_ids) AS proposed_parts_to_keep,
    (SELECT COUNT(*) FROM delete_part_ids) AS proposed_parts_to_delete;

-- Parent decision counts with the reason each row is kept or proposed for deletion.
WITH part_decisions AS (
    SELECT
        'KEEP'::text AS decision,
        'Selected by proportional quota for the five grouping columns'::text
            AS decision_basis
    FROM keep_part_ids
    UNION ALL
    SELECT
        'DELETE',
        CASE
            WHEN e.id IS NULL
                THEN 'Missing at least one grouping value; row is ineligible'
            ELSE 'Eligible row ranked outside its group quota'
        END
    FROM delete_part_ids d
    LEFT JOIN eligible_parts e ON e.id = d.id
)
SELECT decision, decision_basis, COUNT(*) AS record_count
FROM part_decisions
GROUP BY decision, decision_basis
ORDER BY CASE decision WHEN 'KEEP' THEN 1 ELSE 2 END, decision_basis;

SELECT
    (SELECT COUNT(*) FROM original_groups) AS complete_groups,
    (SELECT COUNT(DISTINCT group_id) FROM keep_part_ids) AS groups_in_sample,
    (SELECT SUM(keep_count) FROM group_allocation) AS allocated_sample_size;

-- One row for public.part and every mapped child relation. NULL row_count
-- means the mapped relation is missing or is a non-table relation such as a view.
SELECT
    counts.schema_name,
    counts.table_name,
    counts.relation_status,
    counts.row_count,
    counts.proposed_rows_to_delete,
    counts.rows_referencing_deleted_parts,
    counts.rows_with_orphan_references,
    counts.rows_mixing_retained_and_deleted_refs,
    counts.rows_mixing_retained_and_orphan_refs
FROM (
    SELECT
        'public'::text AS schema_name,
        'part'::text AS table_name,
        'PARENT'::text AS relation_status,
        COUNT(*)::bigint AS row_count,
        (SELECT COUNT(*) FROM delete_part_ids)::bigint AS proposed_rows_to_delete,
        NULL::bigint AS rows_referencing_deleted_parts,
        NULL::bigint AS rows_with_orphan_references,
        NULL::bigint AS rows_mixing_retained_and_deleted_refs,
        NULL::bigint AS rows_mixing_retained_and_orphan_refs
    FROM public.part

    UNION ALL

    SELECT
        m.child_schema::text,
        m.child_table::text,
        CASE
            WHEN s.child_table IS NULL THEN 'COUNTED'
            WHEN s.reason = 'Mapped relation does not exist' THEN 'MISSING'
            ELSE 'SKIPPED: ' || s.reason
        END,
        cp.total_rows,
        cp.distinct_rows_to_delete,
        cp.rows_referencing_deleted_parts,
        cp.rows_with_orphan_references,
        cp.rows_mixing_retained_and_deleted_refs,
        cp.rows_mixing_retained_and_orphan_refs
    FROM child_table_map m
    LEFT JOIN child_preview cp
      ON cp.child_schema = m.child_schema
     AND cp.child_table = m.child_table
    LEFT JOIN skipped_child_mappings s
      ON s.child_schema = m.child_schema
     AND s.child_table = m.child_table
) AS counts
ORDER BY counts.schema_name, counts.table_name;

-- Also print counts as NOTICE messages for SQL clients that only show Messages.
DO $$
DECLARE
    m record;
BEGIN
    RAISE NOTICE 'ROW COUNT public.part = %, proposed parent rows to delete = %',
        (SELECT COUNT(*) FROM public.part),
        (SELECT COUNT(*) FROM delete_part_ids);

    FOR m IN
        SELECT
            child.child_schema,
            child.child_table,
            preview.total_rows,
            preview.distinct_rows_to_delete,
            CASE
                WHEN skipped.child_table IS NULL THEN 'COUNTED'
                WHEN skipped.reason = 'Mapped relation does not exist' THEN 'MISSING'
                ELSE 'SKIPPED: ' || skipped.reason
            END AS relation_status
        FROM child_table_map child
        LEFT JOIN child_preview preview
          ON preview.child_schema = child.child_schema
         AND preview.child_table = child.child_table
        LEFT JOIN skipped_child_mappings skipped
          ON skipped.child_schema = child.child_schema
         AND skipped.child_table = child.child_table
        ORDER BY child.child_schema, child.child_table
    LOOP
        IF m.total_rows IS NULL THEN
            RAISE NOTICE 'ROW COUNT %.% = N/A (%); proposed child deletes = N/A',
                m.child_schema, m.child_table, m.relation_status;
        ELSE
            RAISE NOTICE 'ROW COUNT %.% = %; proposed child deletes = %',
                m.child_schema, m.child_table, m.total_rows,
                m.distinct_rows_to_delete;
        END IF;
    END LOOP;
END
$$;

-- Group-level quota and proposed retention report.
SELECT
    g.group_id,
    g.pricing_admin_owner,
    g.product_bu,
    g.business_owner,
    g.fin_business_code,
    g.fin_sub_business_code,
    g.group_size AS eligible_rows,
    a.keep_count AS proposed_kept_rows,
    ROUND(100.0 * a.keep_count / g.group_size, 2) AS retention_pct,
    ROUND(100.0 * g.group_size / SUM(g.group_size) OVER (), 2)
        AS eligible_population_pct,
    ROUND(100.0 * a.keep_count / SUM(a.keep_count) OVER (), 2)
        AS proposed_sample_pct
FROM original_groups g
JOIN group_allocation a USING (group_id)
ORDER BY g.group_size DESC, g.group_id;

-- Review the exact part identifiers and five grouping values proposed for
-- retention. Export this result for data-owner sign-off.
SELECT
    p.id,
    p.code,
    p.pricing_admin_owner,
    p.product_bu,
    p.business_owner,
    p.fin_business_code,
    p.fin_sub_business_code,
    k.group_id
FROM public.part p
JOIN keep_part_ids k ON k.id = p.id::text
ORDER BY k.group_id, p.id;

-- Stop if staged counts, quotas, or group representation are wrong.
DO $$
DECLARE
    cfg run_config;
    keep_count bigint;
    delete_count bigint;
    missing_groups bigint;
    quota_total bigint;
BEGIN
    SELECT * INTO cfg FROM run_config;
    SELECT COUNT(*) INTO keep_count FROM keep_part_ids;
    SELECT COUNT(*) INTO delete_count FROM delete_part_ids;
    SELECT COUNT(*) INTO missing_groups
    FROM original_groups g
    WHERE NOT EXISTS (SELECT 1 FROM keep_part_ids k WHERE k.group_id = g.group_id);
    SELECT SUM(a.keep_count) INTO quota_total
    FROM group_allocation AS a;
    IF keep_count <> cfg.target_rows
       OR delete_count <> cfg.expected_part_rows - cfg.target_rows
       OR missing_groups <> 0
       OR quota_total <> cfg.target_rows THEN
        RAISE EXCEPTION
            'Staging validation failed: keep %, delete %, missing groups %, quota total %',
            keep_count, delete_count, missing_groups, quota_total;
    END IF;
END
$$;

-- Execution branch. Dry-run is default and prints reports above without
-- changing persistent data. Execution requires all approvals and backups.
DO $$
DECLARE
    cfg run_config;
    dep_count bigint;
    trigger_count bigint;
    run_id text;
    backup_name name;
    pk_definition text;
    backed_up bigint;
    expected_rows bigint;
    deleted_rows bigint;
    actual_rows bigint;
    manifest_exists boolean;
    m record;
    r record;
    orphan_parts text;
    orphan_predicate text;
BEGIN
    SELECT * INTO cfg FROM run_config;

    IF NOT cfg.execute_changes THEN
        RAISE NOTICE 'DRY RUN: no persistent rows were deleted.';
    ELSE
        IF NOT cfg.fk_review_approved
           OR NOT cfg.indirect_dependency_review_approved
           OR NOT cfg.trigger_review_approved
           OR NOT cfg.backup_review_approved THEN
            RAISE EXCEPTION
                'Execution blocked: DBA FK, indirect dependency, trigger, and backup approvals are all required';
        END IF;

        IF to_regnamespace(cfg.backup_schema::text) IS NULL THEN
            RAISE EXCEPTION 'Approved backup schema % does not exist', cfg.backup_schema;
        END IF;

        -- This script cannot safely infer how to remove rows from tables that
        -- reference mapped child tables. Add reviewed cleanup mappings first.
        SELECT COUNT(*) INTO dep_count
        FROM pg_constraint con
        JOIN pg_class target_tbl ON target_tbl.oid = con.confrelid
        JOIN pg_namespace target_ns ON target_ns.oid = target_tbl.relnamespace
        WHERE con.contype = 'f'
          AND target_ns.nspname = 'public'
          AND EXISTS (
              SELECT 1 FROM child_table_map m
              WHERE m.child_schema = target_ns.nspname
                AND m.child_table = target_tbl.relname
          );
        IF dep_count > 0 THEN
            RAISE EXCEPTION
                'Execution blocked: % FK dependencies reference mapped child tables; map and review descendants first',
                dep_count;
        END IF;

        SELECT COUNT(*) INTO trigger_count
        FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE NOT t.tgisinternal
          AND (
              (n.nspname = 'public' AND c.relname = 'part')
              OR EXISTS (
                  SELECT 1 FROM child_table_map m
                  WHERE m.child_schema = n.nspname AND m.child_table = c.relname
              )
          );
        IF trigger_count > 0 AND NOT cfg.trigger_review_approved THEN
            RAISE EXCEPTION 'Execution blocked: review % user triggers first', trigger_count;
        END IF;
        IF trigger_count > 0 THEN
            RAISE EXCEPTION
                'Execution blocked: user triggers exist on affected tables; review their effects and create a trigger-aware approved procedure';
        END IF;

        -- Persistent backup manifest. CTAS preserves complete typed source rows;
        -- PK definitions are recorded where present. No-PK tables are copied
        -- with row multiplicity intact.
        EXECUTE format(
            'CREATE TABLE IF NOT EXISTS %I.cleanup_manifest (
                run_id text NOT NULL,
                source_schema text NOT NULL,
                source_table text NOT NULL,
                backup_table text,
                source_primary_key text,
                rows_backed_up bigint NOT NULL,
                backed_up_at timestamptz NOT NULL DEFAULT clock_timestamp(),
                PRIMARY KEY (run_id, source_schema, source_table)
            )',
            cfg.backup_schema);

        run_id := to_char(clock_timestamp(), 'YYYYMMDDHH24MISSMS')
                  || '_' || pg_backend_pid()::text;
        EXECUTE format(
            'SELECT EXISTS (SELECT 1 FROM %I.cleanup_manifest WHERE run_id = $1)',
            cfg.backup_schema
        ) INTO manifest_exists USING run_id;
        IF manifest_exists THEN
            RAISE EXCEPTION 'Backup run id collision: %', run_id;
        END IF;

        SELECT pg_get_constraintdef(con.oid)
        INTO pk_definition
        FROM pg_constraint con
        WHERE con.conrelid = 'public.part'::regclass
          AND con.contype = 'p';
        backup_name := ('part_' || substr(md5(run_id || ':part'), 1, 16))::name;
        IF to_regclass(format('%I.%I', cfg.backup_schema, backup_name)) IS NOT NULL THEN
            RAISE EXCEPTION 'Backup table %.% already exists',
                cfg.backup_schema, backup_name;
        END IF;
        EXECUTE format(
            'CREATE TABLE %I.%I AS
             SELECT p.* FROM public.part p
             JOIN pg_temp.delete_part_ids d ON d.id = p.id::text',
            cfg.backup_schema, backup_name);
        EXECUTE format('SELECT COUNT(*) FROM %I.%I', cfg.backup_schema, backup_name)
        INTO backed_up;
        SELECT COUNT(*) INTO expected_rows FROM delete_part_ids;
        IF backed_up <> expected_rows THEN
            RAISE EXCEPTION 'Parent backup count %, expected %', backed_up, expected_rows;
        END IF;
        EXECUTE format(
            'INSERT INTO %I.cleanup_manifest
             (run_id, source_schema, source_table, backup_table, source_primary_key, rows_backed_up)
             VALUES ($1, %L, %L, %L, $2, $3)',
            cfg.backup_schema, 'public', 'part', backup_name)
        USING run_id, pk_definition, backed_up;

        -- Back up every affected child table before deleting any child rows.
        FOR m IN
            SELECT child_schema, child_table, distinct_rows_to_delete
            FROM child_preview
            WHERE distinct_rows_to_delete > 0
            ORDER BY child_schema, child_table
        LOOP
            backup_name := (
                'c_' || left(m.child_table::text, 24) || '_' ||
                substr(md5(run_id || ':' || m.child_schema || '.' || m.child_table), 1, 12)
            )::name;
            IF to_regclass(format('%I.%I', cfg.backup_schema, backup_name)) IS NOT NULL THEN
                RAISE EXCEPTION 'Backup table %.% already exists',
                    cfg.backup_schema, backup_name;
            END IF;

            SELECT pg_get_constraintdef(con.oid)
            INTO pk_definition
            FROM pg_constraint con
            WHERE con.conrelid = to_regclass(format('%I.%I', m.child_schema, m.child_table))
              AND con.contype = 'p';

            EXECUTE format(
                'CREATE TABLE %I.%I AS
                 SELECT c.* FROM %I.%I c
                 JOIN pg_temp.child_delete_stage s
                   ON s.child_schema = %L
                  AND s.child_table = %L
                  AND s.row_tableoid = c.tableoid
                  AND s.row_tid = c.ctid',
                cfg.backup_schema, backup_name,
                m.child_schema, m.child_table,
                m.child_schema, m.child_table);
            EXECUTE format('SELECT COUNT(*) FROM %I.%I', cfg.backup_schema, backup_name)
            INTO backed_up;
            IF backed_up <> m.distinct_rows_to_delete THEN
                RAISE EXCEPTION
                    'Child backup count for %.% is %, expected %',
                    m.child_schema, m.child_table, backed_up, m.distinct_rows_to_delete;
            END IF;
            EXECUTE format(
                'INSERT INTO %I.cleanup_manifest
                 (run_id, source_schema, source_table, backup_table, source_primary_key, rows_backed_up)
                 VALUES ($1, $2, $3, $4, $5, $6)',
                cfg.backup_schema)
            USING run_id, m.child_schema::text, m.child_table::text,
                  backup_name::text, pk_definition, backed_up;
        END LOOP;

        -- Delete child rows before parent rows. The tableoid/ctid pair
        -- identifies each distinct row, including rows in partitions.
        FOR m IN
            SELECT child_schema, child_table, distinct_rows_to_delete
            FROM child_preview
            WHERE distinct_rows_to_delete > 0
            ORDER BY child_schema, child_table
        LOOP
            EXECUTE format(
                'DELETE FROM %I.%I c
                 USING pg_temp.child_delete_stage s
                 WHERE s.child_schema = %L
                   AND s.child_table = %L
                   AND s.row_tableoid = c.tableoid
                   AND s.row_tid = c.ctid',
                m.child_schema, m.child_table,
                m.child_schema, m.child_table);
            GET DIAGNOSTICS deleted_rows = ROW_COUNT;
            IF deleted_rows <> m.distinct_rows_to_delete THEN
                RAISE EXCEPTION
                    'Child delete count for %.% is %, preview was %',
                    m.child_schema, m.child_table, deleted_rows,
                    m.distinct_rows_to_delete;
            END IF;
        END LOOP;

        -- Delete the selected parents after their mapped child rows.
        DELETE FROM public.part p
        USING pg_temp.delete_part_ids d
        WHERE p.id::text = d.id;
        GET DIAGNOSTICS deleted_rows = ROW_COUNT;
        SELECT COUNT(*) INTO expected_rows FROM delete_part_ids;
        IF deleted_rows <> expected_rows THEN
            RAISE EXCEPTION 'Parent delete count %, expected %', deleted_rows, expected_rows;
        END IF;

        -- Final orphan sweep for all mapped references. This catches any
        -- mapped orphan remaining after the parent delete and follows the
        -- agreed ANY-reference rule.
        FOR m IN
            SELECT DISTINCT child_schema, child_table
            FROM child_ref_map
            ORDER BY child_schema, child_table
        LOOP
            orphan_parts := '';
            FOR r IN
                SELECT child_column, parent_column
                FROM child_ref_map
                WHERE child_schema = m.child_schema
                  AND child_table = m.child_table
                ORDER BY child_column
            LOOP
                IF orphan_parts <> '' THEN
                    orphan_parts := orphan_parts || ' OR ';
                END IF;
                orphan_parts := orphan_parts || format(
                    '(c.%I IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_temp.part_reference_state s WHERE s.parent_column = %L::name AND s.parent_value = c.%I::text AND s.references_retained))',
                    r.child_column, r.parent_column::text, r.child_column);
            END LOOP;
            orphan_predicate := format('(%s)', orphan_parts);
            EXECUTE format(
                'DELETE FROM %I.%I c WHERE %s',
                m.child_schema, m.child_table, orphan_predicate);
            GET DIAGNOSTICS deleted_rows = ROW_COUNT;
            IF deleted_rows > 0 THEN
                RAISE NOTICE 'Final orphan sweep removed % rows from %.%',
                    deleted_rows, m.child_schema, m.child_table;
            END IF;
        END LOOP;

        -- Validate final parent size, key integrity, and group representation.
        SELECT COUNT(*) INTO actual_rows FROM public.part;
        IF actual_rows <> cfg.target_rows THEN
            RAISE EXCEPTION 'Post-delete part count is %, expected %',
                actual_rows, cfg.target_rows;
        END IF;
        IF EXISTS (SELECT id FROM public.part GROUP BY id HAVING id IS NULL OR COUNT(*) > 1) THEN
            RAISE EXCEPTION 'Post-delete id NULL/uniqueness validation failed';
        END IF;
        IF EXISTS (
            SELECT 1 FROM original_groups g
            WHERE NOT EXISTS (
                SELECT 1
                FROM public.part p
                JOIN keep_part_ids k ON k.id = p.id::text
                WHERE k.group_id = g.group_id
            )
        ) THEN
            RAISE EXCEPTION 'Post-delete validation found a complete group with no retained part';
        END IF;

        -- Final mapped orphan count must be zero.
        FOR m IN
            SELECT DISTINCT child_schema, child_table
            FROM child_ref_map
            ORDER BY child_schema, child_table
        LOOP
            orphan_parts := '';
            FOR r IN
                SELECT child_column, parent_column
                FROM child_ref_map
                WHERE child_schema = m.child_schema
                  AND child_table = m.child_table
                ORDER BY child_column
            LOOP
                IF orphan_parts <> '' THEN
                    orphan_parts := orphan_parts || ' OR ';
                END IF;
                orphan_parts := orphan_parts || format(
                    '(c.%I IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_temp.part_reference_state s WHERE s.parent_column = %L::name AND s.parent_value = c.%I::text AND s.references_retained))',
                    r.child_column, r.parent_column::text, r.child_column);
            END LOOP;
            EXECUTE format(
                'SELECT COUNT(*) FROM %I.%I c WHERE %s',
                m.child_schema, m.child_table, orphan_parts)
            INTO dep_count;
            IF dep_count <> 0 THEN
                RAISE EXCEPTION
                    'Post-delete orphan validation failed for %.%: % rows',
                    m.child_schema, m.child_table, dep_count;
            END IF;
        END LOOP;

        RAISE NOTICE
            'Execution checks passed. Review post-operation result sets; commit only after sign-off.';
    END IF;
END
$$;

-- Final counts: in dry-run mode these are the unchanged live counts; in
-- execution mode they reflect the in-transaction result before final commit.
SELECT
    (SELECT COUNT(*) FROM public.part) AS current_part_rows,
    (SELECT COUNT(*) FROM keep_part_ids) AS proposed_or_actual_kept_parts,
    (SELECT COUNT(*) FROM delete_part_ids) AS proposed_or_actual_deleted_parts,
    (SELECT execute_changes FROM run_config) AS execution_mode;

-- By default, discard the preview transaction and all temporary staging.
-- Execution requires explicit approvals above AND manually changing this line
-- to COMMIT after review. If any SQL error occurs, issue ROLLBACK in this
-- session; after COMMIT, restore only using the verified backups/PITR plan.
ROLLBACK;
