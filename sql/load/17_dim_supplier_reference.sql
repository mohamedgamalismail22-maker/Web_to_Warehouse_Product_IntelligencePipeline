-- =============================================================================
-- 17_dim_supplier_reference.sql  (Type 1)
-- dim_supplier, dim_sales_channel, dim_payment_method, dim_campaign.
-- Upsert on the ERP id; a row is only touched when a value really changed.
-- Parameters: batch_id
-- =============================================================================

-- @step: supplier_upsert
INSERT INTO dw.dim_supplier (supplier_id, supplier_name, payment_terms_days, is_active, etl_batch_id)
SELECT supplier_id, supplier_name, payment_terms_days, is_active, :batch_id
FROM stg.supplier
ON CONFLICT (supplier_id) DO UPDATE
SET supplier_name = EXCLUDED.supplier_name, payment_terms_days = EXCLUDED.payment_terms_days,
    is_active = EXCLUDED.is_active, etl_batch_id = EXCLUDED.etl_batch_id, dw_updated_at = now()
WHERE (dw.dim_supplier.supplier_name, dw.dim_supplier.payment_terms_days, dw.dim_supplier.is_active)
      IS DISTINCT FROM (EXCLUDED.supplier_name, EXCLUDED.payment_terms_days, EXCLUDED.is_active);

-- @step: channel_upsert
INSERT INTO dw.dim_sales_channel (channel_id, channel_name, is_online, etl_batch_id)
SELECT channel_id, channel_name, is_online, :batch_id
FROM stg.sales_channel
ON CONFLICT (channel_id) DO UPDATE
SET channel_name = EXCLUDED.channel_name, is_online = EXCLUDED.is_online,
    etl_batch_id = EXCLUDED.etl_batch_id, dw_updated_at = now()
WHERE (dw.dim_sales_channel.channel_name, dw.dim_sales_channel.is_online)
      IS DISTINCT FROM (EXCLUDED.channel_name, EXCLUDED.is_online);

-- @step: payment_method_upsert
INSERT INTO dw.dim_payment_method (payment_method_id, method_name, is_cash_on_delivery, is_installment, etl_batch_id)
SELECT payment_method_id, method_name, is_cash_on_delivery, is_installment, :batch_id
FROM stg.payment_method
ON CONFLICT (payment_method_id) DO UPDATE
SET method_name = EXCLUDED.method_name, is_cash_on_delivery = EXCLUDED.is_cash_on_delivery,
    is_installment = EXCLUDED.is_installment, etl_batch_id = EXCLUDED.etl_batch_id, dw_updated_at = now()
WHERE (dw.dim_payment_method.method_name, dw.dim_payment_method.is_cash_on_delivery,
       dw.dim_payment_method.is_installment)
      IS DISTINCT FROM (EXCLUDED.method_name, EXCLUDED.is_cash_on_delivery, EXCLUDED.is_installment);

-- @step: campaign_upsert
INSERT INTO dw.dim_campaign (campaign_id, campaign_name, campaign_family, start_date, end_date, duration_days,
                             etl_batch_id)
SELECT campaign_id, campaign_name, campaign_family, start_date, end_date,
       CASE WHEN start_date IS NOT NULL AND end_date IS NOT NULL THEN end_date - start_date + 1 END,
       :batch_id
FROM stg.campaign
ON CONFLICT (campaign_id) DO UPDATE
SET campaign_name = EXCLUDED.campaign_name, campaign_family = EXCLUDED.campaign_family,
    start_date = EXCLUDED.start_date, end_date = EXCLUDED.end_date, duration_days = EXCLUDED.duration_days,
    etl_batch_id = EXCLUDED.etl_batch_id, dw_updated_at = now()
WHERE (dw.dim_campaign.campaign_name, dw.dim_campaign.campaign_family, dw.dim_campaign.start_date,
       dw.dim_campaign.end_date, dw.dim_campaign.duration_days)
      IS DISTINCT FROM (EXCLUDED.campaign_name, EXCLUDED.campaign_family, EXCLUDED.start_date,
                        EXCLUDED.end_date, EXCLUDED.duration_days);
