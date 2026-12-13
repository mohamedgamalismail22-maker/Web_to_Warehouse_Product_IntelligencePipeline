-- =============================================================================
-- 18_dim_order_profile.sql  (junk dimension)
-- One row per order status x delivery method pair that occurs. is_revenue is
-- refreshed from the REVENUE_STATUSES setting on every run (case-insensitive).
-- Parameters: batch_id, revenue_statuses (lower-case text array)
-- =============================================================================

-- @step: order_profile_insert
INSERT INTO dw.dim_order_profile (order_status, delivery_method, is_revenue, etl_batch_id)
SELECT DISTINCT o.status, COALESCE(o.delivery_method, '(none)'), false, CAST(:batch_id AS bigint)
FROM stg.sales_order o
ON CONFLICT (order_status, delivery_method) DO NOTHING;

-- @step: order_profile_revenue_flag
UPDATE dw.dim_order_profile d
SET is_revenue = (lower(btrim(d.order_status)) = ANY (CAST(:revenue_statuses AS text[]))),
    etl_batch_id = :batch_id, dw_updated_at = now()
WHERE d.order_profile_sk > 0
  AND d.is_revenue IS DISTINCT FROM (lower(btrim(d.order_status)) = ANY (CAST(:revenue_statuses AS text[])));
