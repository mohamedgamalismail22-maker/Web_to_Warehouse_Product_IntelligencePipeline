-- =============================================================================
-- 41_fact_purchasing.sql
-- fact_purchase_order_line (accumulating snapshot), fact_goods_receipt_line,
-- fact_ap_invoice (accumulating snapshot) and fact_ap_payment.
-- Receipt and payment milestones are recomputed from staging on every run; the
-- upsert only touches rows whose values changed. A NULL invoice due date is
-- imputed as invoice date + payment terms (PO terms, else supplier terms).
-- Parameters: batch_id
-- =============================================================================

-- @step: po_line_upsert
INSERT INTO dw.fact_purchase_order_line (
    po_date_key, expected_delivery_date_key, supplier_sk, ship_to_store_sk, product_sk,
    first_receipt_date_key, last_receipt_date_key, po_line_id, po_id, po_number, line_no, po_type,
    ordered_qty, unit_cost, vat_rate, ordered_amount_ex_vat, ordered_vat_amount, ordered_amount_incl_vat,
    payment_terms_days, received_qty, open_qty, over_received_qty, receipt_count, days_to_first_receipt,
    days_late, is_fully_received, is_on_time, is_deleted_in_source, etl_batch_id
)
WITH rec AS (
    SELECT gl.po_line_id,
           sum(gl.received_qty)   AS received_qty,
           count(*)               AS receipt_count,
           min(g.received_date)   AS first_received,
           max(g.received_date)   AS last_received
    FROM stg.goods_receipt_line gl
    JOIN stg.goods_receipt g ON g.grn_id = gl.grn_id
    GROUP BY gl.po_line_id
), amt AS (
    SELECT pl.po_line_id, round(pl.ordered_qty * pl.unit_cost, 2) AS ex_vat
    FROM stg.purchase_order_line pl
)
SELECT etl.date_key(po.po_date),
       etl.date_key(pl.expected_delivery_date),
       COALESCE(su.supplier_sk, -1),
       COALESCE(ds.store_sk, -1),
       COALESCE(dp.product_sk, -1),
       etl.date_key(r.first_received),
       etl.date_key(r.last_received),
       pl.po_line_id, pl.po_id, po.po_number, pl.line_no, po.po_type,
       pl.ordered_qty, pl.unit_cost, pl.vat_rate,
       a.ex_vat,
       round(a.ex_vat * pl.vat_rate, 2),
       a.ex_vat + round(a.ex_vat * pl.vat_rate, 2),
       po.payment_terms_days,
       COALESCE(r.received_qty, 0),
       GREATEST(pl.ordered_qty - COALESCE(r.received_qty, 0), 0),
       GREATEST(COALESCE(r.received_qty, 0) - pl.ordered_qty, 0),
       COALESCE(r.receipt_count, 0),
       r.first_received - po.po_date,
       CASE WHEN r.last_received IS NOT NULL AND pl.expected_delivery_date IS NOT NULL
            THEN r.last_received - pl.expected_delivery_date END,
       COALESCE(r.received_qty, 0) >= pl.ordered_qty,
       CASE WHEN COALESCE(r.received_qty, 0) >= pl.ordered_qty AND pl.expected_delivery_date IS NOT NULL
            THEN r.last_received <= pl.expected_delivery_date END,
       false, CAST(:batch_id AS bigint)
FROM stg.purchase_order_line pl
JOIN stg.purchase_order po          ON po.po_id = pl.po_id
JOIN amt a                          ON a.po_line_id = pl.po_line_id
LEFT JOIN rec r                     ON r.po_line_id = pl.po_line_id
LEFT JOIN dw.dim_supplier su        ON su.supplier_id = po.supplier_id
LEFT JOIN dw.dim_store ds           ON ds.store_id = po.ship_to_store_id
                                   AND po.po_date BETWEEN ds.valid_from AND ds.valid_to
LEFT JOIN dw.dim_product dp         ON dp.product_id = pl.product_id
                                   AND po.po_date BETWEEN dp.valid_from AND dp.valid_to
