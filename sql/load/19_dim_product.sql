-- =============================================================================
-- 19_dim_product.sql  (SCD Type 2, ERP products only)
-- Type 2 columns : product_name, brand_sk, category_sk, is_active
-- Type 1 columns : product_code, manufacturer_sku, sku_norm, variant_family,
--                  source_category, needs_review, review_reason (all versions)
-- Per version    : brand and category names follow the version's own keys
-- Same SCD2 rules as 14_dim_store.sql.
-- Requires: dim_brand, dim_product_category, int.erp_product_key loaded.
-- Parameters: batch_id, business_date
-- =============================================================================

-- @step: product_stage
CREATE TEMP TABLE tmp_product ON COMMIT DROP AS
SELECT p.product_id, p.product_code, p.manufacturer_sku,
       k.sku_norm, k.variant_family,
       p.product_name,
       COALESCE(b.brand_sk, -1)                    AS brand_sk,
       COALESCE(c.category_sk, -1)                 AS category_sk,
       p.source_category, p.is_active, p.needs_review, p.review_reason,
       etl.row_hash(p.product_name, COALESCE(b.brand_sk, -1)::text, COALESCE(c.category_sk, -1)::text,
                    p.is_active::text)             AS scd_hash
FROM stg.product p
LEFT JOIN int.erp_product_key k      ON k.product_id = p.product_id
LEFT JOIN dw.dim_brand b             ON b.brand_id = p.brand_id
LEFT JOIN dw.dim_product_category c  ON c.category_id = p.category_id;

-- @step: product_type1
UPDATE dw.dim_product d
SET product_code = t.product_code, manufacturer_sku = t.manufacturer_sku, sku_norm = t.sku_norm,
    variant_family = t.variant_family, source_category = t.source_category, needs_review = t.needs_review,
    review_reason = t.review_reason, etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_product t
WHERE d.product_id = t.product_id
  AND (d.product_code, d.manufacturer_sku, d.sku_norm, d.variant_family, d.source_category,
       d.needs_review, d.review_reason)
      IS DISTINCT FROM (t.product_code, t.manufacturer_sku, t.sku_norm, t.variant_family, t.source_category,
                        t.needs_review, t.review_reason);

-- @step: product_overwrite_same_day
UPDATE dw.dim_product d
SET product_name = t.product_name, brand_sk = t.brand_sk, category_sk = t.category_sk,
    is_active = t.is_active, scd_hash = t.scd_hash, etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_product t
WHERE d.product_id = t.product_id AND d.is_current
  AND d.scd_hash <> t.scd_hash
  AND d.valid_from >= CAST(:business_date AS date);

-- @step: product_expire_changed
UPDATE dw.dim_product d
SET valid_to = CAST(:business_date AS date) - 1, is_current = false,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_product t
WHERE d.product_id = t.product_id AND d.is_current
  AND d.scd_hash <> t.scd_hash
  AND d.valid_from < CAST(:business_date AS date);

-- @step: product_expire_deleted
UPDATE dw.dim_product d
SET valid_to = CAST(:business_date AS date) - 1, is_current = false,
    etl_batch_id = :batch_id, dw_updated_at = now()
WHERE d.product_sk > 0 AND d.is_current
  AND d.valid_from < CAST(:business_date AS date)
  AND NOT EXISTS (SELECT 1 FROM tmp_product t WHERE t.product_id = d.product_id);

-- @step: product_insert_versions
INSERT INTO dw.dim_product (product_id, product_code, manufacturer_sku, sku_norm, variant_family, product_name,
                            brand_sk, brand_name, is_generic_brand, category_sk, category_name,
                            category_level_1, category_level_2, category_level_3, category_path,
                            source_category, is_active, needs_review, review_reason,
                            valid_from, valid_to, is_current, scd_hash, etl_batch_id)
SELECT t.product_id, t.product_code, t.manufacturer_sku, t.sku_norm, t.variant_family, t.product_name,
       t.brand_sk, b.brand_name, b.is_generic, t.category_sk, c.category_name,
       c.level_1, c.level_2, c.level_3, c.category_path,
       t.source_category, t.is_active, t.needs_review, t.review_reason,
       CASE WHEN EXISTS (SELECT 1 FROM dw.dim_product x WHERE x.product_id = t.product_id)
            THEN CAST(:business_date AS date) ELSE DATE '1900-01-01' END,
       DATE '9999-12-31', true, t.scd_hash, :batch_id
FROM tmp_product t
JOIN dw.dim_brand b            ON b.brand_sk = t.brand_sk
JOIN dw.dim_product_category c ON c.category_sk = t.category_sk
WHERE NOT EXISTS (SELECT 1 FROM dw.dim_product d WHERE d.product_id = t.product_id AND d.is_current);

-- @step: product_conformed_names
-- Brand and category names follow each version's own keys (renames are Type 1).
UPDATE dw.dim_product d
SET brand_name = b.brand_name, is_generic_brand = b.is_generic,
    category_name = c.category_name, category_level_1 = c.level_1, category_level_2 = c.level_2,
    category_level_3 = c.level_3, category_path = c.category_path,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM dw.dim_brand b, dw.dim_product_category c
WHERE b.brand_sk = d.brand_sk
  AND c.category_sk = d.category_sk
  AND d.product_sk > 0
  AND (d.brand_name, d.is_generic_brand, d.category_name, d.category_level_1, d.category_level_2,
       d.category_level_3, d.category_path)
      IS DISTINCT FROM (b.brand_name, b.is_generic, c.category_name, c.level_1, c.level_2,
                        c.level_3, c.category_path);
