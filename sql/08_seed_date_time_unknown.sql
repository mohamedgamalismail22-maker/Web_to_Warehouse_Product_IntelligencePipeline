-- =============================================================================
-- 08_seed_date_time_unknown.sql
-- Calendar function, the static time dimension and the special members
-- (-1 Unknown, -2 Not applicable, 0 No campaign) of every dimension.
-- Run as dw_etl. Safe to re-run (ON CONFLICT DO NOTHING).
-- =============================================================================

-- Fills dim_date for every day between p_from and p_to. Fiscal fields follow
-- p_fiscal_start_month (1 = January = calendar year). The fiscal year is named
-- after the calendar year in which it ends. Returns the rows inserted/updated.
CREATE OR REPLACE FUNCTION etl.populate_dim_date(p_from date, p_to date, p_fiscal_start_month integer DEFAULT 1)
RETURNS integer
LANGUAGE plpgsql
AS $$
DECLARE
    v_rows integer;
BEGIN
    IF p_fiscal_start_month IS NULL OR p_fiscal_start_month NOT BETWEEN 1 AND 12 THEN
        RAISE EXCEPTION 'fiscal start month must be between 1 and 12, got %', p_fiscal_start_month;
    END IF;
    IF p_from IS NULL OR p_to IS NULL OR p_to < p_from THEN
        RAISE EXCEPTION 'invalid calendar range % to %', p_from, p_to;
    END IF;

    INSERT INTO dw.dim_date (
        date_key, full_date, date_label, day_of_week, day_name, day_of_month, day_of_year,
        is_weekend, week_start_date, iso_week, iso_year, month_num, month_name, month_short,
        quarter_num, quarter_name, year_num, year_month, fiscal_year, fiscal_quarter,
        fiscal_month, is_month_end)
    SELECT etl.date_key(c.d),
           c.d,
           to_char(c.d, 'YYYY-MM-DD'),
           EXTRACT(ISODOW FROM c.d)::smallint,
           to_char(c.d, 'FMDay'),
           EXTRACT(DAY FROM c.d)::smallint,
           EXTRACT(DOY FROM c.d)::smallint,
           EXTRACT(ISODOW FROM c.d) IN (5, 6),                          -- Friday, Saturday
           c.d - ((EXTRACT(ISODOW FROM c.d)::int + 1) % 7),             -- Saturday-start week
           EXTRACT(WEEK FROM c.d)::smallint,
           EXTRACT(ISOYEAR FROM c.d)::smallint,
           EXTRACT(MONTH FROM c.d)::smallint,
           to_char(c.d, 'FMMonth'),
           to_char(c.d, 'Mon'),
           EXTRACT(QUARTER FROM c.d)::smallint,
           'Q' || EXTRACT(QUARTER FROM c.d)::int,
           EXTRACT(YEAR FROM c.d)::smallint,
           to_char(c.d, 'YYYY-MM'),
           (EXTRACT(YEAR FROM c.d)::int
             + CASE WHEN p_fiscal_start_month > 1 AND EXTRACT(MONTH FROM c.d) >= p_fiscal_start_month
                    THEN 1 ELSE 0 END)::smallint,
           (((EXTRACT(MONTH FROM c.d)::int - p_fiscal_start_month + 12) % 12) / 3 + 1)::smallint,
           (((EXTRACT(MONTH FROM c.d)::int - p_fiscal_start_month + 12) % 12) + 1)::smallint,
           c.d = (date_trunc('month', c.d) + interval '1 month - 1 day')::date
    FROM generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') AS g (ts)
    CROSS JOIN LATERAL (SELECT g.ts::date AS d) AS c
    ON CONFLICT (date_key) DO UPDATE
        SET fiscal_year    = EXCLUDED.fiscal_year,
            fiscal_quarter = EXCLUDED.fiscal_quarter,
            fiscal_month   = EXCLUDED.fiscal_month
        WHERE (dw.dim_date.fiscal_year, dw.dim_date.fiscal_quarter, dw.dim_date.fiscal_month)
              IS DISTINCT FROM (EXCLUDED.fiscal_year, EXCLUDED.fiscal_quarter, EXCLUDED.fiscal_month);
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows;
END
$$;

