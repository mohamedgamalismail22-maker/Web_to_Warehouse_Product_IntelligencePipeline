-- =============================================================================
-- 14_dim_store.sql  (SCD Type 2)
-- Type 2 columns : governorate_id, city, address, is_active
-- Type 1 columns : store_code, store_name, phone, opened_date (all versions)
-- Per version    : governorate_name follows the version's own governorate_id
-- Rules shared by all SCD2 loads:
--   * first version of a natural key starts 1900-01-01 (history loaded on the
--     first run must find it); later versions start on the business date
--   * a change to a version created on the same business date overwrites it
--     (no zero-length versions on reruns)
--   * a key that disappears from the ERP has its current version closed
-- Parameters: batch_id, business_date
-- =============================================================================

-- @step: store_stage
CREATE TEMP TABLE tmp_store ON COMMIT DROP AS
SELECT s.store_id, s.store_code, s.store_name, s.governorate_id,
       COALESCE(g.governorate_name, 'Unknown') AS governorate_name,
       s.city, s.address, s.phone, s.opened_date, s.is_active,
       etl.row_hash(s.governorate_id::text, s.city, s.address, s.is_active::text) AS scd_hash
FROM stg.store s
LEFT JOIN stg.governorate g ON g.governorate_id = s.governorate_id;

-- @step: store_type1
UPDATE dw.dim_store d
SET store_code = t.store_code, store_name = t.store_name, phone = t.phone, opened_date = t.opened_date,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_store t
WHERE d.store_id = t.store_id
  AND (d.store_code, d.store_name, d.phone, d.opened_date)
      IS DISTINCT FROM (t.store_code, t.store_name, t.phone, t.opened_date);

-- @step: store_governorate_names
UPDATE dw.dim_store d
SET governorate_name = g.governorate_name, etl_batch_id = :batch_id, dw_updated_at = now()
FROM stg.governorate g
WHERE d.governorate_id = g.governorate_id
  AND d.store_sk > 0
  AND d.governorate_name IS DISTINCT FROM g.governorate_name;

-- @step: store_overwrite_same_day
UPDATE dw.dim_store d
SET governorate_id = t.governorate_id, governorate_name = t.governorate_name, city = t.city,
    address = t.address, is_active = t.is_active, scd_hash = t.scd_hash,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_store t
WHERE d.store_id = t.store_id AND d.is_current
  AND d.scd_hash <> t.scd_hash
  AND d.valid_from >= CAST(:business_date AS date);

-- @step: store_expire_changed
UPDATE dw.dim_store d
SET valid_to = CAST(:business_date AS date) - 1, is_current = false,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_store t
WHERE d.store_id = t.store_id AND d.is_current
  AND d.scd_hash <> t.scd_hash
  AND d.valid_from < CAST(:business_date AS date);

-- @step: store_expire_deleted
UPDATE dw.dim_store d
SET valid_to = CAST(:business_date AS date) - 1, is_current = false,
    etl_batch_id = :batch_id, dw_updated_at = now()
WHERE d.store_sk > 0 AND d.is_current
  AND d.valid_from < CAST(:business_date AS date)
  AND NOT EXISTS (SELECT 1 FROM tmp_store t WHERE t.store_id = d.store_id);

-- @step: store_insert_versions
INSERT INTO dw.dim_store (store_id, store_code, store_name, governorate_id, governorate_name, city, address,
                          phone, opened_date, is_active, valid_from, valid_to, is_current, scd_hash, etl_batch_id)
SELECT t.store_id, t.store_code, t.store_name, t.governorate_id, t.governorate_name, t.city, t.address,
       t.phone, t.opened_date, t.is_active,
       CASE WHEN EXISTS (SELECT 1 FROM dw.dim_store x WHERE x.store_id = t.store_id)
            THEN CAST(:business_date AS date) ELSE DATE '1900-01-01' END,
       DATE '9999-12-31', true, t.scd_hash, :batch_id
FROM tmp_store t
WHERE NOT EXISTS (SELECT 1 FROM dw.dim_store d WHERE d.store_id = t.store_id AND d.is_current);
