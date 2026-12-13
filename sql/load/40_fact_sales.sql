-- =============================================================================
-- 40_fact_sales.sql
-- fact_sales_line, fact_sales_order, fact_sales_payment.
-- Upsert on the ERP id: a rerun with unchanged data inserts and updates nothing.
-- SCD2 dimensions are looked up "as of" the order date. ERP rows that disappear
-- are flagged is_deleted_in_source (never deleted). list_price is VAT-inclusive:
--   gross_amount      = quantity x list_price
--   net_amount_ex_vat = line_total_incl_vat - vat_amount
--   gross_profit      = net_amount_ex_vat - quantity x unit_cost
-- Parameters: batch_id
-- =============================================================================

-- @step: sales_line_upsert
INSERT INTO dw.fact_sales_line (
    order_date_key, order_time_key, product_sk, store_sk, customer_sk, sales_rep_sk, channel_sk, campaign_sk,
    order_profile_sk, order_line_id, order_id, order_number, line_no, discount_type, quantity,
    unit_list_price, gross_amount, discount_pct, discount_amount, unit_price_net, net_amount_ex_vat,
    vat_rate, vat_amount, line_total_incl_vat, unit_cost, cost_amount, gross_profit, is_deleted_in_source,
    etl_batch_id
)
SELECT etl.date_key(o.order_ts::date),
       etl.time_key(o.order_ts),
       COALESCE(dp.product_sk, -1),
       COALESCE(ds.store_sk, -1),
       COALESCE(dc.customer_sk, -1),
       COALESCE(de.employee_sk, -1),
       COALESCE(ch.channel_sk, -1),
       CASE WHEN l.campaign_id IS NULL THEN 0 ELSE COALESCE(cp.campaign_sk, -1) END,
       COALESCE(op.order_profile_sk, -1),
       l.order_line_id, l.order_id, o.order_number, l.line_no, l.discount_type, l.quantity,
       l.list_price,
       round(l.quantity * l.list_price, 2),
       l.discount_pct, l.discount_amount, l.unit_price_net,
       l.line_total_incl_vat - l.vat_amount,
       l.vat_rate, l.vat_amount, l.line_total_incl_vat, l.unit_cost,
       round(l.quantity * l.unit_cost, 2),
       l.line_total_incl_vat - l.vat_amount - round(l.quantity * l.unit_cost, 2),
       false, CAST(:batch_id AS bigint)
FROM stg.sales_order_line l
JOIN stg.sales_order o              ON o.order_id = l.order_id
LEFT JOIN dw.dim_product dp         ON dp.product_id = l.product_id
                                   AND o.order_ts::date BETWEEN dp.valid_from AND dp.valid_to
LEFT JOIN dw.dim_store ds           ON ds.store_id = o.store_id
                                   AND o.order_ts::date BETWEEN ds.valid_from AND ds.valid_to
LEFT JOIN dw.dim_customer dc        ON dc.customer_id = o.customer_id
                                   AND o.order_ts::date BETWEEN dc.valid_from AND dc.valid_to
LEFT JOIN dw.dim_employee de        ON de.employee_id = o.sales_rep_id
                                   AND o.order_ts::date BETWEEN de.valid_from AND de.valid_to
LEFT JOIN dw.dim_sales_channel ch   ON ch.channel_id = o.channel_id
LEFT JOIN dw.dim_campaign cp        ON cp.campaign_id = l.campaign_id
LEFT JOIN dw.dim_order_profile op   ON op.order_status = o.status
                                   AND op.delivery_method = COALESCE(o.delivery_method, '(none)')