ON CONFLICT (po_line_id) DO UPDATE SET
    po_date_key = EXCLUDED.po_date_key,
    expected_delivery_date_key = EXCLUDED.expected_delivery_date_key,
    supplier_sk = EXCLUDED.supplier_sk,
    ship_to_store_sk = EXCLUDED.ship_to_store_sk,
    product_sk = EXCLUDED.product_sk,
    first_receipt_date_key = EXCLUDED.first_receipt_date_key,
    last_receipt_date_key = EXCLUDED.last_receipt_date_key,
    po_id = EXCLUDED.po_id,
    po_number = EXCLUDED.po_number,
    line_no = EXCLUDED.line_no,
    po_type = EXCLUDED.po_type,
    ordered_qty = EXCLUDED.ordered_qty,
    unit_cost = EXCLUDED.unit_cost,
    vat_rate = EXCLUDED.vat_rate,
    ordered_amount_ex_vat = EXCLUDED.ordered_amount_ex_vat,
    ordered_vat_amount = EXCLUDED.ordered_vat_amount,
    ordered_amount_incl_vat = EXCLUDED.ordered_amount_incl_vat,
    payment_terms_days = EXCLUDED.payment_terms_days,
    received_qty = EXCLUDED.received_qty,
    open_qty = EXCLUDED.open_qty,
    over_received_qty = EXCLUDED.over_received_qty,
    receipt_count = EXCLUDED.receipt_count,
    days_to_first_receipt = EXCLUDED.days_to_first_receipt,
    days_late = EXCLUDED.days_late,
    is_fully_received = EXCLUDED.is_fully_received,
    is_on_time = EXCLUDED.is_on_time,
    is_deleted_in_source = EXCLUDED.is_deleted_in_source,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_purchase_order_line.po_date_key, dw.fact_purchase_order_line.expected_delivery_date_key,
    dw.fact_purchase_order_line.supplier_sk, dw.fact_purchase_order_line.ship_to_store_sk,
    dw.fact_purchase_order_line.product_sk, dw.fact_purchase_order_line.first_receipt_date_key,
    dw.fact_purchase_order_line.last_receipt_date_key, dw.fact_purchase_order_line.po_id,
    dw.fact_purchase_order_line.po_number, dw.fact_purchase_order_line.line_no,
    dw.fact_purchase_order_line.po_type, dw.fact_purchase_order_line.ordered_qty,
    dw.fact_purchase_order_line.unit_cost, dw.fact_purchase_order_line.vat_rate,
    dw.fact_purchase_order_line.ordered_amount_ex_vat, dw.fact_purchase_order_line.ordered_vat_amount,
    dw.fact_purchase_order_line.ordered_amount_incl_vat, dw.fact_purchase_order_line.payment_terms_days,
    dw.fact_purchase_order_line.received_qty, dw.fact_purchase_order_line.open_qty,
    dw.fact_purchase_order_line.over_received_qty, dw.fact_purchase_order_line.receipt_count,
    dw.fact_purchase_order_line.days_to_first_receipt, dw.fact_purchase_order_line.days_late,
    dw.fact_purchase_order_line.is_fully_received, dw.fact_purchase_order_line.is_on_time,
    dw.fact_purchase_order_line.is_deleted_in_source
) IS DISTINCT FROM (
    EXCLUDED.po_date_key, EXCLUDED.expected_delivery_date_key, EXCLUDED.supplier_sk,
    EXCLUDED.ship_to_store_sk, EXCLUDED.product_sk, EXCLUDED.first_receipt_date_key,
    EXCLUDED.last_receipt_date_key, EXCLUDED.po_id, EXCLUDED.po_number, EXCLUDED.line_no, EXCLUDED.po_type,
    EXCLUDED.ordered_qty, EXCLUDED.unit_cost, EXCLUDED.vat_rate, EXCLUDED.ordered_amount_ex_vat,
    EXCLUDED.ordered_vat_amount, EXCLUDED.ordered_amount_incl_vat, EXCLUDED.payment_terms_days,
    EXCLUDED.received_qty, EXCLUDED.open_qty, EXCLUDED.over_received_qty, EXCLUDED.receipt_count,
    EXCLUDED.days_to_first_receipt, EXCLUDED.days_late, EXCLUDED.is_fully_received, EXCLUDED.is_on_time,
    EXCLUDED.is_deleted_in_source
);

