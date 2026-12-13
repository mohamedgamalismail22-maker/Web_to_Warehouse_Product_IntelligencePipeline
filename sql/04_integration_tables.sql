-- =============================================================================
-- 04_integration_tables.sql
-- Integration layer (schema int). Run as dw_etl.
--   web_product_raw_archive  permanent copy of every raw CSV row ever loaded
--   scrape_file              statistics of the CSV file in the current run
--   web_source               one row per scrape feed (source_company)
--   web_product              cleaned CSV: one row per feed and SKU (current file)
--   web_product_spec         parsed "Key: Value" specification lines
--   erp_product_key          normalised SKU keys of ERP products (same rules as web)
--   web_category_map_seed    rows of seed/web_category_map.csv (purchasing team)
--   web_category_map         resolved map: manual rows plus rows learned from matches
--   product_match_override   rows of seed/product_match_override.csv (purchasing team)
-- =============================================================================

CREATE TABLE IF NOT EXISTS int.web_product_raw_archive (
    file_sha256        char(64)     NOT NULL,
    source_row_number  integer      NOT NULL,
    source_file_name   varchar(260) NOT NULL,
    product_name       text,
    sku                text,
    price              text,
    category           text,
    source_company     text,
    product_url        text,
    image_url          text,
    specifications     text,
    width_mm           text,
    depth_mm           text,
    height_mm          text,
    gross_width_mm     text,
    gross_depth_mm     text,
    gross_height_mm    text,
    first_batch_id     bigint       NOT NULL,
    archived_at        timestamptz  NOT NULL DEFAULT now(),
    PRIMARY KEY (file_sha256, source_row_number)
);

