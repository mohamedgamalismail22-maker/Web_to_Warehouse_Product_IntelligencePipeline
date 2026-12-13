-- =============================================================================
-- reconciliation.sql
-- Post-load verification: staging (= the ERP and CSV of this run) against the
-- warehouse. Every step returns rows: check_name, severity, passed,
-- failed_count, total_count, details. Stored in etl.dq_result (group
-- RECONCILIATION). Any failed ERROR check marks the batch FAILED.
-- Parameters: business_date, tolerance, top_n, min_score
-- =============================================================================

-- @step: rec_sales_lines
WITH s AS (SELECT count(*) AS n, COALESCE(sum(quantity), 0) AS q, COALESCE(sum(line_total_incl_vat), 0) AS amt
           FROM stg.sales_order_line),
     d AS (SELECT count(*) AS n, COALESCE(sum(quantity), 0) AS q, COALESCE(sum(line_total_incl_vat), 0) AS amt
           FROM dw.fact_sales_line WHERE NOT is_deleted_in_source)
SELECT 'rec_fact_sales_line' AS check_name, 'ERROR' AS severity,
       s.n = d.n AND s.q = d.q AND abs(s.amt - d.amt) <= CAST(:tolerance AS numeric) AS passed,
       abs(s.n - d.n) AS failed_count, s.n AS total_count,
       format('rows %s/%s, quantity %s/%s, line_total_incl_vat %s/%s (staging/warehouse)', s.n, d.n, s.q, d.q, s.amt, d.amt) AS details
FROM s, d;

-- @step: rec_sales_orders
WITH s AS (SELECT count(*) AS n, COALESCE(sum(delivery_fee), 0) AS fee FROM stg.sales_order),
     d AS (SELECT count(*) AS n, COALESCE(sum(delivery_fee), 0) AS fee FROM dw.fact_sales_order WHERE NOT is_deleted_in_source)
SELECT 'rec_fact_sales_order', 'ERROR', s.n = d.n AND abs(s.fee - d.fee) <= CAST(:tolerance AS numeric),
       abs(s.n - d.n), s.n, format('rows %s/%s, delivery_fee %s/%s', s.n, d.n, s.fee, d.fee)
FROM s, d;

-- @step: rec_sales_payments
WITH s AS (SELECT count(*) AS n, COALESCE(sum(amount), 0) AS amt FROM stg.order_payment),
     d AS (SELECT count(*) AS n, COALESCE(sum(amount), 0) AS amt FROM dw.fact_sales_payment WHERE NOT is_deleted_in_source)
SELECT 'rec_fact_sales_payment', 'ERROR', s.n = d.n AND abs(s.amt - d.amt) <= CAST(:tolerance AS numeric),
       abs(s.n - d.n), s.n, format('rows %s/%s, amount %s/%s', s.n, d.n, s.amt, d.amt)
FROM s, d;

-- @step: rec_po_lines
WITH s AS (SELECT count(*) AS n, COALESCE(sum(ordered_qty), 0) AS q FROM stg.purchase_order_line),
     d AS (SELECT count(*) AS n, COALESCE(sum(ordered_qty), 0) AS q FROM dw.fact_purchase_order_line WHERE NOT is_deleted_in_source)
SELECT 'rec_fact_purchase_order_line', 'ERROR', s.n = d.n AND s.q = d.q,
       abs(s.n - d.n), s.n, format('rows %s/%s, ordered_qty %s/%s', s.n, d.n, s.q, d.q)
FROM s, d;

-- @step: rec_grn_lines
WITH s AS (SELECT count(*) AS n, COALESCE(sum(received_qty), 0) AS q FROM stg.goods_receipt_line),
     d AS (SELECT count(*) AS n, COALESCE(sum(received_qty), 0) AS q FROM dw.fact_goods_receipt_line WHERE NOT is_deleted_in_source)
SELECT 'rec_fact_goods_receipt_line', 'ERROR', s.n = d.n AND s.q = d.q,
       abs(s.n - d.n), s.n, format('rows %s/%s, received_qty %s/%s', s.n, d.n, s.q, d.q)
FROM s, d;

-- @step: rec_ap_invoices
WITH s AS (SELECT count(*) AS n, COALESCE(sum(amount_incl_vat), 0) AS amt FROM stg.ap_invoice),
     d AS (SELECT count(*) AS n, COALESCE(sum(amount_incl_vat), 0) AS amt FROM dw.fact_ap_invoice WHERE NOT is_deleted_in_source)
SELECT 'rec_fact_ap_invoice', 'ERROR', s.n = d.n AND abs(s.amt - d.amt) <= CAST(:tolerance AS numeric),
       abs(s.n - d.n), s.n, format('rows %s/%s, amount_incl_vat %s/%s', s.n, d.n, s.amt, d.amt)
FROM s, d;

