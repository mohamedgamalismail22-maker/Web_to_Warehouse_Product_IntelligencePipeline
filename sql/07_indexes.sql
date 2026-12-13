-- =============================================================================
-- 07_indexes.sql
-- Secondary indexes for ETL lookups and BI queries. Run as dw_etl.
-- Primary keys, unique keys and the partial unique indexes that enforce
-- integrity are created with their tables in 05 and 06.
-- =============================================================================

-- SCD2 "as of date" lookups: natural key + validity range.
CREATE INDEX IF NOT EXISTS ix_dim_product_nk_range  ON dw.dim_product  (product_id, valid_from, valid_to);
CREATE INDEX IF NOT EXISTS ix_dim_store_nk_range    ON dw.dim_store    (store_id, valid_from, valid_to);
CREATE INDEX IF NOT EXISTS ix_dim_customer_nk_range ON dw.dim_customer (customer_id, valid_from, valid_to);
CREATE INDEX IF NOT EXISTS ix_dim_employee_nk_range ON dw.dim_employee (employee_id, valid_from, valid_to);

-- Product attributes used for grouping and matching.
CREATE INDEX IF NOT EXISTS ix_dim_product_brand     ON dw.dim_product (brand_sk);
CREATE INDEX IF NOT EXISTS ix_dim_product_category  ON dw.dim_product (category_sk);
CREATE INDEX IF NOT EXISTS ix_dim_product_family    ON dw.dim_product (variant_family);
CREATE INDEX IF NOT EXISTS ix_dim_product_sku_norm  ON dw.dim_product (sku_norm);

CREATE INDEX IF NOT EXISTS ix_market_sku_norm       ON dw.dim_market_product (sku_norm);
CREATE INDEX IF NOT EXISTS ix_market_sku_compact    ON dw.dim_market_product (sku_compact);
CREATE INDEX IF NOT EXISTS ix_market_family         ON dw.dim_market_product (variant_family);
CREATE INDEX IF NOT EXISTS ix_market_brand          ON dw.dim_market_product (brand_sk);
CREATE INDEX IF NOT EXISTS ix_market_category       ON dw.dim_market_product (category_sk);
CREATE INDEX IF NOT EXISTS ix_market_presence       ON dw.dim_market_product (erp_presence_status) WHERE is_currently_listed;
CREATE INDEX IF NOT EXISTS ix_market_specs_gin      ON dw.dim_market_product USING gin (specs_jsonb);

CREATE INDEX IF NOT EXISTS ix_bridge_product        ON dw.bridge_product_match (product_id) WHERE is_current;
CREATE INDEX IF NOT EXISTS ix_bridge_market_status  ON dw.bridge_product_match (market_product_sk, match_status, valid_from, valid_to);

-- Fact foreign keys and date filters.
CREATE INDEX IF NOT EXISTS ix_fsl_date      ON dw.fact_sales_line (order_date_key);
CREATE INDEX IF NOT EXISTS ix_fsl_product   ON dw.fact_sales_line (product_sk);
CREATE INDEX IF NOT EXISTS ix_fsl_store     ON dw.fact_sales_line (store_sk);
CREATE INDEX IF NOT EXISTS ix_fsl_customer  ON dw.fact_sales_line (customer_sk);
CREATE INDEX IF NOT EXISTS ix_fsl_rep       ON dw.fact_sales_line (sales_rep_sk);
CREATE INDEX IF NOT EXISTS ix_fsl_channel   ON dw.fact_sales_line (channel_sk);
CREATE INDEX IF NOT EXISTS ix_fsl_campaign  ON dw.fact_sales_line (campaign_sk);
CREATE INDEX IF NOT EXISTS ix_fsl_profile   ON dw.fact_sales_line (order_profile_sk);
CREATE INDEX IF NOT EXISTS ix_fsl_order     ON dw.fact_sales_line (order_id);

CREATE INDEX IF NOT EXISTS ix_fso_date      ON dw.fact_sales_order (order_date_key);
CREATE INDEX IF NOT EXISTS ix_fso_store     ON dw.fact_sales_order (store_sk);
CREATE INDEX IF NOT EXISTS ix_fso_customer  ON dw.fact_sales_order (customer_sk);
CREATE INDEX IF NOT EXISTS ix_fso_profile   ON dw.fact_sales_order (order_profile_sk);