-- ---------------------------------------------------------------- dim_date ---
INSERT INTO dw.dim_date (date_key, full_date, date_label, is_weekend, is_month_end)
VALUES (-1, NULL, 'Unknown', false, false),
       (99991231, DATE '9999-12-31', 'Open-ended', false, false)
ON CONFLICT (date_key) DO NOTHING;

-- ---------------------------------------------------------------- dim_time ---
INSERT INTO dw.dim_time (time_key, time_of_day, hour_num, minute_num, hour_label, day_part)
SELECT (h * 100 + m)::smallint,
       make_time(h, m, 0),
       h::smallint,
       m::smallint,
       lpad(h::text, 2, '0') || ':00',
       CASE WHEN h < 6  THEN 'Night'
            WHEN h < 12 THEN 'Morning'
            WHEN h < 17 THEN 'Afternoon'
            WHEN h < 21 THEN 'Evening'
            ELSE 'Night' END
FROM generate_series(0, 23) AS h, generate_series(0, 59) AS m
ON CONFLICT (time_key) DO NOTHING;

INSERT INTO dw.dim_time (time_key, time_of_day, hour_num, minute_num, hour_label, day_part)
VALUES (-1, NULL, NULL, NULL, 'Unknown', 'Unknown')
ON CONFLICT (time_key) DO NOTHING;

-- ------------------------------------------------- conformed and reference ---
INSERT INTO dw.dim_brand (brand_sk, brand_id, brand_name, brand_name_norm, is_generic, is_in_erp, first_seen_source)
VALUES (-1, NULL, 'Unknown', '~UNKNOWN~', false, false, 'N/A')
ON CONFLICT (brand_sk) DO NOTHING;

INSERT INTO dw.dim_product_category (category_sk, category_id, parent_category_id, category_name,
                                     level_1, level_2, level_3, category_path, depth, is_leaf)
VALUES (-1, -1, NULL, 'Unknown', 'Unknown', 'Unknown', 'Unknown', 'Unknown', 0, true)
ON CONFLICT (category_sk) DO NOTHING;

INSERT INTO dw.dim_supplier (supplier_sk, supplier_id, supplier_name, payment_terms_days, is_active)
VALUES (-1, -1, 'Unknown', NULL, false)
ON CONFLICT (supplier_sk) DO NOTHING;

INSERT INTO dw.dim_sales_channel (channel_sk, channel_id, channel_name, is_online)
VALUES (-1, -1, 'Unknown', false)
ON CONFLICT (channel_sk) DO NOTHING;

INSERT INTO dw.dim_payment_method (payment_method_sk, payment_method_id, method_name, is_cash_on_delivery, is_installment)
VALUES (-1, -1, 'Unknown', false, false)
ON CONFLICT (payment_method_sk) DO NOTHING;

INSERT INTO dw.dim_campaign (campaign_sk, campaign_id, campaign_name, campaign_family, start_date, end_date, duration_days)
VALUES (-1, -1, 'Unknown', 'Unknown', NULL, NULL, NULL),
       (0, 0, 'No campaign', 'No campaign', NULL, NULL, NULL)
ON CONFLICT (campaign_sk) DO NOTHING;

INSERT INTO dw.dim_order_profile (order_profile_sk, order_status, delivery_method, is_revenue)
VALUES (-1, '~UNKNOWN~', '~UNKNOWN~', false)
ON CONFLICT (order_profile_sk) DO NOTHING;

INSERT INTO dw.dim_web_source (web_source_sk, feed_code, site_domain, site_name, site_type, default_brand, country_code, language_code)
VALUES (-1, '~UNKNOWN~', NULL, 'Unknown', 'N/A', NULL, 'EG', NULL)
ON CONFLICT (web_source_sk) DO NOTHING;