ON CONFLICT (order_line_id) DO UPDATE SET
    order_date_key = EXCLUDED.order_date_key,
    order_time_key = EXCLUDED.order_time_key,
    product_sk = EXCLUDED.product_sk,
    store_sk = EXCLUDED.store_sk,
    customer_sk = EXCLUDED.customer_sk,
    sales_rep_sk = EXCLUDED.sales_rep_sk,
    channel_sk = EXCLUDED.channel_sk,
    campaign_sk = EXCLUDED.campaign_sk,
    order_profile_sk = EXCLUDED.order_profile_sk,
    order_id = EXCLUDED.order_id,
    order_number = EXCLUDED.order_number,
    line_no = EXCLUDED.line_no,
    discount_type = EXCLUDED.discount_type,
    quantity = EXCLUDED.quantity,
    unit_list_price = EXCLUDED.unit_list_price,
    gross_amount = EXCLUDED.gross_amount,
    discount_pct = EXCLUDED.discount_pct,
    discount_amount = EXCLUDED.discount_amount,
    unit_price_net = EXCLUDED.unit_price_net,
    net_amount_ex_vat = EXCLUDED.net_amount_ex_vat,
    vat_rate = EXCLUDED.vat_rate,
    vat_amount = EXCLUDED.vat_amount,
    line_total_incl_vat = EXCLUDED.line_total_incl_vat,
    unit_cost = EXCLUDED.unit_cost,
    cost_amount = EXCLUDED.cost_amount,
    gross_profit = EXCLUDED.gross_profit,
    is_deleted_in_source = EXCLUDED.is_deleted_in_source,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_sales_line.order_date_key, dw.fact_sales_line.order_time_key, dw.fact_sales_line.product_sk,
    dw.fact_sales_line.store_sk, dw.fact_sales_line.customer_sk, dw.fact_sales_line.sales_rep_sk,
    dw.fact_sales_line.channel_sk, dw.fact_sales_line.campaign_sk, dw.fact_sales_line.order_profile_sk,
    dw.fact_sales_line.order_id, dw.fact_sales_line.order_number, dw.fact_sales_line.line_no,
    dw.fact_sales_line.discount_type, dw.fact_sales_line.quantity, dw.fact_sales_line.unit_list_price,
    dw.fact_sales_line.gross_amount, dw.fact_sales_line.discount_pct, dw.fact_sales_line.discount_amount,
    dw.fact_sales_line.unit_price_net, dw.fact_sales_line.net_amount_ex_vat, dw.fact_sales_line.vat_rate,
    dw.fact_sales_line.vat_amount, dw.fact_sales_line.line_total_incl_vat, dw.fact_sales_line.unit_cost,
    dw.fact_sales_line.cost_amount, dw.fact_sales_line.gross_profit, dw.fact_sales_line.is_deleted_in_source
) IS DISTINCT FROM (
    EXCLUDED.order_date_key, EXCLUDED.order_time_key, EXCLUDED.product_sk, EXCLUDED.store_sk,
    EXCLUDED.customer_sk, EXCLUDED.sales_rep_sk, EXCLUDED.channel_sk, EXCLUDED.campaign_sk,
    EXCLUDED.order_profile_sk, EXCLUDED.order_id, EXCLUDED.order_number, EXCLUDED.line_no,
    EXCLUDED.discount_type, EXCLUDED.quantity, EXCLUDED.unit_list_price, EXCLUDED.gross_amount,
    EXCLUDED.discount_pct, EXCLUDED.discount_amount, EXCLUDED.unit_price_net, EXCLUDED.net_amount_ex_vat,
    EXCLUDED.vat_rate, EXCLUDED.vat_amount, EXCLUDED.line_total_incl_vat, EXCLUDED.unit_cost,
    EXCLUDED.cost_amount, EXCLUDED.gross_profit, EXCLUDED.is_deleted_in_source
);

-- @step: sales_line_flag_deleted
UPDATE dw.fact_sales_line f
SET is_deleted_in_source = true, etl_batch_id = :batch_id, dw_updated_at = now()
WHERE NOT f.is_deleted_in_source
  AND NOT EXISTS (SELECT 1 FROM stg.sales_order_line s WHERE s.order_line_id = f.order_line_id);

-- @step: sales_order_upsert
INSERT INTO dw.fact_sales_order (
    order_date_key, order_time_key, store_sk, customer_sk, sales_rep_sk, channel_sk, order_profile_sk,
    order_id, order_number, line_count, total_quantity, gross_amount, discount_amount, net_amount_ex_vat,
    vat_amount, merchandise_total_incl_vat, delivery_fee, order_total, cost_amount, gross_profit,
    paid_amount, payment_count, payment_balance, is_deleted_in_source, etl_batch_id
)
WITH la AS (
    SELECT order_id,
           count(*)                                   AS line_count,
           sum(quantity)                              AS total_quantity,
           sum(round(quantity * list_price, 2))       AS gross_amount,
           sum(discount_amount)                       AS discount_amount,
           sum(line_total_incl_vat - vat_amount)      AS net_amount_ex_vat,
           sum(vat_amount)                            AS vat_amount,
           sum(line_total_incl_vat)                   AS merchandise_total,
           sum(round(quantity * unit_cost, 2))        AS cost_amount
    FROM stg.sales_order_line
    GROUP BY order_id
), pa AS (
    SELECT order_id, sum(amount) AS paid_amount, count(*) AS payment_count
    FROM stg.order_payment
    GROUP BY order_id
)
SELECT etl.date_key(o.order_ts::date),
       etl.time_key(o.order_ts),
       COALESCE(ds.store_sk, -1),
       COALESCE(dc.customer_sk, -1),
       COALESCE(de.employee_sk, -1),
       COALESCE(ch.channel_sk, -1),
       COALESCE(op.order_profile_sk, -1),
       o.order_id, o.order_number,
       COALESCE(la.line_count, 0),
       COALESCE(la.total_quantity, 0),
       COALESCE(la.gross_amount, 0),
       COALESCE(la.discount_amount, 0),
       COALESCE(la.net_amount_ex_vat, 0),
       COALESCE(la.vat_amount, 0),
       COALESCE(la.merchandise_total, 0),
       o.delivery_fee,
       COALESCE(la.merchandise_total, 0) + o.delivery_fee,
       COALESCE(la.cost_amount, 0),
       COALESCE(la.net_amount_ex_vat, 0) - COALESCE(la.cost_amount, 0),
       COALESCE(pa.paid_amount, 0),
       COALESCE(pa.payment_count, 0),
       COALESCE(la.merchandise_total, 0) + o.delivery_fee - COALESCE(pa.paid_amount, 0),
       false, CAST(:batch_id AS bigint)