-- @step: rec_ap_payments
WITH s AS (SELECT count(*) AS n, COALESCE(sum(amount), 0) AS amt FROM stg.ap_payment),
     d AS (SELECT count(*) AS n, COALESCE(sum(amount), 0) AS amt FROM dw.fact_ap_payment WHERE NOT is_deleted_in_source)
SELECT 'rec_fact_ap_payment', 'ERROR', s.n = d.n AND abs(s.amt - d.amt) <= CAST(:tolerance AS numeric),
       abs(s.n - d.n), s.n, format('rows %s/%s, amount %s/%s', s.n, d.n, s.amt, d.amt)
FROM s, d;

-- @step: rec_movements
WITH s AS (SELECT count(*) AS n, COALESCE(sum(qty_delta), 0) AS q FROM stg.stock_movement),
     d AS (SELECT count(*) AS n, COALESCE(sum(qty_delta), 0) AS q FROM dw.fact_inventory_movement WHERE NOT is_deleted_in_source)
SELECT 'rec_fact_inventory_movement', 'ERROR', s.n = d.n AND s.q = d.q,
       abs(s.n - d.n), s.n, format('rows %s/%s, qty_delta %s/%s', s.n, d.n, s.q, d.q)
FROM s, d;

-- @step: rec_list_prices
WITH s AS (SELECT count(*) AS n FROM stg.product_price),
     d AS (SELECT count(*) AS n FROM dw.fact_product_list_price WHERE NOT is_deleted_in_source)
SELECT 'rec_fact_product_list_price', 'ERROR', s.n = d.n, abs(s.n - d.n), s.n, format('rows %s/%s', s.n, d.n)
FROM s, d;

-- @step: rec_assortment
WITH s AS (SELECT count(*) AS n FROM stg.store_product), d AS (SELECT count(*) AS n FROM dw.fact_store_assortment)
SELECT 'rec_fact_store_assortment', 'ERROR', s.n = d.n, abs(s.n - d.n), s.n, format('rows %s/%s', s.n, d.n)
FROM s, d;

-- @step: rec_supplier_catalog
WITH s AS (SELECT count(*) AS n FROM stg.supplier_product), d AS (SELECT count(*) AS n FROM dw.fact_supplier_catalog)
SELECT 'rec_fact_supplier_catalog', 'ERROR', s.n = d.n, abs(s.n - d.n), s.n, format('rows %s/%s', s.n, d.n)
FROM s, d;

-- @step: rec_inventory_snapshot
-- Closing quantity on the business date must equal the sum of all movements.
WITH s AS (
    SELECT store_id, product_id, sum(qty_delta) AS q
    FROM stg.stock_movement
    WHERE movement_date <= CAST(:business_date AS date)
    GROUP BY store_id, product_id
), d AS (
    SELECT ds.store_id, dp.product_id, f.closing_qty AS q
    FROM dw.fact_inventory_daily_snapshot f
    JOIN dw.dim_store ds   ON ds.store_sk = f.store_sk
    JOIN dw.dim_product dp ON dp.product_sk = f.product_sk
    WHERE f.snapshot_date_key = etl.date_key(CAST(:business_date AS date))
)
SELECT 'rec_inventory_snapshot_closing_qty', 'ERROR',
       count(*) FILTER (WHERE s.q IS DISTINCT FROM d.q) = 0,
       count(*) FILTER (WHERE s.q IS DISTINCT FROM d.q), count(*),
       'store/product pairs whose closing quantity on the business date differs from the movement total'
FROM s FULL JOIN d ON d.store_id = s.store_id AND d.product_id = s.product_id;

-- @step: rec_current_dimensions
SELECT 'rec_dimension_' || x.dim AS check_name, 'ERROR' AS severity, x.s = x.d, abs(x.s - x.d), x.s,
       format('current rows %s, staging rows %s', x.d, x.s)
FROM (
    SELECT 'product' AS dim, (SELECT count(*) FROM stg.product) AS s,
           (SELECT count(*) FROM dw.dim_product WHERE is_current AND product_sk > 0) AS d
    UNION ALL SELECT 'store', (SELECT count(*) FROM stg.store),
           (SELECT count(*) FROM dw.dim_store WHERE is_current AND store_sk > 0)
    UNION ALL SELECT 'customer', (SELECT count(*) FROM stg.customer),
           (SELECT count(*) FROM dw.dim_customer WHERE is_current AND customer_sk > 0)
    UNION ALL SELECT 'employee', (SELECT count(*) FROM stg.employee),
           (SELECT count(*) FROM dw.dim_employee WHERE is_current AND employee_sk > 0)
    UNION ALL SELECT 'product_category', (SELECT count(*) FROM stg.product_category),
           (SELECT count(*) FROM dw.dim_product_category c
             WHERE c.category_sk > 0 AND EXISTS (SELECT 1 FROM stg.product_category s WHERE s.category_id = c.category_id))
    UNION ALL SELECT 'brand_erp', (SELECT count(*) FROM stg.brand),
           (SELECT count(*) FROM dw.dim_brand WHERE is_in_erp AND brand_sk > 0)
) x;