CREATE INDEX IF NOT EXISTS ix_fsp_date      ON dw.fact_sales_payment (order_date_key);
CREATE INDEX IF NOT EXISTS ix_fsp_method    ON dw.fact_sales_payment (payment_method_sk);
CREATE INDEX IF NOT EXISTS ix_fsp_order     ON dw.fact_sales_payment (order_id);

CREATE INDEX IF NOT EXISTS ix_fpol_date     ON dw.fact_purchase_order_line (po_date_key);
CREATE INDEX IF NOT EXISTS ix_fpol_supplier ON dw.fact_purchase_order_line (supplier_sk);
CREATE INDEX IF NOT EXISTS ix_fpol_product  ON dw.fact_purchase_order_line (product_sk);
CREATE INDEX IF NOT EXISTS ix_fpol_store    ON dw.fact_purchase_order_line (ship_to_store_sk);

CREATE INDEX IF NOT EXISTS ix_fgrl_date     ON dw.fact_goods_receipt_line (received_date_key);
CREATE INDEX IF NOT EXISTS ix_fgrl_supplier ON dw.fact_goods_receipt_line (supplier_sk);
CREATE INDEX IF NOT EXISTS ix_fgrl_product  ON dw.fact_goods_receipt_line (product_sk);
CREATE INDEX IF NOT EXISTS ix_fgrl_po_line  ON dw.fact_goods_receipt_line (po_line_id);

CREATE INDEX IF NOT EXISTS ix_fapi_date     ON dw.fact_ap_invoice (invoice_date_key);
CREATE INDEX IF NOT EXISTS ix_fapi_due      ON dw.fact_ap_invoice (due_date_key);
CREATE INDEX IF NOT EXISTS ix_fapi_supplier ON dw.fact_ap_invoice (supplier_sk);

CREATE INDEX IF NOT EXISTS ix_fapp_date     ON dw.fact_ap_payment (payment_date_key);
CREATE INDEX IF NOT EXISTS ix_fapp_supplier ON dw.fact_ap_payment (supplier_sk);
CREATE INDEX IF NOT EXISTS ix_fapp_invoice  ON dw.fact_ap_payment (ap_invoice_id);

CREATE INDEX IF NOT EXISTS ix_fim_date      ON dw.fact_inventory_movement (movement_date_key);
CREATE INDEX IF NOT EXISTS ix_fim_store_prd ON dw.fact_inventory_movement (store_sk, product_sk);

CREATE INDEX IF NOT EXISTS ix_fids_product  ON dw.fact_inventory_daily_snapshot (product_sk, snapshot_date_key);
CREATE INDEX IF NOT EXISTS ix_fids_store    ON dw.fact_inventory_daily_snapshot (store_sk, snapshot_date_key);

CREATE INDEX IF NOT EXISTS ix_fsa_product   ON dw.fact_store_assortment (product_sk);
CREATE INDEX IF NOT EXISTS ix_fsc_product   ON dw.fact_supplier_catalog (product_sk);

CREATE INDEX IF NOT EXISTS ix_flp_product_range ON dw.fact_product_list_price (product_id, valid_from, valid_to);
CREATE INDEX IF NOT EXISTS ix_flp_product_sk    ON dw.fact_product_list_price (product_sk);

CREATE INDEX IF NOT EXISTS ix_fwl_date      ON dw.fact_web_listing_snapshot (snapshot_date_key);
CREATE INDEX IF NOT EXISTS ix_fwl_market    ON dw.fact_web_listing_snapshot (market_product_sk, scrape_batch_sk);
CREATE INDEX IF NOT EXISTS ix_fwl_product   ON dw.fact_web_listing_snapshot (product_sk);

CREATE INDEX IF NOT EXISTS ix_fpcs_product  ON dw.fact_product_coverage_snapshot (product_sk);
CREATE INDEX IF NOT EXISTS ix_fpcs_market   ON dw.fact_product_coverage_snapshot (market_product_sk);
CREATE INDEX IF NOT EXISTS ix_fpcs_status   ON dw.fact_product_coverage_snapshot (snapshot_date_key, catalog_presence, availability_status);

CREATE INDEX IF NOT EXISTS ix_fps_product   ON dw.fact_product_similarity (product_sk);
CREATE INDEX IF NOT EXISTS ix_fps_category  ON dw.fact_product_similarity (category_sk);