FROM stg.sales_order o
LEFT JOIN la                        ON la.order_id = o.order_id
LEFT JOIN pa                        ON pa.order_id = o.order_id
LEFT JOIN dw.dim_store ds           ON ds.store_id = o.store_id
                                   AND o.order_ts::date BETWEEN ds.valid_from AND ds.valid_to
LEFT JOIN dw.dim_customer dc        ON dc.customer_id = o.customer_id
                                   AND o.order_ts::date BETWEEN dc.valid_from AND dc.valid_to
LEFT JOIN dw.dim_employee de        ON de.employee_id = o.sales_rep_id
                                   AND o.order_ts::date BETWEEN de.valid_from AND de.valid_to
LEFT JOIN dw.dim_sales_channel ch   ON ch.channel_id = o.channel_id
LEFT JOIN dw.dim_order_profile op   ON op.order_status = o.status
                                   AND op.delivery_method = COALESCE(o.delivery_method, '(none)')
ON CONFLICT (order_id) DO UPDATE SET
    order_date_key = EXCLUDED.order_date_key,
    order_time_key = EXCLUDED.order_time_key,
    store_sk = EXCLUDED.store_sk,
    customer_sk = EXCLUDED.customer_sk,
    sales_rep_sk = EXCLUDED.sales_rep_sk,
    channel_sk = EXCLUDED.channel_sk,
    order_profile_sk = EXCLUDED.order_profile_sk,
    order_number = EXCLUDED.order_number,
    line_count = EXCLUDED.line_count,
    total_quantity = EXCLUDED.total_quantity,
    gross_amount = EXCLUDED.gross_amount,
    discount_amount = EXCLUDED.discount_amount,
    net_amount_ex_vat = EXCLUDED.net_amount_ex_vat,
    vat_amount = EXCLUDED.vat_amount,
    merchandise_total_incl_vat = EXCLUDED.merchandise_total_incl_vat,
    delivery_fee = EXCLUDED.delivery_fee,
    order_total = EXCLUDED.order_total,
    cost_amount = EXCLUDED.cost_amount,
    gross_profit = EXCLUDED.gross_profit,
    paid_amount = EXCLUDED.paid_amount,
    payment_count = EXCLUDED.payment_count,
    payment_balance = EXCLUDED.payment_balance,
    is_deleted_in_source = EXCLUDED.is_deleted_in_source,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_sales_order.order_date_key, dw.fact_sales_order.order_time_key, dw.fact_sales_order.store_sk,
    dw.fact_sales_order.customer_sk, dw.fact_sales_order.sales_rep_sk, dw.fact_sales_order.channel_sk,
    dw.fact_sales_order.order_profile_sk, dw.fact_sales_order.order_number, dw.fact_sales_order.line_count,
    dw.fact_sales_order.total_quantity, dw.fact_sales_order.gross_amount,
    dw.fact_sales_order.discount_amount, dw.fact_sales_order.net_amount_ex_vat,
    dw.fact_sales_order.vat_amount, dw.fact_sales_order.merchandise_total_incl_vat,
    dw.fact_sales_order.delivery_fee, dw.fact_sales_order.order_total, dw.fact_sales_order.cost_amount,
    dw.fact_sales_order.gross_profit, dw.fact_sales_order.paid_amount, dw.fact_sales_order.payment_count,
    dw.fact_sales_order.payment_balance, dw.fact_sales_order.is_deleted_in_source
) IS DISTINCT FROM (
    EXCLUDED.order_date_key, EXCLUDED.order_time_key, EXCLUDED.store_sk, EXCLUDED.customer_sk,
    EXCLUDED.sales_rep_sk, EXCLUDED.channel_sk, EXCLUDED.order_profile_sk, EXCLUDED.order_number,
    EXCLUDED.line_count, EXCLUDED.total_quantity, EXCLUDED.gross_amount, EXCLUDED.discount_amount,
    EXCLUDED.net_amount_ex_vat, EXCLUDED.vat_amount, EXCLUDED.merchandise_total_incl_vat,
    EXCLUDED.delivery_fee, EXCLUDED.order_total, EXCLUDED.cost_amount, EXCLUDED.gross_profit,
    EXCLUDED.paid_amount, EXCLUDED.payment_count, EXCLUDED.payment_balance, EXCLUDED.is_deleted_in_source
);