-- @step: rec_unknown_members
-- Facts pointing at the Unknown member (-1) mean a failed dimension lookup.
SELECT 'rec_unknown_keys_' || x.fact AS check_name, 'WARN' AS severity, x.n = 0, x.n, x.total,
       'rows using an Unknown (-1) dimension key'
FROM (
    SELECT 'fact_sales_line' AS fact,
           count(*) FILTER (WHERE product_sk = -1 OR store_sk = -1 OR customer_sk = -1 OR sales_rep_sk = -1
                              OR channel_sk = -1 OR campaign_sk = -1 OR order_profile_sk = -1
                              OR order_date_key = -1) AS n, count(*) AS total
    FROM dw.fact_sales_line
    UNION ALL
    SELECT 'fact_purchase_order_line',
           count(*) FILTER (WHERE product_sk = -1 OR supplier_sk = -1 OR ship_to_store_sk = -1), count(*)
    FROM dw.fact_purchase_order_line
    UNION ALL
    SELECT 'fact_inventory_movement',
           count(*) FILTER (WHERE product_sk = -1 OR store_sk = -1), count(*)
    FROM dw.fact_inventory_movement
    UNION ALL
    SELECT 'fact_ap_invoice',
           count(*) FILTER (WHERE supplier_sk = -1 OR store_sk = -1), count(*)
    FROM dw.fact_ap_invoice
) x;

-- @step: rec_market_every_sku_loaded
-- Every listing of the current CSV must exist in dim_market_product.
SELECT 'rec_market_every_csv_sku_in_dim_market_product' AS check_name, 'ERROR' AS severity,
       count(*) FILTER (WHERE m.market_product_sk IS NULL) = 0,
       count(*) FILTER (WHERE m.market_product_sk IS NULL), count(*),
       'int.web_product listings without a dim_market_product row'
FROM int.web_product w
LEFT JOIN dw.dim_market_product m ON m.market_product_key = w.market_product_key;

-- @step: rec_market_listings_loaded
SELECT 'rec_market_listings_in_fact' AS check_name, 'ERROR' AS severity,
       (SELECT count(*) FROM int.web_product) =
       (SELECT count(*) FROM dw.fact_web_listing_snapshot l
          JOIN dw.dim_scrape_batch b ON b.scrape_batch_sk = l.scrape_batch_sk
          JOIN int.scrape_file f ON f.file_sha256 = b.file_sha256),
       abs((SELECT count(*) FROM int.web_product) -
           (SELECT count(*) FROM dw.fact_web_listing_snapshot l
              JOIN dw.dim_scrape_batch b ON b.scrape_batch_sk = l.scrape_batch_sk
              JOIN int.scrape_file f ON f.file_sha256 = b.file_sha256)),
       (SELECT count(*) FROM int.web_product),
       'listings of the current file in fact_web_listing_snapshot';

-- @step: rec_market_rows_accounted
SELECT 'rec_market_csv_rows_accounted' AS check_name, 'ERROR' AS severity,
       f.rows_read = f.rows_rejected + (SELECT COALESCE(sum(raw_row_count), 0) FROM int.web_product),
       abs(f.rows_read - f.rows_rejected - (SELECT COALESCE(sum(raw_row_count), 0) FROM int.web_product)),
       f.rows_read,
       format('rows read %s = rejected %s + rows behind listings %s', f.rows_read, f.rows_rejected,
              (SELECT COALESCE(sum(raw_row_count), 0) FROM int.web_product))
FROM int.scrape_file f;

-- @step: rec_market_raw_archived
SELECT 'rec_market_raw_rows_archived' AS check_name, 'ERROR' AS severity,
       count(*) FILTER (WHERE a.file_sha256 IS NULL) = 0,
       count(*) FILTER (WHERE a.file_sha256 IS NULL), count(*),
       'raw CSV rows missing from int.web_product_raw_archive'
FROM stg.web_product_raw r
LEFT JOIN int.web_product_raw_archive a ON a.file_sha256 = r.file_sha256 AND a.source_row_number = r.source_row_number;

