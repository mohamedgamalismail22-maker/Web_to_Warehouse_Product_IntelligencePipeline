-- =============================================================================
-- 46_fact_coverage.sql
-- fact_product_coverage_snapshot for the business date (rebuilt for that day).
-- Universe:
--   * every ERP product with a version valid on the business date, joined to
--     its confirmed market product when there is one       -> 'ERP:<product_id>'
--   * every currently listed market product WITHOUT a confirmed ERP match
--                                                          -> 'WEB:<market_product_key>'
-- catalog_presence (where the product is known)
--   BOTH            in the ERP and currently listed on a manufacturer website
--   ERP_ONLY        in the ERP, not (or no longer) listed on the scraped websites
--   VARIANT_CARRIED web SKU not in the ERP, but an active ERP product of the same
--                   variant family is (colour / region variant)
--   WEB_ONLY        on the web only: a potential new product
-- availability_status (can a store sell it today), mutually exclusive:
--   NOT_IN_ERP | VARIANT_IN_ERP | ERP_INACTIVE | IN_STOCK (on hand > 0 in any
--   store) | NOT_RANGED (active, no active store listing) | OUT_OF_STOCK
-- Sales measures count revenue orders only (dim_order_profile.is_revenue).
-- Parameters: batch_id, business_date
-- =============================================================================

-- @step: coverage_clear_day
DELETE FROM dw.fact_product_coverage_snapshot
WHERE snapshot_date_key = etl.date_key(CAST(:business_date AS date));

-- @step: coverage_build_day
INSERT INTO dw.fact_product_coverage_snapshot (
    snapshot_date_key, product_sk, market_product_sk, universe_key, catalog_presence, availability_status,
    is_on_web, is_in_erp, is_carried, is_erp_active, web_listing_count, min_web_price, erp_list_price,
    stores_ranged_count, stores_in_stock_count, on_hand_qty, on_hand_value, units_sold_90d, net_sales_90d,
    etl_batch_id)
