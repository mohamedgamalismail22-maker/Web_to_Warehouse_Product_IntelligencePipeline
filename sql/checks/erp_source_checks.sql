-- =============================================================================
-- erp_source_checks.sql
-- Data quality checks on the staged ERP data, run before the warehouse load.
-- Every step returns rows: check_name, severity, passed, failed_count,
-- total_count, details. Results are stored in etl.dq_result (group ERP_SOURCE).
-- WARN/INFO findings never stop the load; ERROR findings fail the batch.
-- Parameters: business_date
-- =============================================================================

-- @step: sales_line_total_formula
SELECT 'sales_line_total_equals_qty_x_list_minus_discount' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE abs(line_total_incl_vat - (quantity * list_price - discount_amount)) > 0.05) = 0 AS passed,
       count(*) FILTER (WHERE abs(line_total_incl_vat - (quantity * list_price - discount_amount)) > 0.05) AS failed_count,
       count(*) AS total_count,
       'list_price is VAT-inclusive: line_total_incl_vat should equal quantity x list_price - discount_amount' AS details
FROM stg.sales_order_line;

-- @step: sales_vat_formula
SELECT 'sales_vat_amount_matches_vat_rate' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE abs(vat_amount - round(line_total_incl_vat * vat_rate / (1 + vat_rate), 2)) > 0.05) = 0,
       count(*) FILTER (WHERE abs(vat_amount - round(line_total_incl_vat * vat_rate / (1 + vat_rate), 2)) > 0.05),
       count(*),
       'vat_amount should equal line_total_incl_vat x vat_rate / (1 + vat_rate)'
FROM stg.sales_order_line;

-- @step: sales_discount_campaign_consistency
SELECT 'sales_campaign_discount_has_campaign' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE (discount_type = 'CAMPAIGN') <> (campaign_id IS NOT NULL)) = 0,
       count(*) FILTER (WHERE (discount_type = 'CAMPAIGN') <> (campaign_id IS NOT NULL)),
       count(*),
       'discount_type CAMPAIGN must have a campaign_id and the other types must not'
FROM stg.sales_order_line;

-- @step: sales_campaign_dates
SELECT 'sales_order_inside_campaign_dates' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE o.order_ts::date NOT BETWEEN COALESCE(c.start_date, DATE '1900-01-01')
                                                    AND COALESCE(c.end_date, DATE '9999-12-31')) = 0,
       count(*) FILTER (WHERE o.order_ts::date NOT BETWEEN COALESCE(c.start_date, DATE '1900-01-01')
                                                    AND COALESCE(c.end_date, DATE '9999-12-31')),
       count(*),
       'lines with a campaign ordered outside the campaign start and end dates'
FROM stg.sales_order_line l
JOIN stg.sales_order o ON o.order_id = l.order_id
JOIN stg.campaign c    ON c.campaign_id = l.campaign_id;

-- @step: sales_payment_reconciliation
WITH t AS (
    SELECT o.order_id, o.status,
           COALESCE((SELECT sum(line_total_incl_vat) FROM stg.sales_order_line l WHERE l.order_id = o.order_id), 0)
             + o.delivery_fee AS order_total,
           COALESCE((SELECT sum(amount) FROM stg.order_payment p WHERE p.order_id = o.order_id), 0) AS paid
    FROM stg.sales_order o
)
SELECT 'sales_payments_equal_order_total_for_revenue_orders' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE abs(order_total - paid) > 0.05) = 0,
       count(*) FILTER (WHERE abs(order_total - paid) > 0.05),
       count(*),
       'revenue orders whose payments differ from lines + delivery fee'
FROM t
WHERE lower(btrim(t.status)) = ANY (CAST(:revenue_statuses AS text[]));

-- @step: sales_revenue_status_present
SELECT 'sales_revenue_status_found' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE lower(btrim(status)) = ANY (CAST(:revenue_statuses AS text[]))) > 0 OR count(*) = 0,
       CASE WHEN count(*) > 0 AND count(*) FILTER (WHERE lower(btrim(status)) = ANY (CAST(:revenue_statuses AS text[]))) = 0
            THEN 1 ELSE 0 END,
       count(*),
       'statuses in the ERP: ' || COALESCE((SELECT string_agg(DISTINCT status, ', ') FROM stg.sales_order), 'none')
