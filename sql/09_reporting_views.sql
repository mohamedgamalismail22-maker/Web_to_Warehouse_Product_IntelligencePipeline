-- =============================================================================
-- 09_reporting_views.sql
-- Business-facing views in schema rpt. Run as dw_etl. Re-runnable.
-- Revenue rule: only order statuses flagged is_revenue in dim_order_profile
-- (REVENUE_STATUSES setting, default "Completed") count as revenue.
-- =============================================================================

-- ---------------------------------------------------------- sales detail ---
CREATE OR REPLACE VIEW rpt.v_sales_line AS
SELECT f.order_line_id,
       f.order_id,
       f.order_number,
       f.line_no,
       d.full_date            AS order_date,
       d.year_num,
       d.month_num,
       d.year_month,
       d.fiscal_year,
       d.fiscal_quarter,
       t.hour_num             AS order_hour,
       t.day_part,
       s.store_code,
       s.store_name,
       s.governorate_name     AS store_governorate,
       s.city                 AS store_city,
       ch.channel_name,
       ch.is_online,
       c.customer_code,
       c.governorate_name     AS customer_governorate,
       e.full_name            AS sales_rep,
       e.home_store_name      AS sales_rep_home_store,
       p.product_id,
       p.product_code,
       p.manufacturer_sku,
       p.product_name,
       p.brand_name,
       p.category_level_1,
       p.category_level_2,
       p.category_level_3,
       p.category_name,
       cp.campaign_name,
       cp.campaign_family,
       op.order_status,
       op.delivery_method,
       op.is_revenue,
       f.discount_type,
       f.quantity,
       f.unit_list_price,
       f.gross_amount,
       f.discount_pct,
       f.discount_amount,
       f.unit_price_net,
       f.net_amount_ex_vat,
       f.vat_rate,
       f.vat_amount,
       f.line_total_incl_vat,
       f.unit_cost,
       f.cost_amount,
       f.gross_profit
FROM dw.fact_sales_line f
JOIN dw.dim_date d            ON d.date_key = f.order_date_key
JOIN dw.dim_time t            ON t.time_key = f.order_time_key
JOIN dw.dim_store s           ON s.store_sk = f.store_sk
JOIN dw.dim_sales_channel ch  ON ch.channel_sk = f.channel_sk
JOIN dw.dim_customer c        ON c.customer_sk = f.customer_sk
JOIN dw.dim_employee e        ON e.employee_sk = f.sales_rep_sk
JOIN dw.dim_product p         ON p.product_sk = f.product_sk
JOIN dw.dim_campaign cp       ON cp.campaign_sk = f.campaign_sk
JOIN dw.dim_order_profile op  ON op.order_profile_sk = f.order_profile_sk
WHERE NOT f.is_deleted_in_source;

-- ------------------------------------------------------------ sales orders ---
CREATE OR REPLACE VIEW rpt.v_sales_order AS
SELECT f.order_id,
       f.order_number,
       d.full_date            AS order_date,
       d.year_month,
       s.store_code,
       s.store_name,
       ch.channel_name,
       c.customer_code,
       e.full_name            AS sales_rep,
       op.order_status,
       op.delivery_method,
       op.is_revenue,
       f.line_count,
       f.total_quantity,
       f.merchandise_total_incl_vat,
       f.delivery_fee,
       f.order_total,
       f.net_amount_ex_vat,
       f.vat_amount,
       f.cost_amount,
       f.gross_profit,
       f.paid_amount,
       f.payment_count,
       f.payment_balance
FROM dw.fact_sales_order f
JOIN dw.dim_date d            ON d.date_key = f.order_date_key
JOIN dw.dim_store s           ON s.store_sk = f.store_sk
JOIN dw.dim_sales_channel ch  ON ch.channel_sk = f.channel_sk
JOIN dw.dim_customer c        ON c.customer_sk = f.customer_sk
JOIN dw.dim_employee e        ON e.employee_sk = f.sales_rep_sk
JOIN dw.dim_order_profile op  ON op.order_profile_sk = f.order_profile_sk
WHERE NOT f.is_deleted_in_source;