-- @step: sales_order_flag_deleted
UPDATE dw.fact_sales_order f
SET is_deleted_in_source = true, etl_batch_id = :batch_id, dw_updated_at = now()
WHERE NOT f.is_deleted_in_source
  AND NOT EXISTS (SELECT 1 FROM stg.sales_order s WHERE s.order_id = f.order_id);

-- @step: sales_payment_upsert
INSERT INTO dw.fact_sales_payment (
    order_date_key, store_sk, customer_sk, channel_sk, payment_method_sk, order_profile_sk, order_payment_id,
    order_id, order_number, amount, is_deleted_in_source, etl_batch_id
)
SELECT etl.date_key(o.order_ts::date),
       COALESCE(ds.store_sk, -1),
       COALESCE(dc.customer_sk, -1),
       COALESCE(ch.channel_sk, -1),
       COALESCE(pm.payment_method_sk, -1),
       COALESCE(op.order_profile_sk, -1),
       p.order_payment_id, p.order_id, o.order_number, p.amount,
       false, CAST(:batch_id AS bigint)
FROM stg.order_payment p
JOIN stg.sales_order o              ON o.order_id = p.order_id
LEFT JOIN dw.dim_store ds           ON ds.store_id = o.store_id
                                   AND o.order_ts::date BETWEEN ds.valid_from AND ds.valid_to
LEFT JOIN dw.dim_customer dc        ON dc.customer_id = o.customer_id
                                   AND o.order_ts::date BETWEEN dc.valid_from AND dc.valid_to
LEFT JOIN dw.dim_sales_channel ch   ON ch.channel_id = o.channel_id
LEFT JOIN dw.dim_payment_method pm  ON pm.payment_method_id = p.payment_method_id
LEFT JOIN dw.dim_order_profile op   ON op.order_status = o.status
                                   AND op.delivery_method = COALESCE(o.delivery_method, '(none)')
ON CONFLICT (order_payment_id) DO UPDATE SET
    order_date_key = EXCLUDED.order_date_key,
    store_sk = EXCLUDED.store_sk,
    customer_sk = EXCLUDED.customer_sk,
    channel_sk = EXCLUDED.channel_sk,
    payment_method_sk = EXCLUDED.payment_method_sk,
    order_profile_sk = EXCLUDED.order_profile_sk,
    order_id = EXCLUDED.order_id,
    order_number = EXCLUDED.order_number,
    amount = EXCLUDED.amount,
    is_deleted_in_source = EXCLUDED.is_deleted_in_source,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_sales_payment.order_date_key, dw.fact_sales_payment.store_sk, dw.fact_sales_payment.customer_sk,
    dw.fact_sales_payment.channel_sk, dw.fact_sales_payment.payment_method_sk,
    dw.fact_sales_payment.order_profile_sk, dw.fact_sales_payment.order_id,
    dw.fact_sales_payment.order_number, dw.fact_sales_payment.amount,
    dw.fact_sales_payment.is_deleted_in_source
) IS DISTINCT FROM (
    EXCLUDED.order_date_key, EXCLUDED.store_sk, EXCLUDED.customer_sk, EXCLUDED.channel_sk,
    EXCLUDED.payment_method_sk, EXCLUDED.order_profile_sk, EXCLUDED.order_id, EXCLUDED.order_number,
    EXCLUDED.amount, EXCLUDED.is_deleted_in_source
);

-- @step: sales_payment_flag_deleted
UPDATE dw.fact_sales_payment f
SET is_deleted_in_source = true, etl_batch_id = :batch_id, dw_updated_at = now()
WHERE NOT f.is_deleted_in_source
  AND NOT EXISTS (SELECT 1 FROM stg.order_payment s WHERE s.order_payment_id = f.order_payment_id);