FROM stg.sales_order;

-- @step: sales_future_orders
SELECT 'sales_orders_not_in_future' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE order_ts::date > CAST(:business_date AS date) + 1) = 0,
       count(*) FILTER (WHERE order_ts::date > CAST(:business_date AS date) + 1),
       count(*),
       'orders dated after the business date'
FROM stg.sales_order;

-- @step: purchasing_over_receipt
WITH r AS (
    SELECT pl.po_line_id, pl.ordered_qty, COALESCE(sum(gl.received_qty), 0) AS received
    FROM stg.purchase_order_line pl
    LEFT JOIN stg.goods_receipt_line gl ON gl.po_line_id = pl.po_line_id
    GROUP BY pl.po_line_id, pl.ordered_qty
)
SELECT 'purchasing_received_not_above_ordered' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE received > ordered_qty) = 0,
       count(*) FILTER (WHERE received > ordered_qty),
       count(*),
       'PO lines received above the ordered quantity'
FROM r;

-- @step: purchasing_grn_store
SELECT 'purchasing_grn_store_equals_po_ship_to' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE g.store_id <> po.ship_to_store_id) = 0,
       count(*) FILTER (WHERE g.store_id <> po.ship_to_store_id),
       count(*),
       'goods receipts booked in another store than the PO ship-to store'
FROM stg.goods_receipt g
JOIN stg.purchase_order po ON po.po_id = g.po_id;

-- @step: purchasing_grn_dates
SELECT 'purchasing_receipt_not_before_po' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE g.received_date < po.po_date) = 0,
       count(*) FILTER (WHERE g.received_date < po.po_date),
       count(*),
       'goods receipts dated before their purchase order'
FROM stg.goods_receipt g
JOIN stg.purchase_order po ON po.po_id = g.po_id;

-- @step: purchasing_grn_line_po
SELECT 'purchasing_grn_line_belongs_to_grn_po' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE pl.po_id <> g.po_id) = 0,
       count(*) FILTER (WHERE pl.po_id <> g.po_id),
       count(*),
       'receipt lines pointing at a PO line of a different PO than their receipt header'
FROM stg.goods_receipt_line gl
JOIN stg.goods_receipt g        ON g.grn_id = gl.grn_id
JOIN stg.purchase_order_line pl ON pl.po_line_id = gl.po_line_id;

-- @step: payables_supplier
SELECT 'payables_invoice_supplier_equals_po_supplier' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE i.supplier_id <> po.supplier_id) = 0,
       count(*) FILTER (WHERE i.supplier_id <> po.supplier_id),
       count(*),
       'invoices whose supplier differs from the PO supplier'
FROM stg.ap_invoice i
JOIN stg.goods_receipt g   ON g.grn_id = i.grn_id
JOIN stg.purchase_order po ON po.po_id = g.po_id;

-- @step: payables_status
WITH p AS (
    SELECT i.ap_invoice_id, i.payment_status, i.amount_incl_vat,
           COALESCE((SELECT sum(amount) FROM stg.ap_payment ap WHERE ap.ap_invoice_id = i.ap_invoice_id), 0) AS paid
    FROM stg.ap_invoice i
)
SELECT 'payables_status_matches_payments' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE payment_status <> CASE WHEN paid <= 0 THEN 'Unpaid'
                                                     WHEN paid >= amount_incl_vat - 0.01 THEN 'Paid'
                                                     ELSE 'Partially Paid' END) = 0,
       count(*) FILTER (WHERE payment_status <> CASE WHEN paid <= 0 THEN 'Unpaid'
                                                     WHEN paid >= amount_incl_vat - 0.01 THEN 'Paid'
                                                     ELSE 'Partially Paid' END),
       count(*),
       'invoice payment_status differs from the status derived from ap_payment'
FROM p;

-- @step: payables_overpaid
SELECT 'payables_not_overpaid' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE paid > amount_incl_vat + 0.01) = 0,
       count(*) FILTER (WHERE paid > amount_incl_vat + 0.01),
       count(*),
       'invoices paid above their amount'
FROM (SELECT i.amount_incl_vat,
             COALESCE((SELECT sum(amount) FROM stg.ap_payment ap WHERE ap.ap_invoice_id = i.ap_invoice_id), 0) AS paid
      FROM stg.ap_invoice i) x;

