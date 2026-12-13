-- =============================================================================
-- 16_dim_employee.sql  (SCD Type 2)
-- Type 2 columns : home_store_id, role, is_active
-- Type 1 columns : full_name (all versions)
-- Per version    : home_store_code / home_store_name follow the version's
--                  own home_store_id (NULL store = "Online Desk")
-- Same SCD2 rules as 14_dim_store.sql.
-- Parameters: batch_id, business_date
-- =============================================================================

-- @step: employee_stage
CREATE TEMP TABLE tmp_employee ON COMMIT DROP AS
SELECT e.employee_id, e.full_name, e.role, e.store_id AS home_store_id,
       CASE WHEN e.store_id IS NULL THEN 'ONLINE' ELSE COALESCE(s.store_code, '~UNK') END AS home_store_code,
       CASE WHEN e.store_id IS NULL THEN 'Online Desk' ELSE COALESCE(s.store_name, 'Unknown') END AS home_store_name,
       e.store_id IS NOT NULL AS is_store_based,
       e.is_active,
       etl.row_hash(e.store_id::text, e.role, e.is_active::text) AS scd_hash
FROM stg.employee e
LEFT JOIN stg.store s ON s.store_id = e.store_id;

-- @step: employee_type1
UPDATE dw.dim_employee d
SET full_name = t.full_name, etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_employee t
WHERE d.employee_id = t.employee_id
  AND d.full_name IS DISTINCT FROM t.full_name;

-- @step: employee_store_names
UPDATE dw.dim_employee d
SET home_store_code = s.store_code, home_store_name = s.store_name,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM stg.store s
WHERE d.home_store_id = s.store_id
  AND d.employee_sk > 0
  AND (d.home_store_code, d.home_store_name) IS DISTINCT FROM (s.store_code, s.store_name);

-- @step: employee_overwrite_same_day
UPDATE dw.dim_employee d
SET role = t.role, home_store_id = t.home_store_id, home_store_code = t.home_store_code,
    home_store_name = t.home_store_name, is_store_based = t.is_store_based, is_active = t.is_active,
    scd_hash = t.scd_hash, etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_employee t
WHERE d.employee_id = t.employee_id AND d.is_current
  AND d.scd_hash <> t.scd_hash
  AND d.valid_from >= CAST(:business_date AS date);

-- @step: employee_expire_changed
UPDATE dw.dim_employee d
SET valid_to = CAST(:business_date AS date) - 1, is_current = false,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_employee t
WHERE d.employee_id = t.employee_id AND d.is_current
  AND d.scd_hash <> t.scd_hash
  AND d.valid_from < CAST(:business_date AS date);

-- @step: employee_expire_deleted
UPDATE dw.dim_employee d
SET valid_to = CAST(:business_date AS date) - 1, is_current = false,
    etl_batch_id = :batch_id, dw_updated_at = now()
WHERE d.employee_sk > 0 AND d.is_current
  AND d.valid_from < CAST(:business_date AS date)
  AND NOT EXISTS (SELECT 1 FROM tmp_employee t WHERE t.employee_id = d.employee_id);

-- @step: employee_insert_versions
INSERT INTO dw.dim_employee (employee_id, full_name, role, home_store_id, home_store_code, home_store_name,
                             is_store_based, is_active, valid_from, valid_to, is_current, scd_hash, etl_batch_id)
SELECT t.employee_id, t.full_name, t.role, t.home_store_id, t.home_store_code, t.home_store_name,
       t.is_store_based, t.is_active,
       CASE WHEN EXISTS (SELECT 1 FROM dw.dim_employee x WHERE x.employee_id = t.employee_id)
            THEN CAST(:business_date AS date) ELSE DATE '1900-01-01' END,
       DATE '9999-12-31', true, t.scd_hash, :batch_id
FROM tmp_employee t
WHERE NOT EXISTS (SELECT 1 FROM dw.dim_employee d WHERE d.employee_id = t.employee_id AND d.is_current);
