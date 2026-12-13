-- =============================================================================
-- 45_fact_web_listing.sql
-- fact_web_listing_snapshot: one row per market product x web feed x scrape.
-- Every listing of the current CSV file is stored, matched to the ERP or not.
-- The ERP link and presence status are taken "as of" the scrape date, so old
-- snapshots keep showing a product as web-only after it is onboarded.
-- Reloading the same file (same SHA-256) updates the same rows.
-- Parameters: batch_id
-- =============================================================================

-- @step: web_listing_upsert
INSERT INTO dw.fact_web_listing_snapshot (
    snapshot_date_key, scrape_batch_sk, web_source_sk, market_product_sk, product_sk, erp_presence_status,
    match_method, raw_sku, listing_url, source_row_numbers, raw_row_count, is_listing_page, web_price,
    erp_list_price, price_gap, price_index, etl_batch_id
)
SELECT etl.date_key(sf.scrape_date),
       sb.scrape_batch_sk,
       COALESCE(ws.web_source_sk, -1),
       m.market_product_sk,
       CASE WHEN conf.product_id IS NULL THEN -2 ELSE COALESCE(p.product_sk, -1) END,
       CASE WHEN conf.product_id IS NOT NULL
                 THEN CASE WHEN p.is_active THEN 'IN_ERP_ACTIVE' ELSE 'IN_ERP_INACTIVE' END
            WHEN st.has_variant THEN 'VARIANT_IN_ERP'
            WHEN st.has_candidate THEN 'CANDIDATE'
            ELSE 'NOT_IN_ERP' END,
       CASE WHEN conf.product_id IS NOT NULL THEN conf.match_method
            WHEN st.has_variant THEN 'VARIANT_FAMILY' END,
       w.sku_raw, w.product_url, w.source_row_numbers, w.raw_row_count, w.is_listing_page,
       w.price,
       lp.list_price,
       w.price - lp.list_price,
       round(w.price / NULLIF(lp.list_price, 0), 4),
       CAST(:batch_id AS bigint)
FROM int.web_product w
JOIN int.scrape_file sf              ON sf.file_sha256 = w.file_sha256
JOIN dw.dim_scrape_batch sb          ON sb.file_sha256 = w.file_sha256
JOIN dw.dim_market_product m         ON m.market_product_key = w.market_product_key
LEFT JOIN dw.dim_web_source ws       ON ws.feed_code = w.feed_code
LEFT JOIN dw.bridge_product_match conf
       ON conf.market_product_sk = m.market_product_sk
      AND conf.match_status = 'CONFIRMED'
      AND sf.scrape_date BETWEEN conf.valid_from AND conf.valid_to
LEFT JOIN dw.dim_product p           ON p.product_id = conf.product_id
                                    AND sf.scrape_date BETWEEN p.valid_from AND p.valid_to
LEFT JOIN dw.fact_product_list_price lp
       ON lp.product_id = conf.product_id
      AND NOT lp.is_deleted_in_source
      AND sf.scrape_date BETWEEN lp.valid_from AND lp.valid_to
LEFT JOIN LATERAL (
    SELECT bool_or(b.match_status = 'VARIANT')   AS has_variant,
           bool_or(b.match_status = 'CANDIDATE') AS has_candidate
    FROM dw.bridge_product_match b
    WHERE b.market_product_sk = m.market_product_sk
      AND sf.scrape_date BETWEEN b.valid_from AND b.valid_to
) st ON true
ON CONFLICT (scrape_batch_sk, web_source_sk, market_product_sk) DO UPDATE SET
    snapshot_date_key = EXCLUDED.snapshot_date_key,
    product_sk = EXCLUDED.product_sk,
    erp_presence_status = EXCLUDED.erp_presence_status,
    match_method = EXCLUDED.match_method,
    raw_sku = EXCLUDED.raw_sku,
    listing_url = EXCLUDED.listing_url,
    source_row_numbers = EXCLUDED.source_row_numbers,
    raw_row_count = EXCLUDED.raw_row_count,
    is_listing_page = EXCLUDED.is_listing_page,
    web_price = EXCLUDED.web_price,
    erp_list_price = EXCLUDED.erp_list_price,
    price_gap = EXCLUDED.price_gap,
    price_index = EXCLUDED.price_index,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_web_listing_snapshot.snapshot_date_key, dw.fact_web_listing_snapshot.product_sk,
    dw.fact_web_listing_snapshot.erp_presence_status, dw.fact_web_listing_snapshot.match_method,
    dw.fact_web_listing_snapshot.raw_sku, dw.fact_web_listing_snapshot.listing_url,
    dw.fact_web_listing_snapshot.source_row_numbers, dw.fact_web_listing_snapshot.raw_row_count,
    dw.fact_web_listing_snapshot.is_listing_page, dw.fact_web_listing_snapshot.web_price,
    dw.fact_web_listing_snapshot.erp_list_price, dw.fact_web_listing_snapshot.price_gap,
    dw.fact_web_listing_snapshot.price_index
) IS DISTINCT FROM (
    EXCLUDED.snapshot_date_key, EXCLUDED.product_sk, EXCLUDED.erp_presence_status, EXCLUDED.match_method,
    EXCLUDED.raw_sku, EXCLUDED.listing_url, EXCLUDED.source_row_numbers, EXCLUDED.raw_row_count,
    EXCLUDED.is_listing_page, EXCLUDED.web_price, EXCLUDED.erp_list_price, EXCLUDED.price_gap,
    EXCLUDED.price_index
);