-- @step: payables_missing_due_date
SELECT 'payables_due_date_present' AS check_name, 'INFO' AS severity,
       count(*) FILTER (WHERE due_date IS NULL) = 0,
       count(*) FILTER (WHERE due_date IS NULL),
       count(*),
       'invoices without due date (imputed from payment terms in the warehouse)'
FROM stg.ap_invoice;

-- @step: inventory_receipt_movements
SELECT 'inventory_every_receipt_line_has_movement' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE m.movement_id IS NULL) = 0,
       count(*) FILTER (WHERE m.movement_id IS NULL),
       count(*),
       'goods receipt lines without a RECEIPT stock movement'
FROM stg.goods_receipt_line gl
LEFT JOIN stg.stock_movement m ON m.grn_line_id = gl.grn_line_id;

-- @step: inventory_sale_movements
SELECT 'inventory_revenue_lines_have_movement' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE m.movement_id IS NULL) = 0,
       count(*) FILTER (WHERE m.movement_id IS NULL),
       count(*),
       'order lines of revenue orders without a SALE stock movement'
FROM stg.sales_order_line l
JOIN stg.sales_order o ON o.order_id = l.order_id
LEFT JOIN stg.stock_movement m ON m.order_line_id = l.order_line_id
WHERE lower(btrim(o.status)) = ANY (CAST(:revenue_statuses AS text[]));

-- @step: inventory_sign
SELECT 'inventory_quantity_sign_matches_type' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE (movement_type = 'RECEIPT' AND qty_delta <= 0)
                           OR (movement_type = 'SALE' AND qty_delta >= 0)) = 0,
       count(*) FILTER (WHERE (movement_type = 'RECEIPT' AND qty_delta <= 0)
                           OR (movement_type = 'SALE' AND qty_delta >= 0)),
       count(*),
       'RECEIPT must be positive, SALE negative'
FROM stg.stock_movement;

-- @step: inventory_negative_stock
WITH run AS (
    SELECT store_id, product_id,
           sum(qty_delta) OVER (PARTITION BY store_id, product_id ORDER BY movement_date, movement_id) AS balance
    FROM stg.stock_movement
)
SELECT 'inventory_stock_never_negative' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE balance < 0) = 0,
       count(DISTINCT (store_id, product_id)) FILTER (WHERE balance < 0),
       count(DISTINCT (store_id, product_id)),
       'store/product pairs whose running stock goes below zero'
FROM run;

-- @step: master_products_need_review
SELECT 'master_products_flagged_needs_review' AS check_name, 'INFO' AS severity,
       count(*) FILTER (WHERE needs_review) = 0,
       count(*) FILTER (WHERE needs_review),
       count(*),
       'products the ERP itself flags for review'
FROM stg.product;

-- @step: master_list_price_positive
SELECT 'master_list_price_positive' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE list_price <= 0) = 0,
       count(*) FILTER (WHERE list_price <= 0),
       count(*),
       'price versions with zero or negative list price'
FROM stg.product_price;

-- @step: master_phone_format
SELECT 'master_customer_phone_e164' AS check_name, 'WARN' AS severity,
       count(*) FILTER (WHERE phone_e164 !~ '^\+[1-9][0-9]{7,14}$') = 0,
       count(*) FILTER (WHERE phone_e164 !~ '^\+[1-9][0-9]{7,14}$'),
       count(*),
       'customer phones not in E.164 format (+20...)'
FROM stg.customer;

-- @step: master_category_tree
WITH RECURSIVE tree AS (
    SELECT category_id, ARRAY[category_id] AS path FROM stg.product_category WHERE parent_category_id IS NULL
    UNION ALL
    SELECT c.category_id, t.path || c.category_id
    FROM stg.product_category c JOIN tree t ON c.parent_category_id = t.category_id
    WHERE NOT (c.category_id = ANY (t.path))
)
SELECT 'master_category_tree_reachable' AS check_name, 'ERROR' AS severity,
       (SELECT count(*) FROM stg.product_category) = (SELECT count(DISTINCT category_id) FROM tree),
       (SELECT count(*) FROM stg.product_category) - (SELECT count(DISTINCT category_id) FROM tree),
       (SELECT count(*) FROM stg.product_category),
       'categories not reachable from a root (cycle in parent_category_id)';