-- @step: rec_market_one_confirmed_match
SELECT 'rec_market_one_confirmed_match_per_side' AS check_name, 'ERROR' AS severity,
       (SELECT count(*) FROM (SELECT market_product_sk FROM dw.bridge_product_match
                               WHERE is_current AND match_status = 'CONFIRMED'
                               GROUP BY market_product_sk HAVING count(*) > 1) a)
     + (SELECT count(*) FROM (SELECT product_id FROM dw.bridge_product_match
                               WHERE is_current AND match_status = 'CONFIRMED'
                               GROUP BY product_id HAVING count(*) > 1) b) = 0,
       (SELECT count(*) FROM (SELECT market_product_sk FROM dw.bridge_product_match
                               WHERE is_current AND match_status = 'CONFIRMED'
                               GROUP BY market_product_sk HAVING count(*) > 1) a)
     + (SELECT count(*) FROM (SELECT product_id FROM dw.bridge_product_match
                               WHERE is_current AND match_status = 'CONFIRMED'
                               GROUP BY product_id HAVING count(*) > 1) b),
       (SELECT count(*) FROM dw.bridge_product_match WHERE is_current AND match_status = 'CONFIRMED'),
       'market or ERP products with more than one current confirmed match';

-- @step: rec_market_presence_consistent
SELECT 'rec_market_presence_matches_bridge' AS check_name, 'ERROR' AS severity,
       count(*) FILTER (WHERE (m.erp_presence_status IN ('IN_ERP_ACTIVE', 'IN_ERP_INACTIVE')) <> (b.product_id IS NOT NULL)) = 0,
       count(*) FILTER (WHERE (m.erp_presence_status IN ('IN_ERP_ACTIVE', 'IN_ERP_INACTIVE')) <> (b.product_id IS NOT NULL)),
       count(*),
       'market products whose presence status disagrees with the current confirmed match'
FROM dw.dim_market_product m
LEFT JOIN dw.bridge_product_match b ON b.market_product_sk = m.market_product_sk
                                   AND b.is_current AND b.match_status = 'CONFIRMED'
WHERE m.market_product_sk > 0;

-- @step: rec_coverage_universe
WITH bd AS (SELECT CAST(:business_date AS date) AS d)
SELECT 'rec_coverage_universe_complete' AS check_name, 'ERROR' AS severity,
       c.n = e.n + w.n, abs(c.n - e.n - w.n), e.n + w.n,
       format('coverage rows %s = ERP products %s + listed market products without a confirmed match %s', c.n, e.n, w.n)
FROM (SELECT count(*) AS n FROM dw.fact_product_coverage_snapshot, bd
       WHERE snapshot_date_key = etl.date_key(bd.d)) c,
     (SELECT count(*) AS n FROM dw.dim_product p, bd
       WHERE p.product_sk > 0 AND bd.d BETWEEN p.valid_from AND p.valid_to) e,
     (SELECT count(*) AS n FROM dw.dim_market_product m, bd
       WHERE m.market_product_sk > 0 AND m.is_currently_listed
         AND NOT EXISTS (SELECT 1 FROM dw.bridge_product_match b
                          WHERE b.market_product_sk = m.market_product_sk AND b.match_status = 'CONFIRMED'
                            AND bd.d BETWEEN b.valid_from AND b.valid_to)) w;

-- @step: rec_similarity_rules
SELECT 'rec_similarity_top_n_and_min_score' AS check_name, 'ERROR' AS severity,
       count(*) FILTER (WHERE similarity_score < CAST(:min_score AS numeric)
                           OR similarity_rank > CAST(:top_n AS integer)) = 0,
       count(*) FILTER (WHERE similarity_score < CAST(:min_score AS numeric)
                           OR similarity_rank > CAST(:top_n AS integer)),
       count(*),
       'similarity pairs below the minimum score or beyond the top N'
FROM dw.fact_product_similarity;

-- @step: rec_market_unmapped_categories
SELECT 'market_products_with_category' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE category_sk = -1) = 0,
       count(*) FILTER (WHERE category_sk = -1), count(*),
       'listed market products without a category: add their key to seed/web_category_map.csv'
FROM dw.dim_market_product
WHERE market_product_sk > 0 AND is_currently_listed;

-- @step: rec_market_candidates
SELECT 'market_match_candidates_to_review' AS check_name, 'WARN' AS severity,
       count(*) = 0, count(*), (SELECT count(*) FROM dw.dim_market_product WHERE market_product_sk > 0),
       'market products with a CANDIDATE match: confirm or reject in seed/product_match_override.csv'
FROM dw.dim_market_product
WHERE erp_presence_status = 'CANDIDATE';

-- @step: rec_market_price_outliers
SELECT 'market_matched_price_within_50pct' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE abs(price_index - 1) > 0.5) = 0,
       count(*) FILTER (WHERE abs(price_index - 1) > 0.5), count(*),
       'matched listings whose web price differs more than 50% from the ERP list price (check the match)'
FROM dw.fact_web_listing_snapshot l
JOIN dw.dim_scrape_batch b ON b.scrape_batch_sk = l.scrape_batch_sk
JOIN int.scrape_file f     ON f.file_sha256 = b.file_sha256
WHERE l.price_index IS NOT NULL;