-- ------------------------------------------------- revenue (Completed only) ---
CREATE OR REPLACE VIEW rpt.v_revenue_daily AS
SELECT d.full_date                         AS order_date,
       d.year_month,
       d.fiscal_year,
       s.store_code,
       s.store_name,
       ch.channel_name,
       count(DISTINCT f.order_id)          AS orders,
       sum(f.quantity)                     AS units,
       sum(f.gross_amount)                 AS gross_amount_incl_vat,
       sum(f.discount_amount)              AS discount_amount,
       sum(f.line_total_incl_vat)          AS sales_incl_vat,
       sum(f.vat_amount)                   AS vat_amount,
       sum(f.net_amount_ex_vat)            AS net_sales_ex_vat,
       sum(f.cost_amount)                  AS cost_amount,
       sum(f.gross_profit)                 AS gross_profit,
       round(100 * sum(f.gross_profit) / NULLIF(sum(f.net_amount_ex_vat), 0), 2) AS gross_margin_pct
FROM dw.fact_sales_line f
JOIN dw.dim_order_profile op  ON op.order_profile_sk = f.order_profile_sk AND op.is_revenue
JOIN dw.dim_date d            ON d.date_key = f.order_date_key
JOIN dw.dim_store s           ON s.store_sk = f.store_sk
JOIN dw.dim_sales_channel ch  ON ch.channel_sk = f.channel_sk
WHERE NOT f.is_deleted_in_source
GROUP BY d.full_date, d.year_month, d.fiscal_year, s.store_code, s.store_name, ch.channel_name;

-- ------------------------------------------------------ inventory position ---
CREATE OR REPLACE VIEW rpt.v_inventory_position AS
WITH last_day AS (
    SELECT max(snapshot_date_key) AS date_key FROM dw.fact_inventory_daily_snapshot
)
SELECT d.full_date           AS snapshot_date,
       s.store_code,
       s.store_name,
       p.product_code,
       p.manufacturer_sku,
       p.product_name,
       p.brand_name,
       p.category_name,
       f.closing_qty         AS on_hand_qty,
       f.unit_cost_used,
       f.closing_value       AS on_hand_value,
       f.reorder_level,
       f.is_ranged,
       f.is_below_reorder,
       f.is_out_of_stock
FROM dw.fact_inventory_daily_snapshot f
JOIN last_day                ON f.snapshot_date_key = last_day.date_key
JOIN dw.dim_date d           ON d.date_key = f.snapshot_date_key
JOIN dw.dim_store s          ON s.store_sk = f.store_sk
JOIN dw.dim_product p        ON p.product_sk = f.product_sk;

-- ---------------------------------------------------------------- AP ageing ---
CREATE OR REPLACE VIEW rpt.v_ap_ageing AS
SELECT su.supplier_name,
       f.invoice_number,
       f.grn_number,
       f.po_number,
       di.full_date                AS invoice_date,
       dd.full_date                AS due_date,
       f.is_due_date_imputed,
       f.amount_incl_vat,
       f.paid_amount,
       f.outstanding_amount,
       f.source_payment_status,
       f.derived_payment_status,
       CASE WHEN dd.full_date IS NULL THEN NULL ELSE current_date - dd.full_date END AS days_overdue,
       CASE WHEN dd.full_date IS NULL                THEN 'No due date'
            WHEN current_date <= dd.full_date        THEN 'Not due'
            WHEN current_date - dd.full_date <= 30   THEN '1-30'
            WHEN current_date - dd.full_date <= 60   THEN '31-60'
            WHEN current_date - dd.full_date <= 90   THEN '61-90'
            ELSE '90+' END                                                  AS ageing_bucket
