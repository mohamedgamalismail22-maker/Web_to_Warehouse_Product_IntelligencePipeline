-- =============================================================================
-- 12_dim_product_category.sql
-- Conformed category dimension. The ERP parent chain is flattened with a
-- recursive query (cycle-safe). Missing lower levels repeat the deepest name.
-- The ETL stops before this script when the tree is deeper than three levels.
-- Parameters: batch_id
-- =============================================================================

-- @step: category_stage
CREATE TEMP TABLE tmp_category ON COMMIT DROP AS
WITH RECURSIVE tree AS (
    SELECT c.category_id, c.parent_category_id, c.category_name,
           1 AS depth,
           ARRAY[c.category_name::text] AS path_names,
           ARRAY[c.category_id] AS path_ids
    FROM stg.product_category c
    WHERE c.parent_category_id IS NULL
    UNION ALL
    SELECT c.category_id, c.parent_category_id, c.category_name,
           t.depth + 1,
           t.path_names || c.category_name::text,
           t.path_ids || c.category_id
    FROM stg.product_category c
    JOIN tree t ON c.parent_category_id = t.category_id
    WHERE NOT (c.category_id = ANY (t.path_ids))
)
SELECT t.category_id,
       t.parent_category_id,
       t.category_name,
       t.path_names[1]                                   AS level_1,
       COALESCE(t.path_names[2], t.path_names[t.depth])  AS level_2,
       COALESCE(t.path_names[3], t.path_names[t.depth])  AS level_3,
       array_to_string(t.path_names, ' > ')              AS category_path,
       t.depth::smallint                                 AS depth,
       NOT EXISTS (SELECT 1 FROM stg.product_category ch WHERE ch.parent_category_id = t.category_id) AS is_leaf
FROM tree t;

-- @step: category_upsert
INSERT INTO dw.dim_product_category (category_id, parent_category_id, category_name, level_1, level_2, level_3,
                                     category_path, depth, is_leaf, etl_batch_id)
SELECT category_id, parent_category_id, category_name, level_1, level_2, level_3,
       category_path, depth, is_leaf, :batch_id
FROM tmp_category
ON CONFLICT (category_id) DO UPDATE
SET parent_category_id = EXCLUDED.parent_category_id,
    category_name      = EXCLUDED.category_name,
    level_1            = EXCLUDED.level_1,
    level_2            = EXCLUDED.level_2,
    level_3            = EXCLUDED.level_3,
    category_path      = EXCLUDED.category_path,
    depth              = EXCLUDED.depth,
    is_leaf            = EXCLUDED.is_leaf,
    etl_batch_id       = EXCLUDED.etl_batch_id,
    dw_updated_at      = now()
WHERE (dw.dim_product_category.parent_category_id, dw.dim_product_category.category_name,
       dw.dim_product_category.level_1, dw.dim_product_category.level_2, dw.dim_product_category.level_3,
       dw.dim_product_category.category_path, dw.dim_product_category.depth, dw.dim_product_category.is_leaf)
      IS DISTINCT FROM
      (EXCLUDED.parent_category_id, EXCLUDED.category_name, EXCLUDED.level_1, EXCLUDED.level_2,
       EXCLUDED.level_3, EXCLUDED.category_path, EXCLUDED.depth, EXCLUDED.is_leaf);