-- @step: po_line_flag_deleted
UPDATE dw.fact_purchase_order_line f
SET is_deleted_in_source = true, etl_batch_id = :batch_id, dw_updated_at = now()
WHERE NOT f.is_deleted_in_source
  AND NOT EXISTS (SELECT 1 FROM stg.purchase_order_line s WHERE s.po_line_id = f.po_line_id);

-- @step: grn_line_upsert
INSERT INTO dw.fact_goods_receipt_line (
    received_date_key, po_date_key, store_sk, supplier_sk, product_sk, grn_line_id, grn_id, grn_number,
    po_line_id, po_number, received_qty, unit_cost, vat_rate, received_amount_ex_vat, received_vat_amount,
    is_store_mismatch, is_deleted_in_source, etl_batch_id
)
SELECT etl.date_key(g.received_date),
       etl.date_key(po.po_date),
       COALESCE(ds.store_sk, -1),
       COALESCE(su.supplier_sk, -1),
       COALESCE(dp.product_sk, -1),
       gl.grn_line_id, gl.grn_id, g.grn_number, gl.po_line_id, po.po_number,
       gl.received_qty, pl.unit_cost, pl.vat_rate,
       round(gl.received_qty * pl.unit_cost, 2),
       round(round(gl.received_qty * pl.unit_cost, 2) * pl.vat_rate, 2),
       g.store_id <> po.ship_to_store_id,
       false, CAST(:batch_id AS bigint)
FROM stg.goods_receipt_line gl
JOIN stg.goods_receipt g            ON g.grn_id = gl.grn_id
JOIN stg.purchase_order_line pl     ON pl.po_line_id = gl.po_line_id
JOIN stg.purchase_order po          ON po.po_id = pl.po_id
LEFT JOIN dw.dim_store ds           ON ds.store_id = g.store_id
                                   AND g.received_date BETWEEN ds.valid_from AND ds.valid_to
LEFT JOIN dw.dim_supplier su        ON su.supplier_id = po.supplier_id
LEFT JOIN dw.dim_product dp         ON dp.product_id = pl.product_id
                                   AND g.received_date BETWEEN dp.valid_from AND dp.valid_to
ON CONFLICT (grn_line_id) DO UPDATE SET
    received_date_key = EXCLUDED.received_date_key,
    po_date_key = EXCLUDED.po_date_key,
    store_sk = EXCLUDED.store_sk,
    supplier_sk = EXCLUDED.supplier_sk,
    product_sk = EXCLUDED.product_sk,
    grn_id = EXCLUDED.grn_id,
    grn_number = EXCLUDED.grn_number,
    po_line_id = EXCLUDED.po_line_id,
    po_number = EXCLUDED.po_number,
    received_qty = EXCLUDED.received_qty,
    unit_cost = EXCLUDED.unit_cost,
    vat_rate = EXCLUDED.vat_rate,
    received_amount_ex_vat = EXCLUDED.received_amount_ex_vat,
    received_vat_amount = EXCLUDED.received_vat_amount,
    is_store_mismatch = EXCLUDED.is_store_mismatch,
    is_deleted_in_source = EXCLUDED.is_deleted_in_source,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_goods_receipt_line.received_date_key, dw.fact_goods_receipt_line.po_date_key,
    dw.fact_goods_receipt_line.store_sk, dw.fact_goods_receipt_line.supplier_sk,
    dw.fact_goods_receipt_line.product_sk, dw.fact_goods_receipt_line.grn_id,
    dw.fact_goods_receipt_line.grn_number, dw.fact_goods_receipt_line.po_line_id,
    dw.fact_goods_receipt_line.po_number, dw.fact_goods_receipt_line.received_qty,
    dw.fact_goods_receipt_line.unit_cost, dw.fact_goods_receipt_line.vat_rate,
    dw.fact_goods_receipt_line.received_amount_ex_vat, dw.fact_goods_receipt_line.received_vat_amount,
    dw.fact_goods_receipt_line.is_store_mismatch, dw.fact_goods_receipt_line.is_deleted_in_source
) IS DISTINCT FROM (
    EXCLUDED.received_date_key, EXCLUDED.po_date_key, EXCLUDED.store_sk, EXCLUDED.supplier_sk,
    EXCLUDED.product_sk, EXCLUDED.grn_id, EXCLUDED.grn_number, EXCLUDED.po_line_id, EXCLUDED.po_number,
    EXCLUDED.received_qty, EXCLUDED.unit_cost, EXCLUDED.vat_rate, EXCLUDED.received_amount_ex_vat,
    EXCLUDED.received_vat_amount, EXCLUDED.is_store_mismatch, EXCLUDED.is_deleted_in_source
);