CREATE TABLE IF NOT EXISTS int.scrape_file (
    file_sha256            char(64)     NOT NULL PRIMARY KEY,
    file_name              varchar(260) NOT NULL,
    scrape_date            date         NOT NULL,
    scrape_date_source     varchar(20)  NOT NULL,      -- SCRAPE_DATE setting or FILE_DATE
    rows_read              integer      NOT NULL,
    rows_rejected          integer      NOT NULL,
    listings_kept          integer      NOT NULL,
    duplicate_rows_dropped integer      NOT NULL,
    landing_page_rows      integer      NOT NULL,
    feeds_present          text[]       NOT NULL,
    feed_row_counts        jsonb        NOT NULL,
    etl_batch_id           bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS int.web_source (
    feed_code          varchar(100) NOT NULL PRIMARY KEY,
    site_domain        varchar(100),
    site_name          varchar(150) NOT NULL,
    site_type          varchar(15)  NOT NULL,
    default_brand      varchar(100),
    country_code       char(2)      NOT NULL,
    language_code      varchar(5),
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS int.web_product (
    file_sha256          char(64)      NOT NULL,
    feed_code            varchar(100)  NOT NULL,
    sku_norm             varchar(120)  NOT NULL,
    sku_raw              varchar(200)  NOT NULL,
    sku_compact          varchar(120)  NOT NULL,
    variant_family       varchar(120)  NOT NULL,
    brand_name_norm      varchar(100)  NOT NULL,
    brand_source         varchar(10)   NOT NULL,        -- TITLE or FEED
    market_product_key   varchar(230)  NOT NULL,        -- brand_name_norm|sku_norm
    web_title            text,
    title_quality        varchar(20)   NOT NULL,
    web_display_name     varchar(255)  NOT NULL,
    web_category         varchar(150),
    category_map_key     varchar(300),
    site_domain          varchar(100),
    product_url          text,
    image_url            text,
    is_listing_page      boolean       NOT NULL,
    sku_url_match        boolean       NOT NULL,
    price                numeric(12,2),
    color                varchar(60),
    country_of_origin    varchar(60),
    warranty_years       numeric(4,1),
    capacity_value       numeric(10,2),
    capacity_unit        varchar(20),
    is_inverter          boolean,
    net_width_mm         numeric(8,1),
    net_depth_mm         numeric(8,1),
    net_height_mm        numeric(8,1),
    gross_width_mm       numeric(8,1),
    gross_depth_mm       numeric(8,1),
    gross_height_mm      numeric(8,1),
    net_weight_kg        numeric(8,2),
    gross_weight_kg      numeric(8,2),
    package_volume_m3    numeric(10,4),
    dimension_quality    varchar(20)   NOT NULL,
    specs_jsonb          jsonb,
    spec_completeness_pct numeric(5,1) NOT NULL,
    dq_flags             text[]        NOT NULL,
    source_row_numbers   integer[]     NOT NULL,
    raw_row_count        smallint      NOT NULL,
    dropped_row_numbers  integer[]     NOT NULL,
    dedupe_reason        text,
    etl_batch_id         bigint        NOT NULL,
    PRIMARY KEY (file_sha256, feed_code, sku_norm)
);
CREATE INDEX IF NOT EXISTS ix_int_web_product_key ON int.web_product (market_product_key);

CREATE TABLE IF NOT EXISTS int.web_product_spec (
    file_sha256        char(64)      NOT NULL,
    feed_code          varchar(100)  NOT NULL,
    sku_norm           varchar(120)  NOT NULL,
    spec_seq           smallint      NOT NULL,
    spec_key_raw       text          NOT NULL,
    spec_key_std       varchar(80)   NOT NULL,
    spec_value_raw     text,
    value_num          numeric(14,3),
    value_unit         varchar(20),
    is_flag            boolean       NOT NULL,
    etl_batch_id       bigint        NOT NULL,
    PRIMARY KEY (file_sha256, feed_code, sku_norm, spec_seq)
);

CREATE TABLE IF NOT EXISTS int.erp_product_key (
    product_id         bigint        NOT NULL PRIMARY KEY,
    manufacturer_sku   varchar(60)   NOT NULL,
    sku_norm           varchar(120)  NOT NULL,
    sku_compact        varchar(120)  NOT NULL,
    variant_family     varchar(120)  NOT NULL,
    etl_batch_id       bigint        NOT NULL
);
CREATE INDEX IF NOT EXISTS ix_erp_product_key_norm    ON int.erp_product_key (sku_norm);
CREATE INDEX IF NOT EXISTS ix_erp_product_key_compact ON int.erp_product_key (sku_compact);
CREATE INDEX IF NOT EXISTS ix_erp_product_key_family  ON int.erp_product_key (variant_family);

CREATE TABLE IF NOT EXISTS int.web_category_map_seed (
    seed_row_number    integer       NOT NULL PRIMARY KEY,
    key_type           varchar(20)   NOT NULL,          -- URL_PATH or FEED_CATEGORY
    key_value          varchar(300)  NOT NULL,
    category_map_key   varchar(300)  NOT NULL,          -- normalised key used for joins
    erp_category_id    integer,
    erp_category_name  varchar(150),
    notes              text,
    loaded_batch_id    bigint        NOT NULL
);

CREATE TABLE IF NOT EXISTS int.web_category_map (
    category_map_key   varchar(300)  NOT NULL PRIMARY KEY,
    category_id        integer       NOT NULL,          -- ERP product_category.category_id
    mapping_source     varchar(10)   NOT NULL,
    confidence         numeric(4,3)  NOT NULL,
    matched_sku_count  integer,
    notes              text,
    etl_batch_id       bigint        NOT NULL,
    CONSTRAINT ck_web_category_map_source CHECK (mapping_source IN ('MANUAL', 'LEARNED'))
);

CREATE TABLE IF NOT EXISTS int.product_match_override (
    web_sku_norm       varchar(120)  NOT NULL,
    erp_sku_norm       varchar(120)  NOT NULL,
    seed_row_number    integer       NOT NULL,
    decision           varchar(10)   NOT NULL,
    decided_by         varchar(100),
    decided_at         date,
    note               text,
    loaded_batch_id    bigint        NOT NULL,
    PRIMARY KEY (web_sku_norm, erp_sku_norm),
    CONSTRAINT ck_override_decision CHECK (decision IN ('CONFIRM', 'REJECT'))
);
