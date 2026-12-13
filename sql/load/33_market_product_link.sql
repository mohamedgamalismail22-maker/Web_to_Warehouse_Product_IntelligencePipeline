-- =============================================================================
-- 33_market_product_link.sql
-- Refreshes the "effective" columns of dim_market_product from the current
-- bridge decisions:
--   erp_presence_status  IN_ERP_ACTIVE / IN_ERP_INACTIVE (confirmed match),
--                        VARIANT_IN_ERP (only a variant is in the ERP),
--                        CANDIDATE (needs review), NOT_IN_ERP (web-only)
--   is_carried           confirmed match that is active, or at least one
--                        active ERP product in the same variant family
--   brand                ERP brand for confirmed matches, else the web brand
--   category             ERP category (confirmed), variant's ERP category,
--                        mapped category (manual / learned), else Unknown (-1)
--   display_name         ERP product name for confirmed matches, else the
--                        cleaned web name
-- Parameters: batch_id
-- =============================================================================

-- @step: link_stage
CREATE TEMP TABLE tmp_link ON COMMIT DROP AS
WITH conf AS (
    SELECT b.market_product_sk, b.product_id, b.match_method, b.match_confidence
    FROM dw.bridge_product_match b
    WHERE b.is_current AND b.match_status = 'CONFIRMED'
), var AS (
    SELECT b.market_product_sk,
           array_agg(b.product_id ORDER BY b.product_id)                                AS variant_ids,
           bool_or(p.is_active)                                                         AS any_active,
           mode() WITHIN GROUP (ORDER BY p.category_sk) FILTER (WHERE p.category_sk > 0) AS variant_category_sk
    FROM dw.bridge_product_match b
    JOIN dw.dim_product p ON p.product_id = b.product_id AND p.is_current
    WHERE b.is_current AND b.match_status = 'VARIANT'
    GROUP BY b.market_product_sk
), cand AS (
    SELECT DISTINCT b.market_product_sk
    FROM dw.bridge_product_match b
    WHERE b.is_current AND b.match_status = 'CANDIDATE'
)
SELECT m.market_product_sk,
       c.product_id                                                    AS erp_product_id,
       CASE WHEN c.product_id IS NOT NULL THEN c.match_method
            WHEN v.variant_ids IS NOT NULL THEN 'VARIANT_FAMILY' END   AS match_method,
       CASE WHEN c.product_id IS NOT NULL THEN c.match_confidence
            WHEN v.variant_ids IS NOT NULL THEN 0.80 END::numeric(3,2)  AS match_confidence,
       v.variant_ids,
       CASE WHEN c.product_id IS NOT NULL
                 THEN CASE WHEN p.is_active THEN 'IN_ERP_ACTIVE' ELSE 'IN_ERP_INACTIVE' END
            WHEN v.variant_ids IS NOT NULL THEN 'VARIANT_IN_ERP'
            WHEN cd.market_product_sk IS NOT NULL THEN 'CANDIDATE'
            ELSE 'NOT_IN_ERP' END                                      AS erp_presence_status,
       CASE WHEN c.product_id IS NOT NULL THEN COALESCE(p.is_active, false)
            WHEN v.variant_ids IS NOT NULL THEN COALESCE(v.any_active, false)
            ELSE false END                                             AS is_carried,
       CASE WHEN c.product_id IS NOT NULL AND p.brand_sk > 0 THEN p.brand_sk
            ELSE m.web_brand_sk END                                    AS brand_sk,
       CASE WHEN c.product_id IS NOT NULL AND p.category_sk > 0 THEN p.category_sk
            WHEN v.variant_category_sk IS NOT NULL THEN v.variant_category_sk
            WHEN cat.category_sk IS NOT NULL THEN cat.category_sk
            ELSE -1 END                                                AS category_sk,
       CASE WHEN c.product_id IS NOT NULL AND p.category_sk > 0 THEN 'ERP_MATCH'
            WHEN v.variant_category_sk IS NOT NULL THEN 'ERP_VARIANT'
            WHEN cat.category_sk IS NOT NULL THEN map.mapping_source
            ELSE 'UNMAPPED' END                                        AS category_mapping_method,
       COALESCE(CASE WHEN c.product_id IS NOT NULL THEN p.product_name END, m.web_display_name) AS display_name
FROM dw.dim_market_product m
LEFT JOIN conf c                       ON c.market_product_sk = m.market_product_sk
LEFT JOIN dw.dim_product p             ON p.product_id = c.product_id AND p.is_current
LEFT JOIN var v                        ON v.market_product_sk = m.market_product_sk
LEFT JOIN cand cd                      ON cd.market_product_sk = m.market_product_sk
LEFT JOIN int.web_category_map map     ON map.category_map_key = m.category_map_key
LEFT JOIN dw.dim_product_category cat  ON cat.category_id = map.category_id
WHERE m.market_product_sk > 0;

-- @step: link_update
UPDATE dw.dim_market_product m
SET erp_product_id          = l.erp_product_id,
    match_method            = l.match_method,
    match_confidence        = l.match_confidence,
    variant_erp_product_ids = l.variant_ids,
    erp_presence_status     = l.erp_presence_status,
    is_carried              = l.is_carried,
    brand_sk                = l.brand_sk,
    brand_name              = b.brand_name,
    category_sk             = l.category_sk,
    category_name           = c.category_name,
    category_level_1        = c.level_1,
    category_level_2        = c.level_2,
    category_level_3        = c.level_3,
    category_path           = c.category_path,
    category_mapping_method = l.category_mapping_method,
    display_name            = l.display_name,
    etl_batch_id            = :batch_id,
    dw_updated_at           = now()
FROM tmp_link l
JOIN dw.dim_brand b            ON b.brand_sk = l.brand_sk
JOIN dw.dim_product_category c ON c.category_sk = l.category_sk
WHERE m.market_product_sk = l.market_product_sk
  AND (m.erp_product_id, m.match_method, m.match_confidence, m.variant_erp_product_ids, m.erp_presence_status,
       m.is_carried, m.brand_sk, m.brand_name, m.category_sk, m.category_name, m.category_level_1,
       m.category_level_2, m.category_level_3, m.category_path, m.category_mapping_method, m.display_name)
      IS DISTINCT FROM
      (l.erp_product_id, l.match_method, l.match_confidence, l.variant_ids, l.erp_presence_status,
       l.is_carried, l.brand_sk, b.brand_name, l.category_sk, c.category_name, c.level_1,
       c.level_2, c.level_3, c.category_path, l.category_mapping_method, l.display_name);
