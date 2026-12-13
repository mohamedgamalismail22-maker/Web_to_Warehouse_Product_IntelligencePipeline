-- =============================================================================
-- 03_staging_tables.sql
-- Raw landing tables. One mirror per MySQL table (same column names) plus the
-- raw CSV rows. Every run truncates and reloads them with COPY.
--
-- Type mapping from MySQL:
--   SMALLINT UNSIGNED -> integer   (0..65535 does not fit PostgreSQL smallint)
--   INT UNSIGNED      -> bigint    (0..4294967295 does not fit integer)
--   BIGINT UNSIGNED   -> bigint
--   BOOLEAN/TINYINT(1)-> boolean, DATETIME -> timestamp, DECIMAL -> numeric
-- =============================================================================

CREATE TABLE IF NOT EXISTS stg.governorate (
    governorate_id     integer      NOT NULL PRIMARY KEY,
    governorate_name   varchar(100) NOT NULL,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.brand (
    brand_id           integer      NOT NULL PRIMARY KEY,
    brand_name         varchar(100) NOT NULL,
    is_generic         boolean      NOT NULL,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.product_category (
    category_id        integer      NOT NULL PRIMARY KEY,
    parent_category_id integer,
    category_name      varchar(150) NOT NULL,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.sales_channel (
    channel_id         integer      NOT NULL PRIMARY KEY,
    channel_name       varchar(50)  NOT NULL,
    is_online          boolean      NOT NULL,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.payment_method (
    payment_method_id   integer     NOT NULL PRIMARY KEY,
    method_name         varchar(50) NOT NULL,
    is_cash_on_delivery boolean     NOT NULL,
    is_installment      boolean     NOT NULL,
    etl_batch_id        bigint      NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.campaign (
    campaign_id        integer      NOT NULL PRIMARY KEY,
    campaign_name      varchar(100) NOT NULL,
    campaign_family    varchar(100),
    start_date         date,
    end_date           date,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.store (
    store_id           integer      NOT NULL PRIMARY KEY,
    store_code         varchar(10)  NOT NULL,
    store_name         varchar(150) NOT NULL,
    governorate_id     integer      NOT NULL,
    city               varchar(100),
    address            varchar(255),
    phone              varchar(30),
    opened_date        date,
    is_active          boolean      NOT NULL,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.supplier (
    supplier_id        integer      NOT NULL PRIMARY KEY,
    supplier_name      varchar(150) NOT NULL,
    payment_terms_days integer,
    is_active          boolean      NOT NULL,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.product (
    product_id         bigint       NOT NULL PRIMARY KEY,
    product_code       varchar(30)  NOT NULL,
    manufacturer_sku   varchar(60)  NOT NULL,
    product_name       varchar(255) NOT NULL,
    brand_id           integer      NOT NULL,
    category_id        integer      NOT NULL,
    source_category    varchar(150),
    needs_review       boolean      NOT NULL,
    review_reason      varchar(255),
    is_active          boolean      NOT NULL,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.customer (
    customer_id        bigint       NOT NULL PRIMARY KEY,
    customer_code      varchar(20)  NOT NULL,
    full_name          varchar(150) NOT NULL,
    phone_e164         varchar(20)  NOT NULL,
    governorate_id     integer      NOT NULL,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.employee (
    employee_id        bigint       NOT NULL PRIMARY KEY,
    full_name          varchar(150) NOT NULL,
    store_id           integer,
    role               varchar(50)  NOT NULL,
    is_active          boolean      NOT NULL,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.product_price (
    product_id         bigint        NOT NULL,
    valid_from         date          NOT NULL,
    list_price         numeric(12,2) NOT NULL,
    etl_batch_id       bigint        NOT NULL,
    PRIMARY KEY (product_id, valid_from)
);

CREATE TABLE IF NOT EXISTS stg.store_product (
    store_id           integer      NOT NULL,
    product_id         bigint       NOT NULL,
    shelf_location     varchar(20),
    reorder_level      integer,
    reorder_qty        integer,
    is_active          boolean      NOT NULL,
    etl_batch_id       bigint       NOT NULL,
    PRIMARY KEY (store_id, product_id)
);

CREATE TABLE IF NOT EXISTS stg.supplier_product (
    supplier_id        integer      NOT NULL,
    product_id         bigint       NOT NULL,
    is_preferred       boolean      NOT NULL,
    etl_batch_id       bigint       NOT NULL,
    PRIMARY KEY (supplier_id, product_id)
);

CREATE TABLE IF NOT EXISTS stg.sales_order (
    order_id           bigint        NOT NULL PRIMARY KEY,
    order_number       varchar(30)   NOT NULL,
    order_ts           timestamp     NOT NULL,
    store_id           integer       NOT NULL,
    channel_id         integer       NOT NULL,
    customer_id        bigint        NOT NULL,
    sales_rep_id       bigint        NOT NULL,
    delivery_method    varchar(30),
    delivery_fee       numeric(10,2) NOT NULL,
    status             varchar(20)   NOT NULL,
    etl_batch_id       bigint        NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.sales_order_line (
    order_line_id       bigint        NOT NULL PRIMARY KEY,
    order_id            bigint        NOT NULL,
    line_no             integer       NOT NULL,
    product_id          bigint        NOT NULL,
    quantity            bigint        NOT NULL,
    list_price          numeric(12,2) NOT NULL,
    discount_type       varchar(20)   NOT NULL,
    campaign_id         integer,
    discount_pct        numeric(5,2)  NOT NULL,
    discount_amount     numeric(14,2) NOT NULL,
    unit_price_net      numeric(12,2) NOT NULL,
    line_total_incl_vat numeric(14,2) NOT NULL,
    vat_rate            numeric(5,4)  NOT NULL,
    vat_amount          numeric(14,2) NOT NULL,
    unit_cost           numeric(12,2) NOT NULL,
    etl_batch_id        bigint        NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.order_payment (
    order_payment_id   bigint        NOT NULL PRIMARY KEY,
    order_id           bigint        NOT NULL,
    payment_method_id  integer       NOT NULL,
    amount             numeric(14,2) NOT NULL,
    etl_batch_id       bigint        NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.purchase_order (
    po_id              bigint       NOT NULL PRIMARY KEY,
    po_number          varchar(30)  NOT NULL,
    supplier_id        integer      NOT NULL,
    ship_to_store_id   integer      NOT NULL,
    po_date            date         NOT NULL,
    po_type            varchar(30)  NOT NULL,
    payment_terms_days integer,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.purchase_order_line (
    po_line_id             bigint        NOT NULL PRIMARY KEY,
    po_id                  bigint        NOT NULL,
    line_no                integer       NOT NULL,
    product_id             bigint        NOT NULL,
    ordered_qty            bigint        NOT NULL,
    unit_cost              numeric(12,2) NOT NULL,
    vat_rate               numeric(5,4)  NOT NULL,
    expected_delivery_date date,
    etl_batch_id           bigint        NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.goods_receipt (
    grn_id             bigint       NOT NULL PRIMARY KEY,
    grn_number         varchar(40)  NOT NULL,
    po_id              bigint       NOT NULL,
    store_id           integer      NOT NULL,
    received_date      date         NOT NULL,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.goods_receipt_line (
    grn_line_id        bigint       NOT NULL PRIMARY KEY,
    grn_id             bigint       NOT NULL,
    po_line_id         bigint       NOT NULL,
    received_qty       bigint       NOT NULL,
    etl_batch_id       bigint       NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.ap_invoice (
    ap_invoice_id      bigint        NOT NULL PRIMARY KEY,
    invoice_number     varchar(50)   NOT NULL,
    supplier_id        integer       NOT NULL,
    grn_id             bigint        NOT NULL,
    invoice_date       date          NOT NULL,
    due_date           date,
    amount_ex_vat      numeric(14,2) NOT NULL,
    vat_amount         numeric(14,2) NOT NULL,
    amount_incl_vat    numeric(14,2) NOT NULL,
    payment_status     varchar(20)   NOT NULL,
    etl_batch_id       bigint        NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.ap_payment (
    ap_payment_id      bigint        NOT NULL PRIMARY KEY,
    ap_invoice_id      bigint        NOT NULL,
    payment_date       date          NOT NULL,
    amount             numeric(14,2) NOT NULL,
    etl_batch_id       bigint        NOT NULL
);

CREATE TABLE IF NOT EXISTS stg.stock_movement (
    movement_id        bigint        NOT NULL PRIMARY KEY,
    store_id           integer       NOT NULL,
    product_id         bigint        NOT NULL,
    movement_type      varchar(20)   NOT NULL,
    movement_date      date          NOT NULL,
    qty_delta          integer       NOT NULL,
    unit_cost          numeric(12,2),
    grn_line_id        bigint,
    order_line_id      bigint,
    etl_batch_id       bigint        NOT NULL
);

-- Raw CSV rows exactly as read (all text). source_row_number is the 1-based
-- data record number (header excluded), not the physical line number.
CREATE TABLE IF NOT EXISTS stg.web_product_raw (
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
    etl_batch_id       bigint       NOT NULL,
    PRIMARY KEY (file_sha256, source_row_number)
);
