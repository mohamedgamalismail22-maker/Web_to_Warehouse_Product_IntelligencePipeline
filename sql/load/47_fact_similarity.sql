-- =============================================================================
-- 47_fact_similarity.sql
-- fact_product_similarity: for every currently listed market product without
-- a confirmed ERP match (web-only, candidate or variant), the most similar
-- ACTIVE ERP products in the same conformed category. Rebuilt every run.
--
-- Score (0-100), every part stored:
--   brand           30  same brand_sk
--   capacity        25  full within 5 %, linear to 0 at 25 %; same unit only
--   price           20  full within 5 %, linear to 0 at 30 %; web price vs the
--                       ERP product's current list price (both VAT-inclusive)
--   variant family  15  same variant_family (e.g. SJ-GV73J-RD vs SJ-GV73J-BK)
--   features        10  5 if the inverter flag agrees, 5 if the colour agrees
-- ERP product specs (capacity, inverter, colour) come from its confirmed
-- market product; ERP products without a web listing still compete on brand,
-- price, variant family and category.
-- Keeps the top_n pairs per market product with a score >= min_score.
-- Parameters: batch_id, business_date, top_n, min_score
-- =============================================================================

-- @step: similarity_clear
DELETE FROM dw.fact_product_similarity;

-- @step: similarity_build
INSERT INTO dw.fact_product_similarity (
    computed_date_key, market_product_sk, product_sk, category_sk, similarity_rank, similarity_score,
    score_brand, score_capacity, score_price, score_variant, score_features, web_price, erp_list_price,
    price_diff, price_diff_pct, capacity_diff_pct, is_same_brand, is_same_variant_family, etl_batch_id)
WITH bd AS (
    SELECT CAST(:business_date AS date) AS d
), listing AS (
    SELECT l.market_product_sk, min(l.web_price) AS web_price
    FROM dw.fact_web_listing_snapshot l
    JOIN dw.dim_market_product m ON m.market_product_sk = l.market_product_sk
                                AND l.scrape_batch_sk = m.last_seen_scrape_sk
    GROUP BY l.market_product_sk
), mkt AS (
    SELECT m.market_product_sk, m.brand_sk, m.category_sk, m.variant_family, m.capacity_value,
           m.capacity_unit, m.is_inverter, lower(m.color) AS color, li.web_price
    FROM dw.dim_market_product m
    LEFT JOIN listing li ON li.market_product_sk = m.market_product_sk
    WHERE m.market_product_sk > 0
      AND m.is_currently_listed
      AND m.category_sk > 0
      AND m.erp_presence_status IN ('NOT_IN_ERP', 'CANDIDATE', 'VARIANT_IN_ERP')
), price AS (
    SELECT lp.product_id, lp.list_price
    FROM dw.fact_product_list_price lp, bd
    WHERE NOT lp.is_deleted_in_source AND bd.d BETWEEN lp.valid_from AND lp.valid_to
), erp AS (
    SELECT p.product_sk, p.product_id, p.brand_sk, p.category_sk, p.variant_family, pr.list_price,
           em.capacity_value, em.capacity_unit, em.is_inverter, lower(em.color) AS color
    FROM dw.dim_product p
    LEFT JOIN price pr                     ON pr.product_id = p.product_id
    LEFT JOIN dw.bridge_product_match b    ON b.product_id = p.product_id AND b.is_current
                                          AND b.match_status = 'CONFIRMED'
    LEFT JOIN dw.dim_market_product em    ON em.market_product_sk = b.market_product_sk
    WHERE p.is_current AND p.product_sk > 0 AND p.is_active AND p.category_sk > 0
), pairs AS (
    SELECT m.market_product_sk, e.product_sk, m.category_sk, m.web_price, e.list_price,
           (m.brand_sk > 0 AND m.brand_sk = e.brand_sk)                                AS same_brand,
           (m.variant_family IS NOT NULL AND m.variant_family = e.variant_family)       AS same_family,
           CASE WHEN m.capacity_value > 0 AND e.capacity_value > 0 AND m.capacity_unit = e.capacity_unit
                THEN abs(m.capacity_value - e.capacity_value) / e.capacity_value END   AS cap_diff,
           CASE WHEN m.web_price > 0 AND e.list_price > 0
                THEN abs(m.web_price - e.list_price) / e.list_price END                AS price_diff_rel,
           CASE WHEN m.is_inverter IS NOT NULL AND m.is_inverter = e.is_inverter THEN 5 ELSE 0 END
         + CASE WHEN m.color IS NOT NULL AND m.color = e.color THEN 5 ELSE 0 END     AS features
    FROM mkt m
    JOIN erp e ON e.category_sk = m.category_sk
), scored AS (
    SELECT p.*,
           CASE WHEN p.same_brand THEN 30 ELSE 0 END                                   AS s_brand,
           COALESCE(round(25 * LEAST(GREATEST((0.25 - p.cap_diff) / 0.20, 0), 1), 2), 0) AS s_capacity,
           COALESCE(round(20 * LEAST(GREATEST((0.30 - p.price_diff_rel) / 0.25, 0), 1), 2), 0) AS s_price,
           CASE WHEN p.same_family THEN 15 ELSE 0 END                                  AS s_variant
    FROM pairs p
), ranked AS (
    SELECT s.*,
           s.s_brand + s.s_capacity + s.s_price + s.s_variant + s.features AS total,
           row_number() OVER (PARTITION BY s.market_product_sk
                              ORDER BY s.s_brand + s.s_capacity + s.s_price + s.s_variant + s.features DESC,
                                       s.price_diff_rel NULLS LAST, s.product_sk) AS rn
    FROM scored s
    WHERE s.s_brand + s.s_capacity + s.s_price + s.s_variant + s.features >= CAST(:min_score AS numeric)
)
SELECT etl.date_key(bd.d), r.market_product_sk, r.product_sk, r.category_sk, r.rn, r.total,
       r.s_brand, r.s_capacity, r.s_price, r.s_variant, r.features,
       r.web_price, r.list_price, r.web_price - r.list_price,
       round(100 * (r.web_price - r.list_price) / NULLIF(r.list_price, 0), 2),
       round(100 * r.cap_diff, 2),
       r.same_brand, r.same_family, CAST(:batch_id AS bigint)
FROM ranked r, bd
WHERE r.rn <= CAST(:top_n AS integer);