FROM dw.fact_ap_invoice f
JOIN dw.dim_supplier su ON su.supplier_sk = f.supplier_sk
JOIN dw.dim_date di     ON di.date_key = f.invoice_date_key
JOIN dw.dim_date dd     ON dd.date_key = f.due_date_key
WHERE NOT f.is_deleted_in_source
  AND f.outstanding_amount > 0.005;

-- ------------------------------------------------- supplier delivery (OTIF) ---
CREATE OR REPLACE VIEW rpt.v_supplier_delivery AS
SELECT su.supplier_name,
       count(*)                                                        AS po_lines,
       sum(f.ordered_qty)                                              AS ordered_qty,
       sum(f.received_qty)                                             AS received_qty,
       round(100.0 * sum(LEAST(f.received_qty, f.ordered_qty)) / NULLIF(sum(f.ordered_qty), 0), 2) AS fill_rate_pct,
       count(*) FILTER (WHERE f.is_fully_received)                     AS fully_received_lines,
       count(*) FILTER (WHERE f.is_on_time)                            AS on_time_lines,
       round(100.0 * count(*) FILTER (WHERE f.is_on_time)
             / NULLIF(count(*) FILTER (WHERE f.is_on_time IS NOT NULL), 0), 2) AS on_time_pct,
       round(avg(f.days_to_first_receipt), 1)                          AS avg_days_to_first_receipt,
       round(avg(f.days_late) FILTER (WHERE f.is_fully_received), 1)   AS avg_days_late
FROM dw.fact_purchase_order_line f
JOIN dw.dim_supplier su ON su.supplier_sk = f.supplier_sk
WHERE NOT f.is_deleted_in_source
GROUP BY su.supplier_name;

-- ------------------------------------------------------- customers (masked) ---
CREATE OR REPLACE VIEW rpt.v_customer AS
SELECT c.customer_id,
       c.customer_code,
       c.full_name,
       left(c.phone_e164, 6) || repeat('*', GREATEST(length(c.phone_e164) - 8, 0)) || right(c.phone_e164, 2) AS phone_masked,
       c.governorate_name
FROM dw.dim_customer c
WHERE c.is_current AND c.customer_sk > 0;

-- ----------------------------------------- product universe (latest snapshot) ---
CREATE OR REPLACE VIEW rpt.v_product_universe AS
WITH last_day AS (
    SELECT max(snapshot_date_key) AS date_key FROM dw.fact_product_coverage_snapshot
)
SELECT d.full_date                                                          AS snapshot_date,
       f.universe_key,
       f.catalog_presence,
       f.availability_status,
       f.is_on_web,
       f.is_in_erp,
       f.is_carried,
       f.is_erp_active,
       CASE WHEN f.product_sk > 0 THEN p.product_name     ELSE m.display_name     END AS product_name,
       CASE WHEN f.product_sk > 0 THEN p.manufacturer_sku ELSE m.manufacturer_sku END AS manufacturer_sku,
       CASE WHEN f.product_sk > 0 THEN p.product_code     END                         AS product_code,
       CASE WHEN f.market_product_sk > 0 THEN m.market_product_key END                AS market_product_key,
       CASE WHEN f.product_sk > 0 THEN p.brand_name       ELSE m.brand_name       END AS brand_name,
       CASE WHEN f.product_sk > 0 THEN p.category_level_1 ELSE m.category_level_1 END AS category_level_1,
       CASE WHEN f.product_sk > 0 THEN p.category_level_2 ELSE m.category_level_2 END AS category_level_2,
       CASE WHEN f.product_sk > 0 THEN p.category_level_3 ELSE m.category_level_3 END AS category_level_3,
       CASE WHEN f.product_sk > 0 THEN p.category_name    ELSE m.category_name    END AS category_name,
       CASE WHEN f.product_sk > 0 THEN p.variant_family   ELSE m.variant_family   END AS variant_family,
       m.erp_presence_status                                                          AS web_erp_presence_status,
       f.web_listing_count,
       f.min_web_price,
       f.erp_list_price,
       f.stores_ranged_count,
       f.stores_in_stock_count,
       f.on_hand_qty,
       f.on_hand_value,
       f.units_sold_90d,
       f.net_sales_90d,
       CASE WHEN f.market_product_sk > 0 THEN m.product_url END                       AS product_url
