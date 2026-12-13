-- =============================================================================
-- 43_fact_inventory_movement.sql
-- fact_inventory_movement: one row per ERP stock movement (RECEIPT +, SALE -).
-- Parameters: batch_id
-- =============================================================================

-- @step: movement_rebuild_request
-- Before the upsert: the earliest day touched by a new, changed or removed
-- movement (old and new date both count). 44 rebuilds the snapshot from there.
WITH src AS (
    SELECT s.movement_id, s.movement_date, s.store_id, s.product_id, s.movement_type, s.qty_delta, s.unit_cost
    FROM stg.stock_movement s
), dw_mv AS (
    SELECT f.movement_id,
           CASE WHEN f.movement_date_key > 0
                THEN to_date(f.movement_date_key::text, 'YYYYMMDD') END AS movement_date,
           ds.store_id, dp.product_id, f.movement_type, f.qty_delta, f.unit_cost
    FROM dw.fact_inventory_movement f
    LEFT JOIN dw.dim_store ds   ON ds.store_sk = f.store_sk
    LEFT JOIN dw.dim_product dp ON dp.product_sk = f.product_sk
    WHERE NOT f.is_deleted_in_source
), diff AS (
    SELECT s.movement_date AS new_date, d.movement_date AS old_date
    FROM src s
    FULL JOIN dw_mv d ON d.movement_id = s.movement_id
    WHERE s.movement_id IS NULL
       OR d.movement_id IS NULL
       OR (s.movement_date, s.store_id, s.product_id, s.movement_type, s.qty_delta, s.unit_cost)
          IS DISTINCT FROM
          (d.movement_date, d.store_id, d.product_id, d.movement_type, d.qty_delta, d.unit_cost)
)
INSERT INTO etl.inventory_rebuild_request (batch_id, rebuild_from, movements_changed)
SELECT CAST(:batch_id AS bigint),
       COALESCE(LEAST(min(old_date), min(new_date)), DATE '1900-01-01'),
       count(*)
FROM diff
HAVING count(*) > 0;

-- @step: movement_upsert
INSERT INTO dw.fact_inventory_movement (
    movement_date_key, store_sk, product_sk, movement_id, movement_type, source_document_no, grn_line_id,
    order_line_id, qty_delta, qty_in, qty_out, unit_cost, value_delta, is_deleted_in_source, etl_batch_id
)
SELECT etl.date_key(m.movement_date),
       COALESCE(ds.store_sk, -1),
       COALESCE(dp.product_sk, -1),
       m.movement_id, m.movement_type,
       COALESCE(g.grn_number, o.order_number),
       m.grn_line_id, m.order_line_id,
       m.qty_delta,
       GREATEST(m.qty_delta, 0),
       GREATEST(-m.qty_delta, 0),
       m.unit_cost,
       round(m.qty_delta * m.unit_cost, 2),
       false, CAST(:batch_id AS bigint)
FROM stg.stock_movement m
LEFT JOIN stg.goods_receipt_line gl ON gl.grn_line_id = m.grn_line_id
LEFT JOIN stg.goods_receipt g       ON g.grn_id = gl.grn_id
LEFT JOIN stg.sales_order_line sl   ON sl.order_line_id = m.order_line_id
LEFT JOIN stg.sales_order o         ON o.order_id = sl.order_id
LEFT JOIN dw.dim_store ds           ON ds.store_id = m.store_id
                                   AND m.movement_date BETWEEN ds.valid_from AND ds.valid_to
LEFT JOIN dw.dim_product dp         ON dp.product_id = m.product_id
                                   AND m.movement_date BETWEEN dp.valid_from AND dp.valid_to
ON CONFLICT (movement_id) DO UPDATE SET
    movement_date_key = EXCLUDED.movement_date_key,
    store_sk = EXCLUDED.store_sk,
    product_sk = EXCLUDED.product_sk,
    movement_type = EXCLUDED.movement_type,
    source_document_no = EXCLUDED.source_document_no,
    grn_line_id = EXCLUDED.grn_line_id,
    order_line_id = EXCLUDED.order_line_id,
    qty_delta = EXCLUDED.qty_delta,
    qty_in = EXCLUDED.qty_in,
    qty_out = EXCLUDED.qty_out,
    unit_cost = EXCLUDED.unit_cost,
    value_delta = EXCLUDED.value_delta,
    is_deleted_in_source = EXCLUDED.is_deleted_in_source,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_inventory_movement.movement_date_key, dw.fact_inventory_movement.store_sk,
    dw.fact_inventory_movement.product_sk, dw.fact_inventory_movement.movement_type,
    dw.fact_inventory_movement.source_document_no, dw.fact_inventory_movement.grn_line_id,
    dw.fact_inventory_movement.order_line_id, dw.fact_inventory_movement.qty_delta,
    dw.fact_inventory_movement.qty_in, dw.fact_inventory_movement.qty_out,
    dw.fact_inventory_movement.unit_cost, dw.fact_inventory_movement.value_delta,
    dw.fact_inventory_movement.is_deleted_in_source
) IS DISTINCT FROM (
    EXCLUDED.movement_date_key, EXCLUDED.store_sk, EXCLUDED.product_sk, EXCLUDED.movement_type,
    EXCLUDED.source_document_no, EXCLUDED.grn_line_id, EXCLUDED.order_line_id, EXCLUDED.qty_delta,
    EXCLUDED.qty_in, EXCLUDED.qty_out, EXCLUDED.unit_cost, EXCLUDED.value_delta,
    EXCLUDED.is_deleted_in_source
);

-- @step: movement_flag_deleted
UPDATE dw.fact_inventory_movement f
SET is_deleted_in_source = true, etl_batch_id = :batch_id, dw_updated_at = now()
WHERE NOT f.is_deleted_in_source
  AND NOT EXISTS (SELECT 1 FROM stg.stock_movement s WHERE s.movement_id = f.movement_id);
