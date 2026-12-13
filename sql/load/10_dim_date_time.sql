-- =============================================================================
-- 10_dim_date_time.sql
-- Extends dim_date to cover every date found in staging (one year before the
-- earliest, two years after the latest, and the business date).
-- dim_time is static and seeded by 08_seed_date_time_unknown.sql.
-- Parameters: business_date, fiscal_start_month
-- =============================================================================

-- @step: dim_date_extend
WITH all_dates AS (
    SELECT CAST(:business_date AS date) AS d
    UNION ALL SELECT min(order_ts)::date FROM stg.sales_order
    UNION ALL SELECT max(order_ts)::date FROM stg.sales_order
    UNION ALL SELECT min(po_date) FROM stg.purchase_order
    UNION ALL SELECT max(po_date) FROM stg.purchase_order
    UNION ALL SELECT min(expected_delivery_date) FROM stg.purchase_order_line
    UNION ALL SELECT max(expected_delivery_date) FROM stg.purchase_order_line
    UNION ALL SELECT min(received_date) FROM stg.goods_receipt
    UNION ALL SELECT max(received_date) FROM stg.goods_receipt
    UNION ALL SELECT min(invoice_date) FROM stg.ap_invoice
    UNION ALL SELECT max(COALESCE(due_date, invoice_date + 365)) FROM stg.ap_invoice
    UNION ALL SELECT min(payment_date) FROM stg.ap_payment
    UNION ALL SELECT max(payment_date) FROM stg.ap_payment
    UNION ALL SELECT min(movement_date) FROM stg.stock_movement
    UNION ALL SELECT max(movement_date) FROM stg.stock_movement
    UNION ALL SELECT min(valid_from) FROM stg.product_price
    UNION ALL SELECT max(valid_from) FROM stg.product_price
    UNION ALL SELECT min(start_date) FROM stg.campaign
    UNION ALL SELECT max(end_date) FROM stg.campaign
    UNION ALL SELECT min(opened_date) FROM stg.store
    UNION ALL SELECT min(scrape_date) FROM int.scrape_file
    UNION ALL SELECT max(scrape_date) FROM int.scrape_file
)
SELECT etl.populate_dim_date(
           (min(d) - 365)::date,
           (max(d) + 730)::date,
           CAST(:fiscal_start_month AS integer)) AS rows_added
FROM all_dates
WHERE d IS NOT NULL AND d > DATE '1900-01-01' AND d < DATE '9999-01-01';
