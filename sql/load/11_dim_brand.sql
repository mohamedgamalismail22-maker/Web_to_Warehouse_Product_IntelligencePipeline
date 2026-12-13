-- =============================================================================
-- 11_dim_brand.sql
-- Conformed brand dimension: ERP brands (keyed by brand_id) plus brands seen
-- only on manufacturer websites (keyed by brand_name_norm, brand_id NULL).
-- A web-only brand that later appears in the ERP is linked, not duplicated.
-- Parameters: batch_id
-- =============================================================================

-- @step: brand_stage
CREATE TEMP TABLE tmp_brand ON COMMIT DROP AS
SELECT b.brand_id,
       b.brand_name,
       upper(regexp_replace(btrim(b.brand_name), '\s+', ' ', 'g')) AS brand_name_norm,
       b.is_generic
FROM stg.brand b;

-- @step: brand_update_erp
UPDATE dw.dim_brand d
SET brand_name      = t.brand_name,
    brand_name_norm = t.brand_name_norm,
    is_generic      = t.is_generic,
    is_in_erp       = true,
    etl_batch_id    = :batch_id,
    dw_updated_at   = now()
FROM tmp_brand t
WHERE d.brand_id = t.brand_id
  AND (d.brand_name, d.brand_name_norm, d.is_generic, d.is_in_erp)
      IS DISTINCT FROM (t.brand_name, t.brand_name_norm, t.is_generic, true)
  AND NOT EXISTS (SELECT 1 FROM dw.dim_brand o
                  WHERE o.brand_name_norm = t.brand_name_norm AND o.brand_sk <> d.brand_sk);

-- @step: brand_link_web_brand_to_erp
UPDATE dw.dim_brand d
SET brand_id      = t.brand_id,
    brand_name    = t.brand_name,
    is_generic    = t.is_generic,
    is_in_erp     = true,
    etl_batch_id  = :batch_id,
    dw_updated_at = now()
FROM tmp_brand t
WHERE d.brand_id IS NULL
  AND d.brand_name_norm = t.brand_name_norm
  AND NOT EXISTS (SELECT 1 FROM dw.dim_brand o WHERE o.brand_id = t.brand_id);

-- @step: brand_insert_erp
INSERT INTO dw.dim_brand (brand_id, brand_name, brand_name_norm, is_generic, is_in_erp, first_seen_source, etl_batch_id)
SELECT t.brand_id, t.brand_name, t.brand_name_norm, t.is_generic, true, 'ERP', :batch_id
FROM tmp_brand t
WHERE NOT EXISTS (SELECT 1 FROM dw.dim_brand d WHERE d.brand_id = t.brand_id)
ON CONFLICT (brand_name_norm) DO NOTHING;

-- @step: brand_mark_removed_from_erp
UPDATE dw.dim_brand d
SET is_in_erp = false, etl_batch_id = :batch_id, dw_updated_at = now()
WHERE d.brand_sk > 0
  AND d.is_in_erp
  AND NOT EXISTS (SELECT 1 FROM tmp_brand t WHERE t.brand_id = d.brand_id);

-- @step: brand_insert_web_only
INSERT INTO dw.dim_brand (brand_id, brand_name, brand_name_norm, is_generic, is_in_erp, first_seen_source, etl_batch_id)
SELECT DISTINCT NULL::integer, initcap(w.brand_name_norm), w.brand_name_norm, false, false, 'WEB', CAST(:batch_id AS bigint)
FROM int.web_product w
WHERE NOT EXISTS (SELECT 1 FROM dw.dim_brand d WHERE d.brand_name_norm = w.brand_name_norm)
ON CONFLICT (brand_name_norm) DO NOTHING;
