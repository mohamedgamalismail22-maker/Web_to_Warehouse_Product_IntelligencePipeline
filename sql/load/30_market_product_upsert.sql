-- =============================================================================
-- 30_market_product_upsert.sql
-- Every SKU of the current scrape becomes (or updates) a row of
-- dim_market_product - matched to the ERP or not. Rows are never deleted.
-- Web attributes are only overwritten by a scrape that is at least as recent
-- as the last one that listed the product (loading an older file later never
-- overwrites newer data). The ERP link, brand, category and display name are
-- set afterwards by 33_market_product_link.sql.
-- Parameters: batch_id, feed_threshold
-- =============================================================================

-- @step: market_stage
CREATE TEMP TABLE tmp_market_web ON COMMIT DROP AS
SELECT DISTINCT ON (w.market_product_key)
       w.market_product_key, w.sku_raw AS manufacturer_sku, w.sku_norm, w.sku_compact, w.variant_family,
       b.brand_sk AS web_brand_sk, w.web_category, w.category_map_key, w.web_display_name, w.web_title,
       w.title_quality, w.site_domain, w.product_url, w.image_url, w.color, w.country_of_origin,
       w.warranty_years, w.capacity_value, w.capacity_unit, w.is_inverter, w.net_width_mm, w.net_depth_mm,
       w.net_height_mm, w.gross_width_mm, w.gross_depth_mm, w.gross_height_mm, w.net_weight_kg,
       w.gross_weight_kg, w.package_volume_m3, w.specs_jsonb, w.spec_completeness_pct, w.dimension_quality,
       w.dq_flags, sf.scrape_date, sb.scrape_batch_sk
FROM int.web_product w
JOIN int.scrape_file sf      ON sf.file_sha256 = w.file_sha256
JOIN dw.dim_scrape_batch sb  ON sb.file_sha256 = w.file_sha256
JOIN dw.dim_brand b          ON b.brand_name_norm = w.brand_name_norm
ORDER BY w.market_product_key, w.is_listing_page, w.sku_url_match DESC, w.spec_completeness_pct DESC, w.feed_code;

-- @step: market_insert_new
INSERT INTO dw.dim_market_product (
    market_product_key, manufacturer_sku, sku_norm, sku_compact, variant_family, web_brand_sk, brand_sk,
    brand_name, category_sk, category_name, category_level_1, category_level_2, category_level_3,
    category_path, category_mapping_method, web_category, category_map_key, display_name, web_display_name,
    web_title, title_quality, site_domain, product_url, image_url, color, country_of_origin, warranty_years,
    capacity_value, capacity_unit, is_inverter, net_width_mm, net_depth_mm, net_height_mm, gross_width_mm,
    gross_depth_mm, gross_height_mm, net_weight_kg, gross_weight_kg, package_volume_m3, specs_jsonb,
    spec_completeness_pct, dimension_quality, dq_flags, erp_presence_status, is_carried, first_seen_date,
    last_seen_date, first_seen_scrape_sk, last_seen_scrape_sk, is_currently_listed, etl_batch_id)
SELECT t.market_product_key, t.manufacturer_sku, t.sku_norm, t.sku_compact, t.variant_family, t.web_brand_sk,
       t.web_brand_sk, b.brand_name, -1, 'Unknown', 'Unknown', 'Unknown', 'Unknown', 'Unknown', 'UNMAPPED',
       t.web_category, t.category_map_key, t.web_display_name, t.web_display_name, t.web_title, t.title_quality,
       t.site_domain, t.product_url, t.image_url, t.color, t.country_of_origin, t.warranty_years,
       t.capacity_value, t.capacity_unit, t.is_inverter, t.net_width_mm, t.net_depth_mm, t.net_height_mm,
       t.gross_width_mm, t.gross_depth_mm, t.gross_height_mm, t.net_weight_kg, t.gross_weight_kg,
       t.package_volume_m3, t.specs_jsonb, t.spec_completeness_pct, t.dimension_quality, t.dq_flags,
       'NOT_IN_ERP', false, t.scrape_date, t.scrape_date, t.scrape_batch_sk, t.scrape_batch_sk, true, :batch_id
FROM tmp_market_web t
JOIN dw.dim_brand b ON b.brand_sk = t.web_brand_sk
ON CONFLICT (market_product_key) DO NOTHING;