-- @step: grn_line_flag_deleted
UPDATE dw.fact_goods_receipt_line f
SET is_deleted_in_source = true, etl_batch_id = :batch_id, dw_updated_at = now()
WHERE NOT f.is_deleted_in_source
  AND NOT EXISTS (SELECT 1 FROM stg.goods_receipt_line s WHERE s.grn_line_id = f.grn_line_id);

-- @step: ap_invoice_upsert
INSERT INTO dw.fact_ap_invoice (
    invoice_date_key, due_date_key, received_date_key, supplier_sk, store_sk, first_payment_date_key,
    last_payment_date_key, ap_invoice_id, invoice_number, grn_number, po_number, amount_ex_vat, vat_amount,
    amount_incl_vat, received_value_ex_vat, match_variance_ex_vat, paid_amount, outstanding_amount,
    payment_count, days_to_settle, source_payment_status, derived_payment_status, is_due_date_imputed,
    is_supplier_mismatch, is_deleted_in_source, etl_batch_id
)
WITH gv AS (
    SELECT gl.grn_id, sum(round(gl.received_qty * pl.unit_cost, 2)) AS received_value
    FROM stg.goods_receipt_line gl
    JOIN stg.purchase_order_line pl ON pl.po_line_id = gl.po_line_id
    GROUP BY gl.grn_id
), pay AS (
    SELECT ap_invoice_id, sum(amount) AS paid, count(*) AS n, min(payment_date) AS first_paid,
           max(payment_date) AS last_paid
    FROM stg.ap_payment
    GROUP BY ap_invoice_id
), inv AS (
    SELECT i.*, g.grn_number, g.received_date, g.store_id, po.po_number, po.supplier_id AS po_supplier_id,
           COALESCE(i.due_date, i.invoice_date + COALESCE(po.payment_terms_days, s.payment_terms_days)) AS due_eff,
           (i.due_date IS NULL AND COALESCE(po.payment_terms_days, s.payment_terms_days) IS NOT NULL) AS imputed
    FROM stg.ap_invoice i
    JOIN stg.goods_receipt g     ON g.grn_id = i.grn_id
    JOIN stg.purchase_order po   ON po.po_id = g.po_id
    LEFT JOIN stg.supplier s     ON s.supplier_id = i.supplier_id
)
SELECT etl.date_key(v.invoice_date),
       etl.date_key(v.due_eff),
       etl.date_key(v.received_date),
       COALESCE(su.supplier_sk, -1),
       COALESCE(ds.store_sk, -1),
       etl.date_key(p.first_paid),
       etl.date_key(p.last_paid),
       v.ap_invoice_id, v.invoice_number, v.grn_number, v.po_number,
       v.amount_ex_vat, v.vat_amount, v.amount_incl_vat,
       COALESCE(gv.received_value, 0),
       v.amount_ex_vat - COALESCE(gv.received_value, 0),
       COALESCE(p.paid, 0),
       v.amount_incl_vat - COALESCE(p.paid, 0),
       COALESCE(p.n, 0),
       CASE WHEN COALESCE(p.paid, 0) >= v.amount_incl_vat - 0.01 AND p.last_paid IS NOT NULL
            THEN p.last_paid - v.invoice_date END,
       v.payment_status,
       CASE WHEN COALESCE(p.paid, 0) <= 0 THEN 'Unpaid'
            WHEN p.paid >= v.amount_incl_vat - 0.01 THEN 'Paid'
            ELSE 'Partially Paid' END,
       v.imputed,
       v.supplier_id <> v.po_supplier_id,
       false, CAST(:batch_id AS bigint)
