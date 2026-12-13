-- =============================================================================
-- 13_dim_web_source_scrape_batch.sql
-- Web feeds (Type 1) and the audit row of the current CSV file.
-- The same file (same SHA-256) always maps to the same scrape batch.
-- Parameters: batch_id
-- =============================================================================

-- @step: web_source_upsert
INSERT INTO dw.dim_web_source (feed_code, site_domain, site_name, site_type, default_brand, country_code,
                               language_code, etl_batch_id)
SELECT feed_code, site_domain, site_name, site_type, default_brand, country_code, language_code, :batch_id
FROM int.web_source
ON CONFLICT (feed_code) DO UPDATE
SET site_domain   = EXCLUDED.site_domain,
    site_name     = EXCLUDED.site_name,
    site_type     = EXCLUDED.site_type,
    default_brand = EXCLUDED.default_brand,
    country_code  = EXCLUDED.country_code,
    language_code = EXCLUDED.language_code,
    etl_batch_id  = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (dw.dim_web_source.site_domain, dw.dim_web_source.site_name, dw.dim_web_source.site_type,
       dw.dim_web_source.default_brand, dw.dim_web_source.country_code, dw.dim_web_source.language_code)
      IS DISTINCT FROM
      (EXCLUDED.site_domain, EXCLUDED.site_name, EXCLUDED.site_type, EXCLUDED.default_brand,
       EXCLUDED.country_code, EXCLUDED.language_code);

-- @step: scrape_batch_upsert
INSERT INTO dw.dim_scrape_batch (file_sha256, file_name, scrape_date, scrape_date_source, rows_read, rows_rejected,
                                 listings_kept, duplicate_rows_dropped, landing_page_rows, feeds_present,
                                 feed_row_counts, loaded_etl_batch_id, first_loaded_at, last_loaded_at, etl_batch_id)
SELECT file_sha256, file_name, scrape_date, scrape_date_source, rows_read, rows_rejected, listings_kept,
       duplicate_rows_dropped, landing_page_rows, feeds_present, feed_row_counts, :batch_id, now(), now(), :batch_id
FROM int.scrape_file
ON CONFLICT (file_sha256) DO UPDATE
SET file_name              = EXCLUDED.file_name,
    scrape_date            = EXCLUDED.scrape_date,
    scrape_date_source     = EXCLUDED.scrape_date_source,
    rows_read              = EXCLUDED.rows_read,
    rows_rejected          = EXCLUDED.rows_rejected,
    listings_kept          = EXCLUDED.listings_kept,
    duplicate_rows_dropped = EXCLUDED.duplicate_rows_dropped,
    landing_page_rows      = EXCLUDED.landing_page_rows,
    feeds_present          = EXCLUDED.feeds_present,
    feed_row_counts        = EXCLUDED.feed_row_counts,
    etl_batch_id           = EXCLUDED.etl_batch_id,
    dw_updated_at          = now()
WHERE (dw.dim_scrape_batch.file_name, dw.dim_scrape_batch.scrape_date, dw.dim_scrape_batch.scrape_date_source,
       dw.dim_scrape_batch.rows_read, dw.dim_scrape_batch.rows_rejected, dw.dim_scrape_batch.listings_kept,
       dw.dim_scrape_batch.duplicate_rows_dropped, dw.dim_scrape_batch.landing_page_rows,
       dw.dim_scrape_batch.feeds_present, dw.dim_scrape_batch.feed_row_counts)
      IS DISTINCT FROM
      (EXCLUDED.file_name, EXCLUDED.scrape_date, EXCLUDED.scrape_date_source, EXCLUDED.rows_read,
       EXCLUDED.rows_rejected, EXCLUDED.listings_kept, EXCLUDED.duplicate_rows_dropped,
       EXCLUDED.landing_page_rows, EXCLUDED.feeds_present, EXCLUDED.feed_row_counts);

-- @step: scrape_batch_touch
-- Record that the file was seen again (audit only; not counted as a data change).
UPDATE dw.dim_scrape_batch d
SET last_loaded_at = now(), loaded_etl_batch_id = :batch_id
FROM int.scrape_file s
WHERE d.file_sha256 = s.file_sha256
  AND d.loaded_etl_batch_id IS DISTINCT FROM CAST(:batch_id AS bigint);
