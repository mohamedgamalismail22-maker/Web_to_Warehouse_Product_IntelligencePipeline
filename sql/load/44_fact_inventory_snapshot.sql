-- =============================================================================
-- 44_fact_inventory_snapshot.sql
-- fact_inventory_daily_snapshot: one row per store x ERP product x day, from
-- the first movement of the pair to the business date (inclusive).
--
-- Incremental: only the days from the rebuild window start to the business
-- date are deleted and rebuilt, all in one transaction. The window starts at
-- the earliest of
--   * the business date (today's row is always rebuilt),
--   * the day after the last day already in the table (catch-up after gaps;
--     an empty table means a full build),
--   * the oldest open etl.inventory_rebuild_request (stock movements that were
--     added, changed or removed in the ERP, written by 43),
--   * 1900-01-01 when :snapshot_full is true (python main.py run --full-snapshot).
-- Rows before the window cannot change: their movements are unchanged and the
-- dimension versions of past days never change. The quantity and receipt cost
-- carried into the window are computed from the movements before it, so the
-- result is identical to a full rebuild.
--
--   closing_qty     running sum of qty_delta up to and including the day
--   unit_cost_used  last goods-receipt cost of the product in that store up to
--                   the day (Last Receipt Cost valuation)
--   closing_value   closing_qty x unit_cost_used
--   reorder_level,  ERP store_product setting at the time the day was built
--   is_ranged       (the ERP keeps no history; the initial build uses today's
--                   values for every past day)
-- Parameters: batch_id, business_date, snapshot_full
-- =============================================================================

-- @step: inventory_snapshot_window
CREATE TEMP TABLE tmp_snapshot_window ON COMMIT DROP AS
SELECT LEAST(
           CAST(:business_date AS date),
           (SELECT min(r.rebuild_from) FROM etl.inventory_rebuild_request r WHERE r.consumed_batch_id IS NULL),
           COALESCE((SELECT to_date(max(f.snapshot_date_key)::text, 'YYYYMMDD') + 1
                     FROM dw.fact_inventory_daily_snapshot f), DATE '1900-01-01'),
           CASE WHEN CAST(:snapshot_full AS boolean) THEN DATE '1900-01-01' END
       ) AS rebuild_from;

-- @step: inventory_snapshot_clear
DELETE FROM dw.fact_inventory_daily_snapshot
WHERE snapshot_date_key >= (SELECT etl.date_key(rebuild_from) FROM tmp_snapshot_window);

-- @step: inventory_snapshot_build
INSERT INTO dw.fact_inventory_daily_snapshot (
    snapshot_date_key, store_sk, product_sk, opening_qty, qty_in, qty_out, closing_qty, unit_cost_used,
    closing_value, reorder_level, is_ranged, is_below_reorder, is_out_of_stock, etl_batch_id)
WITH w AS (
    SELECT rebuild_from AS r, CAST(:business_date AS date) AS bd FROM tmp_snapshot_window
), mv AS (
    -- movements inside the window, per store x product x day
    SELECT m.store_id, m.product_id, m.movement_date AS d,
           sum(GREATEST(m.qty_delta, 0))  AS qty_in,
           sum(GREATEST(-m.qty_delta, 0)) AS qty_out,
           sum(m.qty_delta)               AS net,
           (array_agg(m.unit_cost ORDER BY m.movement_id DESC)
                FILTER (WHERE m.movement_type = 'RECEIPT' AND m.unit_cost IS NOT NULL))[1] AS receipt_cost
    FROM stg.stock_movement m, w
    WHERE m.movement_date BETWEEN w.r AND w.bd
    GROUP BY m.store_id, m.product_id, m.movement_date
), carried AS (
    -- state at the end of the day before the window
    SELECT m.store_id, m.product_id,
           min(m.movement_date) AS first_d,
           sum(m.qty_delta)     AS qty_before,
           (array_agg(m.unit_cost ORDER BY m.movement_date DESC, m.movement_id DESC)
                FILTER (WHERE m.movement_type = 'RECEIPT' AND m.unit_cost IS NOT NULL))[1] AS cost_before
    FROM stg.stock_movement m, w
    WHERE m.movement_date < w.r
    GROUP BY m.store_id, m.product_id
), pairs AS (
    SELECT store_id, product_id, min(first_d) AS first_d
    FROM (SELECT store_id, product_id, first_d FROM carried
          UNION ALL
          SELECT store_id, product_id, min(d) FROM mv GROUP BY store_id, product_id) x
    GROUP BY store_id, product_id
), grid AS (
    SELECT p.store_id, p.product_id, gs.ts::date AS d
    FROM pairs p
    CROSS JOIN w
    CROSS JOIN LATERAL generate_series(GREATEST(p.first_d, w.r)::timestamp, w.bd::timestamp,
                                       interval '1 day') AS gs (ts)
), filled AS (
    SELECT g.store_id, g.product_id, g.d,
           COALESCE(mv.qty_in, 0)  AS qty_in,
           COALESCE(mv.qty_out, 0) AS qty_out,
           COALESCE(mv.net, 0)     AS net,
           mv.receipt_cost
    FROM grid g
    LEFT JOIN mv ON mv.store_id = g.store_id AND mv.product_id = g.product_id AND mv.d = g.d
), running AS (
    SELECT f.*,
           COALESCE(c.qty_before, 0) + sum(f.net) OVER win AS closing,
           count(f.receipt_cost) OVER win                   AS cost_group,
           c.cost_before
    FROM filled f
    LEFT JOIN carried c ON c.store_id = f.store_id AND c.product_id = f.product_id
    WINDOW win AS (PARTITION BY f.store_id, f.product_id ORDER BY f.d)
), costed AS (
    SELECT r.*,
           CASE WHEN r.cost_group = 0 THEN r.cost_before
                ELSE first_value(r.receipt_cost) OVER (PARTITION BY r.store_id, r.product_id, r.cost_group
                                                       ORDER BY r.d)
           END AS last_receipt_cost
    FROM running r
)
SELECT etl.date_key(c.d),
       COALESCE(ds.store_sk, -1),
       COALESCE(dp.product_sk, -1),
       (c.closing - c.net)::integer,
       c.qty_in::integer,
       c.qty_out::integer,
       c.closing::integer,
       c.last_receipt_cost,
       round(c.closing * c.last_receipt_cost, 2),
       sp.reorder_level,
       COALESCE(sp.is_active, false),
       COALESCE(sp.is_active, false) AND sp.reorder_level IS NOT NULL AND c.closing <= sp.reorder_level,
       c.closing <= 0,
       CAST(:batch_id AS bigint)
FROM costed c
LEFT JOIN stg.store_product sp ON sp.store_id = c.store_id AND sp.product_id = c.product_id
LEFT JOIN dw.dim_store ds      ON ds.store_id = c.store_id AND c.d BETWEEN ds.valid_from AND ds.valid_to
LEFT JOIN dw.dim_product dp    ON dp.product_id = c.product_id AND c.d BETWEEN dp.valid_from AND dp.valid_to;

-- @step: inventory_rebuild_request_consume
UPDATE etl.inventory_rebuild_request
SET consumed_batch_id = CAST(:batch_id AS bigint)
WHERE consumed_batch_id IS NULL;

-- @step: inventory_snapshot_window_info
SELECT rebuild_from FROM tmp_snapshot_window;