FROM inv v
LEFT JOIN gv                        ON gv.grn_id = v.grn_id
LEFT JOIN pay p                     ON p.ap_invoice_id = v.ap_invoice_id
LEFT JOIN dw.dim_supplier su        ON su.supplier_id = v.supplier_id
LEFT JOIN dw.dim_store ds           ON ds.store_id = v.store_id
                                   AND v.received_date BETWEEN ds.valid_from AND ds.valid_to
ON CONFLICT (ap_invoice_id) DO UPDATE SET
    invoice_date_key = EXCLUDED.invoice_date_key,
    due_date_key = EXCLUDED.due_date_key,
    received_date_key = EXCLUDED.received_date_key,
    supplier_sk = EXCLUDED.supplier_sk,
    store_sk = EXCLUDED.store_sk,
    first_payment_date_key = EXCLUDED.first_payment_date_key,
    last_payment_date_key = EXCLUDED.last_payment_date_key,
    invoice_number = EXCLUDED.invoice_number,
    grn_number = EXCLUDED.grn_number,
    po_number = EXCLUDED.po_number,
    amount_ex_vat = EXCLUDED.amount_ex_vat,
    vat_amount = EXCLUDED.vat_amount,
    amount_incl_vat = EXCLUDED.amount_incl_vat,
    received_value_ex_vat = EXCLUDED.received_value_ex_vat,
    match_variance_ex_vat = EXCLUDED.match_variance_ex_vat,
    paid_amount = EXCLUDED.paid_amount,
    outstanding_amount = EXCLUDED.outstanding_amount,
    payment_count = EXCLUDED.payment_count,
    days_to_settle = EXCLUDED.days_to_settle,
    source_payment_status = EXCLUDED.source_payment_status,
    derived_payment_status = EXCLUDED.derived_payment_status,
    is_due_date_imputed = EXCLUDED.is_due_date_imputed,
    is_supplier_mismatch = EXCLUDED.is_supplier_mismatch,
    is_deleted_in_source = EXCLUDED.is_deleted_in_source,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_ap_invoice.invoice_date_key, dw.fact_ap_invoice.due_date_key,
    dw.fact_ap_invoice.received_date_key, dw.fact_ap_invoice.supplier_sk, dw.fact_ap_invoice.store_sk,
    dw.fact_ap_invoice.first_payment_date_key, dw.fact_ap_invoice.last_payment_date_key,
    dw.fact_ap_invoice.invoice_number, dw.fact_ap_invoice.grn_number, dw.fact_ap_invoice.po_number,
    dw.fact_ap_invoice.amount_ex_vat, dw.fact_ap_invoice.vat_amount, dw.fact_ap_invoice.amount_incl_vat,
    dw.fact_ap_invoice.received_value_ex_vat, dw.fact_ap_invoice.match_variance_ex_vat,
    dw.fact_ap_invoice.paid_amount, dw.fact_ap_invoice.outstanding_amount, dw.fact_ap_invoice.payment_count,
    dw.fact_ap_invoice.days_to_settle, dw.fact_ap_invoice.source_payment_status,
    dw.fact_ap_invoice.derived_payment_status, dw.fact_ap_invoice.is_due_date_imputed,
    dw.fact_ap_invoice.is_supplier_mismatch, dw.fact_ap_invoice.is_deleted_in_source
) IS DISTINCT FROM (
    EXCLUDED.invoice_date_key, EXCLUDED.due_date_key, EXCLUDED.received_date_key, EXCLUDED.supplier_sk,
    EXCLUDED.store_sk, EXCLUDED.first_payment_date_key, EXCLUDED.last_payment_date_key,
    EXCLUDED.invoice_number, EXCLUDED.grn_number, EXCLUDED.po_number, EXCLUDED.amount_ex_vat,
    EXCLUDED.vat_amount, EXCLUDED.amount_incl_vat, EXCLUDED.received_value_ex_vat,
    EXCLUDED.match_variance_ex_vat, EXCLUDED.paid_amount, EXCLUDED.outstanding_amount,
    EXCLUDED.payment_count, EXCLUDED.days_to_settle, EXCLUDED.source_payment_status,
    EXCLUDED.derived_payment_status, EXCLUDED.is_due_date_imputed, EXCLUDED.is_supplier_mismatch,
    EXCLUDED.is_deleted_in_source
);