WITH bd AS (
    SELECT CAST(:business_date AS date) AS d, etl.date_key(CAST(:business_date AS date)) AS k
), erp AS (
    SELECT p.product_id, p.product_sk, p.is_active
    FROM dw.dim_product p, bd
    WHERE p.product_sk > 0 AND bd.d BETWEEN p.valid_from AND p.valid_to
), conf AS (
    SELECT b.product_id, b.market_product_sk
    FROM dw.bridge_product_match b, bd
    WHERE b.match_status = 'CONFIRMED' AND bd.d BETWEEN b.valid_from AND b.valid_to
), listing AS (
    SELECT l.market_product_sk, count(*) AS listing_count, min(l.web_price) AS min_price
    FROM dw.fact_web_listing_snapshot l
    JOIN dw.dim_market_product m ON m.market_product_sk = l.market_product_sk
                                AND l.scrape_batch_sk = m.last_seen_scrape_sk
    GROUP BY l.market_product_sk
), ranged AS (
    SELECT sp.product_id, count(*) AS stores
    FROM stg.store_product sp
    JOIN stg.store s ON s.store_id = sp.store_id
    WHERE sp.is_active AND s.is_active
    GROUP BY sp.product_id
), stock AS (
    SELECT dp.product_id,
           count(*) FILTER (WHERE f.closing_qty > 0)           AS stores_in_stock,
           sum(GREATEST(f.closing_qty, 0))                     AS on_hand,
           sum(f.closing_value) FILTER (WHERE f.closing_qty > 0) AS on_hand_value
    FROM dw.fact_inventory_daily_snapshot f
    JOIN dw.dim_product dp ON dp.product_sk = f.product_sk
    JOIN bd ON f.snapshot_date_key = bd.k
    GROUP BY dp.product_id
), sales AS (
    SELECT dp.product_id, sum(f.quantity) AS units, sum(f.net_amount_ex_vat) AS net_sales
    FROM dw.fact_sales_line f
    JOIN dw.dim_order_profile op ON op.order_profile_sk = f.order_profile_sk AND op.is_revenue
    JOIN dw.dim_product dp       ON dp.product_sk = f.product_sk
    JOIN bd ON f.order_date_key BETWEEN etl.date_key(bd.d - 89) AND bd.k
    WHERE NOT f.is_deleted_in_source
    GROUP BY dp.product_id
), price AS (
    SELECT lp.product_id, lp.list_price
    FROM dw.fact_product_list_price lp, bd
    WHERE NOT lp.is_deleted_in_source AND bd.d BETWEEN lp.valid_from AND lp.valid_to
), erp_rows AS (
    SELECT 'ERP:' || e.product_id                                       AS universe_key,
           e.product_sk,
           COALESCE(c.market_product_sk, -2)                            AS market_product_sk,
           COALESCE(m.is_currently_listed, false)                       AS is_on_web,
           true                                                         AS is_in_erp,
           e.is_active                                                  AS is_carried,
           e.is_active                                                  AS is_erp_active,
           COALESCE(CASE WHEN m.is_currently_listed THEN li.listing_count END, 0) AS web_listing_count,
           CASE WHEN m.is_currently_listed THEN li.min_price END         AS min_web_price,
           pr.list_price                                                AS erp_list_price,
           COALESCE(r.stores, 0)                                        AS stores_ranged,
           COALESCE(st.stores_in_stock, 0)                              AS stores_in_stock,
           COALESCE(st.on_hand, 0)                                      AS on_hand,
           st.on_hand_value,
           COALESCE(sa.units, 0)                                        AS units,
           COALESCE(sa.net_sales, 0)                                    AS net_sales,
           CASE WHEN COALESCE(m.is_currently_listed, false) THEN 'BOTH' ELSE 'ERP_ONLY' END AS catalog_presence,
           CASE WHEN NOT e.is_active THEN 'ERP_INACTIVE'
                WHEN COALESCE(st.on_hand, 0) > 0 THEN 'IN_STOCK'
                WHEN COALESCE(r.stores, 0) = 0 THEN 'NOT_RANGED'
                ELSE 'OUT_OF_STOCK' END                                 AS availability_status
    FROM erp e
    LEFT JOIN conf c                  ON c.product_id = e.product_id
    LEFT JOIN dw.dim_market_product m ON m.market_product_sk = c.market_product_sk
    LEFT JOIN listing li              ON li.market_product_sk = c.market_product_sk
    LEFT JOIN price pr                ON pr.product_id = e.product_id
    LEFT JOIN ranged r                ON r.product_id = e.product_id
    LEFT JOIN stock st                ON st.product_id = e.product_id
    LEFT JOIN sales sa                ON sa.product_id = e.product_id
), web_rows AS (
    SELECT 'WEB:' || m.market_product_key                               AS universe_key,
           -2::bigint                                                   AS product_sk,
           m.market_product_sk,
           true                                                         AS is_on_web,
           false                                                        AS is_in_erp,
           (m.erp_presence_status = 'VARIANT_IN_ERP' AND m.is_carried)  AS is_carried,
           false                                                        AS is_erp_active,
           COALESCE(li.listing_count, 0)                                AS web_listing_count,
           li.min_price                                                 AS min_web_price,
           NULL::numeric                                                AS erp_list_price,
           0 AS stores_ranged, 0 AS stores_in_stock, 0 AS on_hand, NULL::numeric AS on_hand_value,
           0 AS units, 0 AS net_sales,
           CASE WHEN m.erp_presence_status = 'VARIANT_IN_ERP' AND m.is_carried
                THEN 'VARIANT_CARRIED' ELSE 'WEB_ONLY' END              AS catalog_presence,
           CASE WHEN m.erp_presence_status = 'VARIANT_IN_ERP' AND m.is_carried
                THEN 'VARIANT_IN_ERP' ELSE 'NOT_IN_ERP' END             AS availability_status
    FROM dw.dim_market_product m
    LEFT JOIN listing li ON li.market_product_sk = m.market_product_sk
    WHERE m.market_product_sk > 0
      AND m.is_currently_listed
      AND NOT EXISTS (SELECT 1 FROM conf c WHERE c.market_product_sk = m.market_product_sk)
)
SELECT bd.k, u.product_sk, u.market_product_sk, u.universe_key, u.catalog_presence, u.availability_status,
       u.is_on_web, u.is_in_erp, u.is_carried, u.is_erp_active, u.web_listing_count, u.min_web_price,
       u.erp_list_price, u.stores_ranged, u.stores_in_stock, u.on_hand, u.on_hand_value, u.units, u.net_sales,
       CAST(:batch_id AS bigint)
FROM (SELECT * FROM erp_rows UNION ALL SELECT * FROM web_rows) u, bd;