FROM dw.fact_product_coverage_snapshot f
JOIN last_day                 ON f.snapshot_date_key = last_day.date_key
JOIN dw.dim_date d            ON d.date_key = f.snapshot_date_key
JOIN dw.dim_product p         ON p.product_sk = f.product_sk
JOIN dw.dim_market_product m  ON m.market_product_sk = f.market_product_sk;

-- ------------------------------------------- web-only products (opportunities) ---
-- Products listed on manufacturer websites that the ERP does not carry, not
-- even as a colour or region variant. CANDIDATE rows need a match review.
CREATE OR REPLACE VIEW rpt.v_web_only_products AS
SELECT m.market_product_sk,
       m.market_product_key,
       m.manufacturer_sku,
       m.display_name,
       m.brand_name,
       b.is_in_erp                                   AS brand_in_erp,
       m.category_level_1,
       m.category_level_2,
       m.category_level_3,
       m.category_name,
       m.category_mapping_method,
       m.web_category,
       m.erp_presence_status,
       (m.erp_presence_status = 'CANDIDATE')         AS needs_match_review,
       m.variant_family,
       m.color,
       m.capacity_value,
       m.capacity_unit,
       m.is_inverter,
       m.warranty_years,
       m.country_of_origin,
       m.net_width_mm,
       m.net_depth_mm,
       m.net_height_mm,
       m.net_weight_kg,
       m.spec_completeness_pct,
       m.dimension_quality,
       m.dq_flags,
       ll.latest_web_price,
       ll.listing_count,
       ll.sites,
       sb.scrape_date                                AS latest_scrape_date,
       m.first_seen_date,
       m.last_seen_date,
       m.product_url,
       m.image_url
FROM dw.dim_market_product m
JOIN dw.dim_brand b ON b.brand_sk = m.brand_sk
LEFT JOIN dw.dim_scrape_batch sb ON sb.scrape_batch_sk = m.last_seen_scrape_sk
LEFT JOIN LATERAL (
    SELECT min(l.web_price)                           AS latest_web_price,
           count(*)                                   AS listing_count,
           string_agg(DISTINCT ws.site_name, ', ')    AS sites
    FROM dw.fact_web_listing_snapshot l
    JOIN dw.dim_web_source ws ON ws.web_source_sk = l.web_source_sk
    WHERE l.market_product_sk = m.market_product_sk
      AND l.scrape_batch_sk = m.last_seen_scrape_sk
) ll ON true
WHERE m.market_product_sk > 0
  AND m.is_currently_listed
  AND m.erp_presence_status IN ('NOT_IN_ERP', 'CANDIDATE');