-- @step: ap_invoice_flag_deleted
UPDATE dw.fact_ap_invoice f
SET is_deleted_in_source = true, etl_batch_id = :batch_id, dw_updated_at = now()
WHERE NOT f.is_deleted_in_source
  AND NOT EXISTS (SELECT 1 FROM stg.ap_invoice s WHERE s.ap_invoice_id = f.ap_invoice_id);

-- @step: ap_payment_upsert
INSERT INTO dw.fact_ap_payment (
    payment_date_key, invoice_date_key, due_date_key, supplier_sk, ap_payment_id, ap_invoice_id,
    invoice_number, amount, days_from_invoice, days_vs_due, is_deleted_in_source, etl_batch_id
)
SELECT etl.date_key(ap.payment_date),
       etl.date_key(i.invoice_date),
       etl.date_key(d.due_eff),
       COALESCE(su.supplier_sk, -1),
       ap.ap_payment_id, ap.ap_invoice_id, i.invoice_number, ap.amount,
       ap.payment_date - i.invoice_date,
       ap.payment_date - d.due_eff,
       false, CAST(:batch_id AS bigint)
FROM stg.ap_payment ap
JOIN stg.ap_invoice i               ON i.ap_invoice_id = ap.ap_invoice_id
JOIN stg.goods_receipt g            ON g.grn_id = i.grn_id
JOIN stg.purchase_order po          ON po.po_id = g.po_id
LEFT JOIN stg.supplier s            ON s.supplier_id = i.supplier_id
LEFT JOIN dw.dim_supplier su        ON su.supplier_id = i.supplier_id
CROSS JOIN LATERAL (
    SELECT COALESCE(i.due_date, i.invoice_date + COALESCE(po.payment_terms_days, s.payment_terms_days)) AS due_eff
) d
ON CONFLICT (ap_payment_id) DO UPDATE SET
    payment_date_key = EXCLUDED.payment_date_key,
    invoice_date_key = EXCLUDED.invoice_date_key,
    due_date_key = EXCLUDED.due_date_key,
    supplier_sk = EXCLUDED.supplier_sk,
    ap_invoice_id = EXCLUDED.ap_invoice_id,
    invoice_number = EXCLUDED.invoice_number,
    amount = EXCLUDED.amount,
    days_from_invoice = EXCLUDED.days_from_invoice,
    days_vs_due = EXCLUDED.days_vs_due,
    is_deleted_in_source = EXCLUDED.is_deleted_in_source,
    etl_batch_id = EXCLUDED.etl_batch_id,
    dw_updated_at = now()
WHERE (
    dw.fact_ap_payment.payment_date_key, dw.fact_ap_payment.invoice_date_key,
    dw.fact_ap_payment.due_date_key, dw.fact_ap_payment.supplier_sk, dw.fact_ap_payment.ap_invoice_id,
    dw.fact_ap_payment.invoice_number, dw.fact_ap_payment.amount, dw.fact_ap_payment.days_from_invoice,
    dw.fact_ap_payment.days_vs_due, dw.fact_ap_payment.is_deleted_in_source
) IS DISTINCT FROM (
    EXCLUDED.payment_date_key, EXCLUDED.invoice_date_key, EXCLUDED.due_date_key, EXCLUDED.supplier_sk,
    EXCLUDED.ap_invoice_id, EXCLUDED.invoice_number, EXCLUDED.amount, EXCLUDED.days_from_invoice,
    EXCLUDED.days_vs_due, EXCLUDED.is_deleted_in_source
);

-- @step: ap_payment_flag_deleted
UPDATE dw.fact_ap_payment f
SET is_deleted_in_source = true, etl_batch_id = :batch_id, dw_updated_at = now()
WHERE NOT f.is_deleted_in_source
  AND NOT EXISTS (SELECT 1 FROM stg.ap_payment s WHERE s.ap_payment_id = f.ap_payment_id);
