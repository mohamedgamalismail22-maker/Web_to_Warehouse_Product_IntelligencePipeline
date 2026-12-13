-- =============================================================================
-- 06_facts_and_bridge.sql
-- The 15 fact tables and the product match bridge. Run as dw_etl.
--
-- Every foreign key is NOT NULL: a failed lookup uses the Unknown member (-1),
-- "not applicable" uses -2 (products) or 0 (campaign).
-- Facts sourced from ERP rows carry the ERP ID as a unique degenerate key so an
-- upsert can never create a duplicate, and is_deleted_in_source flags rows that
-- disappeared from the ERP instead of deleting them.
-- =============================================================================

-- ------------------------------------------------------- fact_sales_line ---
-- Grain: one row per sales order line. Money: list_price is VAT-inclusive.
CREATE TABLE IF NOT EXISTS dw.fact_sales_line (
    sales_line_sk        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_date_key       integer  NOT NULL REFERENCES dw.dim_date (date_key),
    order_time_key       smallint NOT NULL REFERENCES dw.dim_time (time_key),
    product_sk           bigint   NOT NULL REFERENCES dw.dim_product (product_sk),
    store_sk             integer  NOT NULL REFERENCES dw.dim_store (store_sk),
    customer_sk          bigint   NOT NULL REFERENCES dw.dim_customer (customer_sk),
    sales_rep_sk         integer  NOT NULL REFERENCES dw.dim_employee (employee_sk),
    channel_sk           integer  NOT NULL REFERENCES dw.dim_sales_channel (channel_sk),
    campaign_sk          integer  NOT NULL REFERENCES dw.dim_campaign (campaign_sk),
    order_profile_sk     integer  NOT NULL REFERENCES dw.dim_order_profile (order_profile_sk),
    order_line_id        bigint   NOT NULL UNIQUE,
    order_id             bigint   NOT NULL,
    order_number         varchar(30) NOT NULL,
    line_no              integer  NOT NULL,
    discount_type        varchar(20) NOT NULL,
    quantity             integer  NOT NULL,
    unit_list_price      numeric(12,2) NOT NULL,     -- VAT-inclusive
    gross_amount         numeric(14,2) NOT NULL,     -- quantity x unit_list_price, VAT-inclusive
    discount_pct         numeric(5,2)  NOT NULL,
    discount_amount      numeric(14,2) NOT NULL,
    unit_price_net       numeric(12,2) NOT NULL,
    net_amount_ex_vat    numeric(14,2) NOT NULL,     -- line_total_incl_vat - vat_amount
    vat_rate             numeric(5,4)  NOT NULL,
    vat_amount           numeric(14,2) NOT NULL,
    line_total_incl_vat  numeric(14,2) NOT NULL,
    unit_cost            numeric(12,2) NOT NULL,
    cost_amount          numeric(14,2) NOT NULL,     -- quantity x unit_cost
    gross_profit         numeric(14,2) NOT NULL,     -- net_amount_ex_vat - cost_amount
    is_deleted_in_source boolean  NOT NULL DEFAULT false,
    etl_batch_id         bigint,
    dw_created_at        timestamptz NOT NULL DEFAULT now(),
    dw_updated_at        timestamptz NOT NULL DEFAULT now()
);