-- @step: market_update_web_attributes
UPDATE dw.dim_market_product m
SET manufacturer_sku = t.manufacturer_sku, sku_compact = t.sku_compact, variant_family = t.variant_family,
    web_brand_sk = t.web_brand_sk, web_category = t.web_category, category_map_key = t.category_map_key,
    web_display_name = t.web_display_name, web_title = t.web_title, title_quality = t.title_quality,
    site_domain = t.site_domain, product_url = t.product_url, image_url = t.image_url, color = t.color,
    country_of_origin = t.country_of_origin, warranty_years = t.warranty_years,
    capacity_value = t.capacity_value, capacity_unit = t.capacity_unit, is_inverter = t.is_inverter,
    net_width_mm = t.net_width_mm, net_depth_mm = t.net_depth_mm, net_height_mm = t.net_height_mm,
    gross_width_mm = t.gross_width_mm, gross_depth_mm = t.gross_depth_mm, gross_height_mm = t.gross_height_mm,
    net_weight_kg = t.net_weight_kg, gross_weight_kg = t.gross_weight_kg, package_volume_m3 = t.package_volume_m3,
    specs_jsonb = t.specs_jsonb, spec_completeness_pct = t.spec_completeness_pct,
    dimension_quality = t.dimension_quality, dq_flags = t.dq_flags,
    last_seen_date = t.scrape_date, last_seen_scrape_sk = t.scrape_batch_sk, is_currently_listed = true,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_market_web t
WHERE m.market_product_key = t.market_product_key
  AND t.scrape_date >= m.last_seen_date
  AND (m.manufacturer_sku, m.sku_compact, m.variant_family, m.web_brand_sk, m.web_category, m.category_map_key,
       m.web_display_name, m.web_title, m.title_quality, m.site_domain, m.product_url, m.image_url, m.color,
       m.country_of_origin, m.warranty_years, m.capacity_value, m.capacity_unit, m.is_inverter,
       m.net_width_mm, m.net_depth_mm, m.net_height_mm, m.gross_width_mm, m.gross_depth_mm, m.gross_height_mm,
       m.net_weight_kg, m.gross_weight_kg, m.package_volume_m3, m.specs_jsonb, m.spec_completeness_pct,
       m.dimension_quality, m.dq_flags, m.last_seen_date, m.last_seen_scrape_sk, m.is_currently_listed)
      IS DISTINCT FROM
      (t.manufacturer_sku, t.sku_compact, t.variant_family, t.web_brand_sk, t.web_category, t.category_map_key,
       t.web_display_name, t.web_title, t.title_quality, t.site_domain, t.product_url, t.image_url, t.color,
       t.country_of_origin, t.warranty_years, t.capacity_value, t.capacity_unit, t.is_inverter,
       t.net_width_mm, t.net_depth_mm, t.net_height_mm, t.gross_width_mm, t.gross_depth_mm, t.gross_height_mm,
       t.net_weight_kg, t.gross_weight_kg, t.package_volume_m3, t.specs_jsonb, t.spec_completeness_pct,
       t.dimension_quality, t.dq_flags, t.scrape_date, t.scrape_batch_sk, true);

-- @step: market_first_seen
UPDATE dw.dim_market_product m
SET first_seen_date = t.scrape_date, first_seen_scrape_sk = t.scrape_batch_sk,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_market_web t
WHERE m.market_product_key = t.market_product_key
  AND t.scrape_date < m.first_seen_date;

-- @step: market_delist
-- A product missing from this scrape is marked "no longer listed" only when
-- every feed it was last listed in was scraped completely this time (row count
-- at least feed_threshold x the previous scrape of that feed).
WITH cur AS (
    SELECT sf.file_sha256, sf.scrape_date, sf.feed_row_counts FROM int.scrape_file sf
), prev AS (
    SELECT b.feed_row_counts
    FROM dw.dim_scrape_batch b, cur
    WHERE b.scrape_batch_sk > 0
      AND b.file_sha256 <> cur.file_sha256
      AND b.scrape_date <= cur.scrape_date
    ORDER BY b.scrape_date DESC, b.scrape_batch_sk DESC
    LIMIT 1
), complete_feeds AS (
    SELECT f.key AS feed_code
    FROM cur
    CROSS JOIN LATERAL jsonb_each_text(cur.feed_row_counts) AS f (key, value)
    LEFT JOIN prev ON true
    WHERE prev.feed_row_counts IS NULL
       OR (prev.feed_row_counts ->> f.key) IS NULL
       OR f.value::numeric >= CAST(:feed_threshold AS numeric) * (prev.feed_row_counts ->> f.key)::numeric
), last_feeds AS (
    SELECT l.market_product_sk, array_agg(DISTINCT ws.feed_code::text) AS feeds
    FROM dw.fact_web_listing_snapshot l
    JOIN dw.dim_market_product m ON m.market_product_sk = l.market_product_sk
                                AND l.scrape_batch_sk = m.last_seen_scrape_sk
    JOIN dw.dim_web_source ws    ON ws.web_source_sk = l.web_source_sk
    GROUP BY l.market_product_sk
)
UPDATE dw.dim_market_product m
SET is_currently_listed = false, etl_batch_id = :batch_id, dw_updated_at = now()
FROM last_feeds lf, cur
WHERE m.market_product_sk = lf.market_product_sk
  AND m.is_currently_listed
  AND m.last_seen_date < cur.scrape_date
  AND NOT EXISTS (SELECT 1 FROM tmp_market_web t WHERE t.market_product_key = m.market_product_key)
  AND lf.feeds <@ ARRAY(SELECT feed_code::text FROM complete_feeds);
