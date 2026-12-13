-- =============================================================================
-- 15_dim_customer.sql  (SCD Type 2)
-- Type 2 columns : governorate_id
-- Type 1 columns : customer_code, full_name, phone_e164 (all versions)
-- Per version    : governorate_name follows the version's own governorate_id
-- Same SCD2 rules as 14_dim_store.sql.
-- Parameters: batch_id, business_date
-- =============================================================================

-- @step: customer_stage
CREATE TEMP TABLE tmp_customer ON COMMIT DROP AS
SELECT c.customer_id, c.customer_code, c.full_name, c.phone_e164, c.governorate_id,
       COALESCE(g.governorate_name, 'Unknown') AS governorate_name,
       etl.row_hash(c.governorate_id::text) AS scd_hash
FROM stg.customer c
LEFT JOIN stg.governorate g ON g.governorate_id = c.governorate_id;

-- @step: customer_type1
UPDATE dw.dim_customer d
SET customer_code = t.customer_code, full_name = t.full_name, phone_e164 = t.phone_e164,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_customer t
WHERE d.customer_id = t.customer_id
  AND (d.customer_code, d.full_name, d.phone_e164)
      IS DISTINCT FROM (t.customer_code, t.full_name, t.phone_e164);

-- @step: customer_governorate_names
UPDATE dw.dim_customer d
SET governorate_name = g.governorate_name, etl_batch_id = :batch_id, dw_updated_at = now()
FROM stg.governorate g
WHERE d.governorate_id = g.governorate_id
  AND d.customer_sk > 0
  AND d.governorate_name IS DISTINCT FROM g.governorate_name;

-- @step: customer_overwrite_same_day
UPDATE dw.dim_customer d
SET governorate_id = t.governorate_id, governorate_name = t.governorate_name, scd_hash = t.scd_hash,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_customer t
WHERE d.customer_id = t.customer_id AND d.is_current
  AND d.scd_hash <> t.scd_hash
  AND d.valid_from >= CAST(:business_date AS date);

-- @step: customer_expire_changed
UPDATE dw.dim_customer d
SET valid_to = CAST(:business_date AS date) - 1, is_current = false,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_customer t
WHERE d.customer_id = t.customer_id AND d.is_current
  AND d.scd_hash <> t.scd_hash
  AND d.valid_from < CAST(:business_date AS date);

-- @step: customer_expire_deleted
UPDATE dw.dim_customer d
SET valid_to = CAST(:business_date AS date) - 1, is_current = false,
    etl_batch_id = :batch_id, dw_updated_at = now()
WHERE d.customer_sk > 0 AND d.is_current
  AND d.valid_from < CAST(:business_date AS date)
  AND NOT EXISTS (SELECT 1 FROM tmp_customer t WHERE t.customer_id = d.customer_id);

-- @step: customer_insert_versions
INSERT INTO dw.dim_customer (customer_id, customer_code, full_name, phone_e164, governorate_id, governorate_name,
                             valid_from, valid_to, is_current, scd_hash, etl_batch_id)
SELECT t.customer_id, t.customer_code, t.full_name, t.phone_e164, t.governorate_id, t.governorate_name,
       CASE WHEN EXISTS (SELECT 1 FROM dw.dim_customer x WHERE x.customer_id = t.customer_id)
            THEN CAST(:business_date AS date) ELSE DATE '1900-01-01' END,
       DATE '9999-12-31', true, t.scd_hash, :batch_id
FROM tmp_customer t
WHERE NOT EXISTS (SELECT 1 FROM dw.dim_customer d WHERE d.customer_id = t.customer_id AND d.is_current);