-- ------------------------------------------------------ fact_sales_order ---
-- Grain: one row per sales order (header: delivery fee and payments live here).
CREATE TABLE IF NOT EXISTS dw.fact_sales_order (
    sales_order_sk             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_date_key             integer  NOT NULL REFERENCES dw.dim_date (date_key),
    order_time_key             smallint NOT NULL REFERENCES dw.dim_time (time_key),
    store_sk                   integer  NOT NULL REFERENCES dw.dim_store (store_sk),
    customer_sk                bigint   NOT NULL REFERENCES dw.dim_customer (customer_sk),
    sales_rep_sk               integer  NOT NULL REFERENCES dw.dim_employee (employee_sk),
    channel_sk                 integer  NOT NULL REFERENCES dw.dim_sales_channel (channel_sk),
    order_profile_sk           integer  NOT NULL REFERENCES dw.dim_order_profile (order_profile_sk),
    order_id                   bigint   NOT NULL UNIQUE,
    order_number               varchar(30) NOT NULL,
    line_count                 integer  NOT NULL,
    total_quantity             integer  NOT NULL,
    gross_amount               numeric(14,2) NOT NULL,
    discount_amount            numeric(14,2) NOT NULL,
    net_amount_ex_vat          numeric(14,2) NOT NULL,
    vat_amount                 numeric(14,2) NOT NULL,
    merchandise_total_incl_vat numeric(14,2) NOT NULL,
    delivery_fee               numeric(10,2) NOT NULL,
    order_total                numeric(14,2) NOT NULL,     -- merchandise_total_incl_vat + delivery_fee
    cost_amount                numeric(14,2) NOT NULL,
    gross_profit               numeric(14,2) NOT NULL,
    paid_amount                numeric(14,2) NOT NULL,
    payment_count              integer  NOT NULL,
    payment_balance            numeric(14,2) NOT NULL,     -- order_total - paid_amount
    is_deleted_in_source       boolean  NOT NULL DEFAULT false,
    etl_batch_id               bigint,
    dw_created_at              timestamptz NOT NULL DEFAULT now(),
    dw_updated_at              timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------- fact_sales_payment ---
-- Grain: one row per payment method used on an order.
CREATE TABLE IF NOT EXISTS dw.fact_sales_payment (
    sales_payment_sk     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_date_key       integer NOT NULL REFERENCES dw.dim_date (date_key),
    store_sk             integer NOT NULL REFERENCES dw.dim_store (store_sk),
    customer_sk          bigint  NOT NULL REFERENCES dw.dim_customer (customer_sk),
    channel_sk           integer NOT NULL REFERENCES dw.dim_sales_channel (channel_sk),
    payment_method_sk    integer NOT NULL REFERENCES dw.dim_payment_method (payment_method_sk),
    order_profile_sk     integer NOT NULL REFERENCES dw.dim_order_profile (order_profile_sk),
    order_payment_id     bigint  NOT NULL UNIQUE,
    order_id             bigint  NOT NULL,
    order_number         varchar(30) NOT NULL,
    amount               numeric(14,2) NOT NULL,
    is_deleted_in_source boolean NOT NULL DEFAULT false,
    etl_batch_id         bigint,
    dw_created_at        timestamptz NOT NULL DEFAULT now(),
    dw_updated_at        timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------- fact_purchase_order_line ---
-- Grain: one row per PO line. Accumulating snapshot: receipt milestones are
-- recomputed every run from the goods receipts.
CREATE TABLE IF NOT EXISTS dw.fact_purchase_order_line (
    po_line_sk                 bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    po_date_key                integer NOT NULL REFERENCES dw.dim_date (date_key),
    expected_delivery_date_key integer NOT NULL REFERENCES dw.dim_date (date_key),
    supplier_sk                integer NOT NULL REFERENCES dw.dim_supplier (supplier_sk),
    ship_to_store_sk           integer NOT NULL REFERENCES dw.dim_store (store_sk),
    product_sk                 bigint  NOT NULL REFERENCES dw.dim_product (product_sk),
    first_receipt_date_key     integer NOT NULL REFERENCES dw.dim_date (date_key),
    last_receipt_date_key      integer NOT NULL REFERENCES dw.dim_date (date_key),
    po_line_id                 bigint  NOT NULL UNIQUE,
    po_id                      bigint  NOT NULL,
    po_number                  varchar(30) NOT NULL,
    line_no                    integer NOT NULL,
    po_type                    varchar(30) NOT NULL,
    ordered_qty                integer NOT NULL,
    unit_cost                  numeric(12,2) NOT NULL,
    vat_rate                   numeric(5,4)  NOT NULL,
    ordered_amount_ex_vat      numeric(14,2) NOT NULL,
    ordered_vat_amount         numeric(14,2) NOT NULL,
    ordered_amount_incl_vat    numeric(14,2) NOT NULL,
    payment_terms_days         integer,
    received_qty               integer NOT NULL,
    open_qty                   integer NOT NULL,
    over_received_qty          integer NOT NULL,
    receipt_count              integer NOT NULL,
    days_to_first_receipt      integer,
    days_late                  integer,           -- last receipt minus expected date (negative = early)
    is_fully_received          boolean NOT NULL,
    is_on_time                 boolean,           -- NULL until fully received or without expected date
    is_deleted_in_source       boolean NOT NULL DEFAULT false,
    etl_batch_id               bigint,
    dw_created_at              timestamptz NOT NULL DEFAULT now(),
    dw_updated_at              timestamptz NOT NULL DEFAULT now()
);

-- ----------------------------------------------- fact_goods_receipt_line ---
-- Grain: one row per goods receipt (GRN) line.
CREATE TABLE IF NOT EXISTS dw.fact_goods_receipt_line (
    grn_line_sk            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    received_date_key      integer NOT NULL REFERENCES dw.dim_date (date_key),
    po_date_key            integer NOT NULL REFERENCES dw.dim_date (date_key),
    store_sk               integer NOT NULL REFERENCES dw.dim_store (store_sk),
    supplier_sk            integer NOT NULL REFERENCES dw.dim_supplier (supplier_sk),
    product_sk             bigint  NOT NULL REFERENCES dw.dim_product (product_sk),
    grn_line_id            bigint  NOT NULL UNIQUE,
    grn_id                 bigint  NOT NULL,
    grn_number             varchar(40) NOT NULL,
    po_line_id             bigint  NOT NULL,
    po_number              varchar(30) NOT NULL,
    received_qty           integer NOT NULL,
    unit_cost              numeric(12,2) NOT NULL,
    vat_rate               numeric(5,4)  NOT NULL,
    received_amount_ex_vat numeric(14,2) NOT NULL,
    received_vat_amount    numeric(14,2) NOT NULL,
    is_store_mismatch      boolean NOT NULL,
    is_deleted_in_source   boolean NOT NULL DEFAULT false,
    etl_batch_id           bigint,
    dw_created_at          timestamptz NOT NULL DEFAULT now(),
    dw_updated_at          timestamptz NOT NULL DEFAULT now()
);

-- -------------------------------------------------------- fact_ap_invoice ---
-- Grain: one row per supplier invoice (one per GRN). Accumulating snapshot of
-- payments. Due date is imputed from payment terms when the ERP value is NULL.
CREATE TABLE IF NOT EXISTS dw.fact_ap_invoice (
    ap_invoice_sk          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    invoice_date_key       integer NOT NULL REFERENCES dw.dim_date (date_key),
    due_date_key           integer NOT NULL REFERENCES dw.dim_date (date_key),
    received_date_key      integer NOT NULL REFERENCES dw.dim_date (date_key),
    supplier_sk            integer NOT NULL REFERENCES dw.dim_supplier (supplier_sk),
    store_sk               integer NOT NULL REFERENCES dw.dim_store (store_sk),
    first_payment_date_key integer NOT NULL REFERENCES dw.dim_date (date_key),
    last_payment_date_key  integer NOT NULL REFERENCES dw.dim_date (date_key),
    ap_invoice_id          bigint  NOT NULL UNIQUE,
    invoice_number         varchar(50) NOT NULL,
    grn_number             varchar(40) NOT NULL,
    po_number              varchar(30) NOT NULL,
    amount_ex_vat          numeric(14,2) NOT NULL,
    vat_amount             numeric(14,2) NOT NULL,
    amount_incl_vat        numeric(14,2) NOT NULL,
    received_value_ex_vat  numeric(14,2) NOT NULL,
    match_variance_ex_vat  numeric(14,2) NOT NULL,   -- invoice minus received value
    paid_amount            numeric(14,2) NOT NULL,
    outstanding_amount     numeric(14,2) NOT NULL,
    payment_count          integer NOT NULL,
    days_to_settle         integer,
    source_payment_status  varchar(20) NOT NULL,
    derived_payment_status varchar(20) NOT NULL,
    is_due_date_imputed    boolean NOT NULL,
    is_supplier_mismatch   boolean NOT NULL,
    is_deleted_in_source   boolean NOT NULL DEFAULT false,
    etl_batch_id           bigint,
    dw_created_at          timestamptz NOT NULL DEFAULT now(),
    dw_updated_at          timestamptz NOT NULL DEFAULT now()
);

-- -------------------------------------------------------- fact_ap_payment ---
-- Grain: one row per AP payment.
CREATE TABLE IF NOT EXISTS dw.fact_ap_payment (
    ap_payment_sk        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    payment_date_key     integer NOT NULL REFERENCES dw.dim_date (date_key),
    invoice_date_key     integer NOT NULL REFERENCES dw.dim_date (date_key),
    due_date_key         integer NOT NULL REFERENCES dw.dim_date (date_key),
    supplier_sk          integer NOT NULL REFERENCES dw.dim_supplier (supplier_sk),
    ap_payment_id        bigint  NOT NULL UNIQUE,
    ap_invoice_id        bigint  NOT NULL,
    invoice_number       varchar(50) NOT NULL,
    amount               numeric(14,2) NOT NULL,
    days_from_invoice    integer NOT NULL,
    days_vs_due          integer,                  -- payment date minus due date (negative = early)
    is_deleted_in_source boolean NOT NULL DEFAULT false,
    etl_batch_id         bigint,
    dw_created_at        timestamptz NOT NULL DEFAULT now(),
    dw_updated_at        timestamptz NOT NULL DEFAULT now()
);

-- ------------------------------------------------ fact_inventory_movement ---
-- Grain: one row per stock movement (RECEIPT +, SALE -).
CREATE TABLE IF NOT EXISTS dw.fact_inventory_movement (
    movement_sk          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    movement_date_key    integer NOT NULL REFERENCES dw.dim_date (date_key),
    store_sk             integer NOT NULL REFERENCES dw.dim_store (store_sk),
    product_sk           bigint  NOT NULL REFERENCES dw.dim_product (product_sk),
    movement_id          bigint  NOT NULL UNIQUE,
    movement_type        varchar(20) NOT NULL,
    source_document_no   varchar(40),
    grn_line_id          bigint,
    order_line_id        bigint,
    qty_delta            integer NOT NULL,
    qty_in               integer NOT NULL,
    qty_out              integer NOT NULL,
    unit_cost            numeric(12,2),
    value_delta          numeric(14,2),
    is_deleted_in_source boolean NOT NULL DEFAULT false,
    etl_batch_id         bigint,
    dw_created_at        timestamptz NOT NULL DEFAULT now(),
    dw_updated_at        timestamptz NOT NULL DEFAULT now()
);

-- ------------------------------------------ fact_inventory_daily_snapshot ---
-- Grain: store x ERP product x day, from the first movement of the pair to the
-- business date. Valued at the last goods-receipt cost in that store.
CREATE TABLE IF NOT EXISTS dw.fact_inventory_daily_snapshot (
    snapshot_date_key  integer NOT NULL REFERENCES dw.dim_date (date_key),
    store_sk           integer NOT NULL REFERENCES dw.dim_store (store_sk),
    product_sk         bigint  NOT NULL REFERENCES dw.dim_product (product_sk),
    opening_qty        integer NOT NULL,
    qty_in             integer NOT NULL,
    qty_out            integer NOT NULL,
    closing_qty        integer NOT NULL,
    unit_cost_used     numeric(12,2),
    closing_value      numeric(14,2),
    reorder_level      integer,
    is_ranged          boolean NOT NULL,
    is_below_reorder   boolean NOT NULL,
    is_out_of_stock    boolean NOT NULL,
    etl_batch_id       bigint,
    dw_created_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (snapshot_date_key, store_sk, product_sk)
);

-- -------------------------------------------------- fact_store_assortment ---
-- Factless coverage (current state): ERP product listed in a store.
CREATE TABLE IF NOT EXISTS dw.fact_store_assortment (
    store_sk           integer NOT NULL REFERENCES dw.dim_store (store_sk),
    product_sk         bigint  NOT NULL REFERENCES dw.dim_product (product_sk),
    shelf_location     varchar(20),
    reorder_level      integer,
    reorder_qty        integer,
    is_active          boolean NOT NULL,
    etl_batch_id       bigint,
    dw_created_at      timestamptz NOT NULL DEFAULT now(),
    dw_updated_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (store_sk, product_sk)
);

-- -------------------------------------------------- fact_supplier_catalog ---
-- Factless coverage (current state): ERP product a supplier can supply.
CREATE TABLE IF NOT EXISTS dw.fact_supplier_catalog (
    supplier_sk        integer NOT NULL REFERENCES dw.dim_supplier (supplier_sk),
    product_sk         bigint  NOT NULL REFERENCES dw.dim_product (product_sk),
    is_preferred       boolean NOT NULL,
    etl_batch_id       bigint,
    dw_created_at      timestamptz NOT NULL DEFAULT now(),
    dw_updated_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (supplier_sk, product_sk)
);

-- ------------------------------------------------ fact_product_list_price ---
-- Grain: one row per ERP product price version (effective-dated).
CREATE TABLE IF NOT EXISTS dw.fact_product_list_price (
    list_price_sk        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_sk           bigint  NOT NULL REFERENCES dw.dim_product (product_sk),
    valid_from_date_key  integer NOT NULL REFERENCES dw.dim_date (date_key),
    valid_to_date_key    integer NOT NULL REFERENCES dw.dim_date (date_key),
    product_id           bigint  NOT NULL,
    valid_from           date    NOT NULL,
    valid_to             date    NOT NULL,
    list_price           numeric(12,2) NOT NULL,   -- VAT-inclusive
    previous_list_price  numeric(12,2),
    price_change_pct     numeric(9,2),
    is_current_price     boolean NOT NULL,
    is_deleted_in_source boolean NOT NULL DEFAULT false,
    etl_batch_id         bigint,
    dw_created_at        timestamptz NOT NULL DEFAULT now(),
    dw_updated_at        timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT uq_fact_list_price UNIQUE (product_id, valid_from)
);

-- --------------------------------------------------- bridge_product_match ---
-- Every match decision between a market product and an ERP product, with
-- validity dates (SCD Type 2 on the decision).
--   CONFIRMED  same product (manual, exact SKU, or SKU equal ignoring punctuation)
--   VARIANT    same variant family (colour or region suffix differs): carried as a variant
--   CANDIDATE  possible match that needs review; never used as a link
--   REJECTED   manual REJECT decision from seed/product_match_override.csv
CREATE TABLE IF NOT EXISTS dw.bridge_product_match (
    product_match_sk     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    market_product_sk    bigint  NOT NULL REFERENCES dw.dim_market_product (market_product_sk),
    product_id           bigint  NOT NULL,                 -- ERP durable key (dim_product.product_id)
    matched_product_sk   bigint  NOT NULL REFERENCES dw.dim_product (product_sk),
    match_status         varchar(10) NOT NULL,
    match_method         varchar(16) NOT NULL,
    match_confidence     numeric(3,2) NOT NULL,
    web_sku_norm         varchar(120) NOT NULL,
    erp_manufacturer_sku varchar(60)  NOT NULL,
    is_brand_conflict    boolean NOT NULL,
    decided_by           varchar(100) NOT NULL,
    review_note          text,
    decision_hash        char(32) NOT NULL,
    valid_from           date    NOT NULL,
    valid_to             date    NOT NULL,
    is_current           boolean NOT NULL,
    etl_batch_id         bigint,
    dw_created_at        timestamptz NOT NULL DEFAULT now(),
    dw_updated_at        timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT uq_bridge_version UNIQUE (market_product_sk, product_id, valid_from),
    CONSTRAINT ck_bridge_status CHECK (match_status IN ('CONFIRMED', 'VARIANT', 'CANDIDATE', 'REJECTED')),
    CONSTRAINT ck_bridge_method CHECK (match_method IN ('MANUAL', 'EXACT_SKU', 'NORMALIZED_SKU', 'VARIANT_FAMILY')),
    CONSTRAINT ck_bridge_validity CHECK (valid_to >= valid_from)
);
-- One current row per pair; at most one current CONFIRMED match per side.
CREATE UNIQUE INDEX IF NOT EXISTS uq_bridge_current_pair
    ON dw.bridge_product_match (market_product_sk, product_id) WHERE is_current;
CREATE UNIQUE INDEX IF NOT EXISTS uq_bridge_confirmed_market
    ON dw.bridge_product_match (market_product_sk) WHERE is_current AND match_status = 'CONFIRMED';
CREATE UNIQUE INDEX IF NOT EXISTS uq_bridge_confirmed_product
    ON dw.bridge_product_match (product_id) WHERE is_current AND match_status = 'CONFIRMED';

-- ---------------------------------------------- fact_web_listing_snapshot ---
-- Grain: one row per market product x web feed x scrape (CSV file).
-- product_sk is the ERP version valid on the scrape date, -2 when not in ERP.
CREATE TABLE IF NOT EXISTS dw.fact_web_listing_snapshot (
    web_listing_sk       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    snapshot_date_key    integer NOT NULL REFERENCES dw.dim_date (date_key),
    scrape_batch_sk      integer NOT NULL REFERENCES dw.dim_scrape_batch (scrape_batch_sk),
    web_source_sk        integer NOT NULL REFERENCES dw.dim_web_source (web_source_sk),
    market_product_sk    bigint  NOT NULL REFERENCES dw.dim_market_product (market_product_sk),
    product_sk           bigint  NOT NULL REFERENCES dw.dim_product (product_sk),
    erp_presence_status  varchar(16) NOT NULL,           -- as of the scrape date
    match_method         varchar(16),
    raw_sku              varchar(200) NOT NULL,
    listing_url          text,
    source_row_numbers   integer[] NOT NULL,
    raw_row_count        smallint NOT NULL,
    is_listing_page      boolean NOT NULL,
    web_price            numeric(12,2),                  -- consumer price, EGP, VAT-inclusive
    erp_list_price       numeric(12,2),                  -- ERP list price valid on the scrape date
    price_gap            numeric(12,2),                  -- web_price - erp_list_price
    price_index          numeric(8,4),                   -- web_price / erp_list_price
    etl_batch_id         bigint,
    dw_created_at        timestamptz NOT NULL DEFAULT now(),
    dw_updated_at        timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT uq_web_listing UNIQUE (scrape_batch_sk, web_source_sk, market_product_sk)
);

-- ------------------------------------------ fact_product_coverage_snapshot ---
-- Grain: one row per product (ERP, web or both) per business date.
-- universe_key = 'ERP:<product_id>' for ERP products (with or without a web
-- match), 'WEB:<market_product_key>' for market products without a match.
CREATE TABLE IF NOT EXISTS dw.fact_product_coverage_snapshot (
    coverage_sk           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    snapshot_date_key     integer NOT NULL REFERENCES dw.dim_date (date_key),
    product_sk            bigint  NOT NULL REFERENCES dw.dim_product (product_sk),
    market_product_sk     bigint  NOT NULL REFERENCES dw.dim_market_product (market_product_sk),
    universe_key          varchar(250) NOT NULL,
    catalog_presence      varchar(16) NOT NULL,
    availability_status   varchar(16) NOT NULL,
    is_on_web             boolean NOT NULL,
    is_in_erp             boolean NOT NULL,
    is_carried            boolean NOT NULL,
    is_erp_active         boolean NOT NULL,
    web_listing_count     integer NOT NULL,
    min_web_price         numeric(12,2),
    erp_list_price        numeric(12,2),
    stores_ranged_count   integer NOT NULL,
    stores_in_stock_count integer NOT NULL,
    on_hand_qty           integer NOT NULL,
    on_hand_value         numeric(14,2),
    units_sold_90d        integer NOT NULL,
    net_sales_90d         numeric(14,2) NOT NULL,       -- revenue orders only, ex VAT
    etl_batch_id          bigint,
    dw_created_at         timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT uq_coverage UNIQUE (snapshot_date_key, universe_key),
    CONSTRAINT ck_coverage_presence CHECK (catalog_presence IN ('BOTH', 'ERP_ONLY', 'WEB_ONLY', 'VARIANT_CARRIED')),
    CONSTRAINT ck_coverage_availability CHECK (availability_status IN
        ('NOT_IN_ERP', 'VARIANT_IN_ERP', 'ERP_INACTIVE', 'NOT_RANGED', 'OUT_OF_STOCK', 'IN_STOCK'))
);

-- ------------------------------------------------ fact_product_similarity ---
-- Grain: market product without a confirmed match x similar active ERP product
-- (same conformed category). Current state, rebuilt every run; top N per
-- market product with a score at or above the minimum.
CREATE TABLE IF NOT EXISTS dw.fact_product_similarity (
    similarity_sk          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    computed_date_key      integer NOT NULL REFERENCES dw.dim_date (date_key),
    market_product_sk      bigint  NOT NULL REFERENCES dw.dim_market_product (market_product_sk),
    product_sk             bigint  NOT NULL REFERENCES dw.dim_product (product_sk),
    category_sk            integer NOT NULL REFERENCES dw.dim_product_category (category_sk),
    similarity_rank        smallint NOT NULL,
    similarity_score       numeric(5,2) NOT NULL,
    score_brand            numeric(5,2) NOT NULL,
    score_capacity         numeric(5,2) NOT NULL,
    score_price            numeric(5,2) NOT NULL,
    score_variant          numeric(5,2) NOT NULL,
    score_features         numeric(5,2) NOT NULL,
    web_price              numeric(12,2),
    erp_list_price         numeric(12,2),
    price_diff             numeric(12,2),
    price_diff_pct         numeric(9,2),
    capacity_diff_pct      numeric(9,2),
    is_same_brand          boolean NOT NULL,
    is_same_variant_family boolean NOT NULL,
    etl_batch_id           bigint,
    dw_created_at          timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT uq_similarity UNIQUE (market_product_sk, product_sk)
);