INSERT INTO dw.dim_scrape_batch (scrape_batch_sk, file_sha256, file_name, scrape_date)
VALUES (-1, '~UNKNOWN~', 'Unknown', NULL)
ON CONFLICT (scrape_batch_sk) DO NOTHING;

-- ------------------------------------------------------------- SCD2 dims ---
INSERT INTO dw.dim_store (store_sk, store_id, store_code, store_name, governorate_id, governorate_name,
                          city, address, phone, opened_date, is_active,
                          valid_from, valid_to, is_current, scd_hash)
VALUES (-1, -1, '~UNK', 'Unknown', -1, 'Unknown', NULL, NULL, NULL, NULL, false,
        DATE '1900-01-01', DATE '9999-12-31', true, repeat('0', 32))
ON CONFLICT (store_sk) DO NOTHING;

INSERT INTO dw.dim_customer (customer_sk, customer_id, customer_code, full_name, phone_e164,
                             governorate_id, governorate_name, valid_from, valid_to, is_current, scd_hash)
VALUES (-1, -1, '~UNK', 'Unknown', '', -1, 'Unknown',
        DATE '1900-01-01', DATE '9999-12-31', true, repeat('0', 32))
ON CONFLICT (customer_sk) DO NOTHING;

INSERT INTO dw.dim_employee (employee_sk, employee_id, full_name, role, home_store_id, home_store_code,
                             home_store_name, is_store_based, is_active, valid_from, valid_to, is_current, scd_hash)
VALUES (-1, -1, 'Unknown', 'Unknown', NULL, '~UNK', 'Unknown', false, false,
        DATE '1900-01-01', DATE '9999-12-31', true, repeat('0', 32))
ON CONFLICT (employee_sk) DO NOTHING;

INSERT INTO dw.dim_product (product_sk, product_id, product_code, manufacturer_sku, sku_norm, variant_family,
                            product_name, brand_sk, brand_name, is_generic_brand, category_sk, category_name,
                            category_level_1, category_level_2, category_level_3, category_path,
                            source_category, is_active, needs_review, review_reason,
                            valid_from, valid_to, is_current, scd_hash)
VALUES (-1, -1, '~UNK', '~UNK', NULL, NULL, 'Unknown', -1, 'Unknown', false, -1, 'Unknown',
        'Unknown', 'Unknown', 'Unknown', 'Unknown', NULL, false, false, NULL,
        DATE '1900-01-01', DATE '9999-12-31', true, repeat('0', 32)),
       (-2, -2, '~N/A', '~N/A', NULL, NULL, 'Not in ERP', -1, 'Not applicable', false, -1, 'Not applicable',
        'Not applicable', 'Not applicable', 'Not applicable', 'Not applicable', NULL, false, false, NULL,
        DATE '1900-01-01', DATE '9999-12-31', true, repeat('0', 32))
ON CONFLICT (product_sk) DO NOTHING;

-- ------------------------------------------------------ dim_market_product ---
INSERT INTO dw.dim_market_product (market_product_sk, market_product_key, manufacturer_sku, sku_norm, sku_compact,
                                   variant_family, web_brand_sk, brand_sk, brand_name, category_sk, category_name,
                                   category_level_1, category_level_2, category_level_3, category_path,
                                   category_mapping_method, display_name, web_display_name,
                                   erp_presence_status, is_carried, is_currently_listed)
VALUES (-1, '~UNKNOWN~', '~UNK', '~UNK', '~UNK', NULL, -1, -1, 'Unknown', -1, 'Unknown',
        'Unknown', 'Unknown', 'Unknown', 'Unknown', 'N/A', 'Unknown', 'Unknown', 'N/A', false, false),
       (-2, '~NO_WEB_LISTING~', '~N/A', '~N/A', '~N/A', NULL, -1, -1, 'Not applicable', -1, 'Not applicable',
        'Not applicable', 'Not applicable', 'Not applicable', 'Not applicable', 'N/A', 'No web listing',
        'No web listing', 'N/A', false, false)
ON CONFLICT (market_product_sk) DO NOTHING;