-- --------------------------------------------- market gap by brand and category ---
CREATE OR REPLACE VIEW rpt.v_market_gap_by_category AS
WITH last_day AS (
    SELECT max(snapshot_date_key) AS date_key FROM dw.fact_product_coverage_snapshot
), u AS (
    SELECT CASE WHEN f.product_sk > 0 THEN p.brand_name       ELSE m.brand_name       END AS brand_name,
           CASE WHEN f.product_sk > 0 THEN p.category_level_1 ELSE m.category_level_1 END AS category_level_1,
           CASE WHEN f.product_sk > 0 THEN p.category_level_2 ELSE m.category_level_2 END AS category_level_2,
           CASE WHEN f.product_sk > 0 THEN p.category_level_3 ELSE m.category_level_3 END AS category_level_3,
           CASE WHEN f.product_sk > 0 THEN p.category_name    ELSE m.category_name    END AS category_name,
           f.catalog_presence,
           f.availability_status,
           f.is_carried,
           f.erp_list_price,
           f.min_web_price
    FROM dw.fact_product_coverage_snapshot f
    JOIN last_day                ON f.snapshot_date_key = last_day.date_key
    JOIN dw.dim_product p        ON p.product_sk = f.product_sk
    JOIN dw.dim_market_product m ON m.market_product_sk = f.market_product_sk
)
SELECT brand_name,
       category_level_1,
       category_level_2,
       category_level_3,
       category_name,
       count(*) FILTER (WHERE is_carried AND catalog_presence IN ('BOTH', 'ERP_ONLY'))  AS carried_products,
       count(*) FILTER (WHERE catalog_presence = 'VARIANT_CARRIED')                    AS carried_variants,
       count(*) FILTER (WHERE catalog_presence = 'WEB_ONLY')                           AS web_only_products,
       count(*) FILTER (WHERE availability_status = 'IN_STOCK')                        AS in_stock_products,
       min(erp_list_price) FILTER (WHERE is_carried AND catalog_presence IN ('BOTH', 'ERP_ONLY')) AS min_carried_list_price,
       max(erp_list_price) FILTER (WHERE is_carried AND catalog_presence IN ('BOTH', 'ERP_ONLY')) AS max_carried_list_price,
       min(min_web_price)  FILTER (WHERE catalog_presence = 'WEB_ONLY')                AS min_web_only_price,
       max(min_web_price)  FILTER (WHERE catalog_presence = 'WEB_ONLY')                AS max_web_only_price
FROM u
GROUP BY brand_name, category_level_1, category_level_2, category_level_3, category_name;

-- ------------------------------------------------------- similar products ---
CREATE OR REPLACE VIEW rpt.v_similar_products AS
SELECT m.market_product_key,
       m.manufacturer_sku      AS web_sku,
       m.display_name          AS web_product,
       m.brand_name            AS web_brand,
       m.erp_presence_status,
       c.category_name,
       f.similarity_rank,
       f.similarity_score,
       p.product_code,
       p.manufacturer_sku      AS erp_sku,
       p.product_name          AS erp_product,
       p.brand_name            AS erp_brand,
       f.web_price,
       f.erp_list_price,
       f.price_diff,
       f.price_diff_pct,
       f.capacity_diff_pct,
       f.score_brand,
       f.score_capacity,
       f.score_price,
       f.score_variant,
       f.score_features,
       f.is_same_brand,
       f.is_same_variant_family,
       d.full_date             AS computed_date
FROM dw.fact_product_similarity f
JOIN dw.dim_market_product m   ON m.market_product_sk = f.market_product_sk
JOIN dw.dim_product p          ON p.product_sk = f.product_sk
JOIN dw.dim_product_category c ON c.category_sk = f.category_sk
JOIN dw.dim_date d             ON d.date_key = f.computed_date_key;

-- -------------------------------------------- web vs ERP price (matched only) ---
CREATE OR REPLACE VIEW rpt.v_web_price_comparison AS
SELECT d.full_date        AS scrape_date,
       ws.site_name,
       m.manufacturer_sku AS web_sku,
       p.product_code,
       p.product_name,
       p.brand_name,
       p.category_name,
       f.web_price,
       f.erp_list_price,
       f.price_gap,
       f.price_index,
       f.erp_presence_status,
       f.match_method,
       f.listing_url
FROM dw.fact_web_listing_snapshot f
JOIN dw.dim_date d            ON d.date_key = f.snapshot_date_key
JOIN dw.dim_web_source ws     ON ws.web_source_sk = f.web_source_sk
JOIN dw.dim_market_product m  ON m.market_product_sk = f.market_product_sk
JOIN dw.dim_product p         ON p.product_sk = f.product_sk
WHERE f.product_sk > 0;
