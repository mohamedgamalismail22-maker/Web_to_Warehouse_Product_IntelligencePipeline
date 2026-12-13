-- =============================================================================
-- 42_fact_product_lists.sql
-- fact_product_list_price (effective-dated price versions), and the two
-- current-state coverage facts fact_store_assortment and fact_supplier_catalog
-- (keyed by the current dimension versions; rows no longer in the ERP are
-- removed because these facts describe the present only).
-- Parameters: batch_id, business_date
-- =============================================================================

-- @step: list_price_upsert
INSERT INTO dw.fact_product_list_price (
    product_sk, valid_from_date_key, valid_to_date_key, product_id, valid_from, valid_to, list_price,
    previous_list_price, price_change_pct, is_current_price, is_deleted_in_source, etl_batch_id
)
WITH pp AS (
    SELECT p.product_id, p.valid_from, p.list_price,
           lead(p.valid_from) OVER w  AS next_from,
           lag(p.list_price) OVER w   AS prev_price
    FROM stg.product_price p
    WINDOW w AS (PARTITION BY p.product_id ORDER BY p.valid_from)
)
SELECT COALESCE(dp.product_sk, -1),
       etl.date_key(pp.valid_from),
       etl.date_key(COALESCE(pp.next_from - 1, DATE '9999-12-31')),
       pp.product_id, pp.valid_from,
       COALESCE(pp.next_from - 1, DATE '9999-12-31'),
       pp.list_price, pp.prev_price,
       CASE WHEN pp.prev_price > 0 THEN round((pp.list_price - pp.prev_price) / pp.prev_price * 100, 2) END,
       (pp.valid_from <= CAST(:business_date AS date)
        AND (pp.next_from IS NULL OR pp.next_from > CAST(:business_date AS date))),
       false, CAST(:batch_id AS bigint)
FROM pp
LEFT JOIN dw.dim_product dp ON dp.product_id = pp.product_id
                           AND pp.valid_from BETWEEN dp.valid_from AND dp.valid_to
ON CONFLICT (product_id, valid_from) DO UPDATE SET
    product_sk = EXCLUDED.product_sk,
    valid_from_date_key = EXCLUDED.valid_from_date_key,
    valid_to_date_key = EXCLUDED.valid_to_date_key,
    valid_to = EXCLUDED.valid_to,
    list_price = EXCLUDED.list_price,
    previous_list_price = EXCLUDED.previous_list_price,
    price_change_pct = EXCLUDED.price_change_pct,
    is_current_price = EXCLUDED.is_current_price,
    is_deleted_in_source = EXCLUDED.is_deleted_in_source,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_product_list_price.product_sk, dw.fact_product_list_price.valid_from_date_key,
    dw.fact_product_list_price.valid_to_date_key, dw.fact_product_list_price.valid_to,
    dw.fact_product_list_price.list_price, dw.fact_product_list_price.previous_list_price,
    dw.fact_product_list_price.price_change_pct, dw.fact_product_list_price.is_current_price,
    dw.fact_product_list_price.is_deleted_in_source
) IS DISTINCT FROM (
    EXCLUDED.product_sk, EXCLUDED.valid_from_date_key, EXCLUDED.valid_to_date_key, EXCLUDED.valid_to,
    EXCLUDED.list_price, EXCLUDED.previous_list_price, EXCLUDED.price_change_pct, EXCLUDED.is_current_price,
    EXCLUDED.is_deleted_in_source
);

-- @step: list_price_flag_deleted
UPDATE dw.fact_product_list_price f
SET is_deleted_in_source = true, etl_batch_id = :batch_id, dw_updated_at = now()
WHERE NOT f.is_deleted_in_source
  AND NOT EXISTS (SELECT 1 FROM stg.product_price s WHERE s.product_id = f.product_id AND s.valid_from = f.valid_from);

-- @step: store_assortment_upsert
INSERT INTO dw.fact_store_assortment (
    store_sk, product_sk, shelf_location, reorder_level, reorder_qty, is_active, etl_batch_id
)
SELECT ds.store_sk, dp.product_sk, sp.shelf_location, sp.reorder_level, sp.reorder_qty, sp.is_active,
       CAST(:batch_id AS bigint)
FROM stg.store_product sp
JOIN dw.dim_store ds   ON ds.store_id = sp.store_id AND ds.is_current
JOIN dw.dim_product dp ON dp.product_id = sp.product_id AND dp.is_current
ON CONFLICT (store_sk, product_sk) DO UPDATE SET
    shelf_location = EXCLUDED.shelf_location,
    reorder_level = EXCLUDED.reorder_level,
    reorder_qty = EXCLUDED.reorder_qty,
    is_active = EXCLUDED.is_active,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_store_assortment.shelf_location, dw.fact_store_assortment.reorder_level,
    dw.fact_store_assortment.reorder_qty, dw.fact_store_assortment.is_active
) IS DISTINCT FROM (
    EXCLUDED.shelf_location, EXCLUDED.reorder_level, EXCLUDED.reorder_qty, EXCLUDED.is_active
);

-- @step: store_assortment_remove_stale
DELETE FROM dw.fact_store_assortment f
WHERE NOT EXISTS (
    SELECT 1
    FROM stg.store_product sp
    JOIN dw.dim_store ds   ON ds.store_id = sp.store_id AND ds.is_current
    JOIN dw.dim_product dp ON dp.product_id = sp.product_id AND dp.is_current
    WHERE ds.store_sk = f.store_sk AND dp.product_sk = f.product_sk);

-- @step: supplier_catalog_upsert
INSERT INTO dw.fact_supplier_catalog (
    supplier_sk, product_sk, is_preferred, etl_batch_id
)
SELECT su.supplier_sk, dp.product_sk, sp.is_preferred, CAST(:batch_id AS bigint)
FROM stg.supplier_product sp
JOIN dw.dim_supplier su ON su.supplier_id = sp.supplier_id
JOIN dw.dim_product dp  ON dp.product_id = sp.product_id AND dp.is_current
ON CONFLICT (supplier_sk, product_sk) DO UPDATE SET
    is_preferred = EXCLUDED.is_preferred,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_supplier_catalog.is_preferred
) IS DISTINCT FROM (
    EXCLUDED.is_preferred
);

-- @step: supplier_catalog_remove_stale
DELETE FROM dw.fact_supplier_catalog f
WHERE NOT EXISTS (
    SELECT 1
    FROM stg.supplier_product sp
    JOIN dw.dim_supplier su ON su.supplier_id = sp.supplier_id
    JOIN dw.dim_product dp  ON dp.product_id = sp.product_id AND dp.is_current
    WHERE su.supplier_sk = f.supplier_sk AND dp.product_sk = f.product_sk);
