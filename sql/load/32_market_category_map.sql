-- =============================================================================
-- 32_market_category_map.sql
-- Resolves int.web_category_map: manual rows from seed/web_category_map.csv
-- first (the last row wins for a repeated key), then rows learned from
-- confirmed matches for keys without a manual row. A key is learned when at
-- least learn_threshold of its confirmed products share one ERP category.
-- Parameters: batch_id, learn_threshold
-- =============================================================================

-- @step: category_map_reset
TRUNCATE TABLE int.web_category_map;

-- @step: category_map_manual
INSERT INTO int.web_category_map (category_map_key, category_id, mapping_source, confidence, matched_sku_count,
                                  notes, etl_batch_id)
SELECT DISTINCT ON (s.category_map_key)
       s.category_map_key, COALESCE(c1.category_id, c2.category_id), 'MANUAL', 1.000, NULL, s.notes, :batch_id
FROM int.web_category_map_seed s
LEFT JOIN stg.product_category c1 ON c1.category_id = s.erp_category_id
LEFT JOIN stg.product_category c2 ON lower(btrim(c2.category_name)) = lower(btrim(s.erp_category_name))
WHERE COALESCE(c1.category_id, c2.category_id) IS NOT NULL
ORDER BY s.category_map_key, s.seed_row_number DESC;

-- @step: category_map_learned
INSERT INTO int.web_category_map (category_map_key, category_id, mapping_source, confidence, matched_sku_count,
                                  notes, etl_batch_id)
SELECT x.category_map_key, x.category_id, 'LEARNED', round(x.n::numeric / x.total, 3), x.total,
       x.n || ' of ' || x.total || ' confirmed matches share this category', :batch_id
FROM (
    SELECT m.category_map_key, c.category_id, count(*) AS n,
           sum(count(*)) OVER (PARTITION BY m.category_map_key) AS total,
           row_number() OVER (PARTITION BY m.category_map_key ORDER BY count(*) DESC, c.category_id) AS rn
    FROM dw.dim_market_product m
    JOIN dw.bridge_product_match b  ON b.market_product_sk = m.market_product_sk
                                   AND b.is_current AND b.match_status = 'CONFIRMED'
    JOIN dw.dim_product p           ON p.product_id = b.product_id AND p.is_current
    JOIN dw.dim_product_category c  ON c.category_sk = p.category_sk
    WHERE m.category_map_key IS NOT NULL
      AND p.category_sk > 0
    GROUP BY m.category_map_key, c.category_id
) x
WHERE x.rn = 1
  AND x.n::numeric / x.total >= CAST(:learn_threshold AS numeric)
  AND NOT EXISTS (SELECT 1 FROM int.web_category_map w WHERE w.category_map_key = x.category_map_key);
