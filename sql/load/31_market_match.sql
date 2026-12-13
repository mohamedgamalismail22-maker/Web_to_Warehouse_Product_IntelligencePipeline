-- =============================================================================
-- 31_market_match.sql
-- Decides how every market product relates to the ERP, then stores the
-- decisions in bridge_product_match with validity dates (SCD Type 2).
--
-- Rules, highest priority first:
--   1 MANUAL          seed/product_match_override.csv CONFIRM       -> CONFIRMED 1.00
--   2 EXACT_SKU       same normalised SKU                           -> CONFIRMED 1.00
--   3 NORMALIZED_SKU  same SKU ignoring punctuation, one candidate  -> CONFIRMED 0.95
--                     several candidates on either side             -> CANDIDATE 0.50
--   4 VARIANT_FAMILY  no confirmed match, same variant family       -> VARIANT   0.80
--     (colour / region suffix differs: carried as a variant, never merged)
--   REJECT rows in the override file block any automatic link and are stored
--   as REJECTED. At most one CONFIRMED match per market product and per ERP
--   product: conflicting confirmations are downgraded to CANDIDATE.
-- Parameters: batch_id, business_date
-- =============================================================================

-- @step: match_erp_stage
CREATE TEMP TABLE tmp_match_erp ON COMMIT DROP AS
SELECT d.product_id, d.product_sk, d.brand_sk, d.is_active, d.manufacturer_sku,
       k.sku_norm, k.sku_compact, k.variant_family,
       (SELECT min(x.valid_from) FROM dw.dim_product x WHERE x.product_id = d.product_id) AS first_valid_from
FROM dw.dim_product d
JOIN int.erp_product_key k ON k.product_id = d.product_id
WHERE d.is_current AND d.product_sk > 0 AND k.sku_norm <> '';

-- @step: match_market_stage
CREATE TEMP TABLE tmp_match_market ON COMMIT DROP AS
SELECT m.market_product_sk, m.sku_norm, m.sku_compact, m.variant_family, m.web_brand_sk, m.first_seen_date
FROM dw.dim_market_product m
WHERE m.market_product_sk > 0;

-- @step: match_rejections
CREATE TEMP TABLE tmp_match_reject ON COMMIT DROP AS
SELECT mm.market_product_sk, e.product_id, o.decided_by, o.note
FROM int.product_match_override o
JOIN tmp_match_market mm ON mm.sku_norm = o.web_sku_norm
JOIN tmp_match_erp e     ON e.sku_norm = o.erp_sku_norm
WHERE o.decision = 'REJECT';

-- @step: match_raw
CREATE TEMP TABLE tmp_match_raw ON COMMIT DROP AS
SELECT mm.market_product_sk, e.product_id, 'CONFIRMED'::varchar(10) AS status, 'MANUAL'::varchar(16) AS method,
       1.00::numeric(3,2) AS confidence, 1 AS priority,
       COALESCE(o.decided_by, 'MANUAL')::varchar(100) AS decided_by, o.note
FROM int.product_match_override o
JOIN tmp_match_market mm ON mm.sku_norm = o.web_sku_norm
JOIN tmp_match_erp e     ON e.sku_norm = o.erp_sku_norm
WHERE o.decision = 'CONFIRM'
UNION ALL
SELECT mm.market_product_sk, e.product_id, 'CONFIRMED', 'EXACT_SKU', 1.00, 2, 'RULE', NULL
FROM tmp_match_market mm
JOIN tmp_match_erp e ON e.sku_norm = mm.sku_norm
UNION ALL
SELECT mm.market_product_sk, e.product_id, 'CONFIRMED', 'NORMALIZED_SKU', 0.95, 3, 'RULE', NULL
FROM tmp_match_market mm
JOIN tmp_match_erp e ON e.sku_compact = mm.sku_compact AND e.sku_norm <> mm.sku_norm AND e.sku_compact <> '';

-- @step: match_remove_rejected
DELETE FROM tmp_match_raw r
USING tmp_match_reject j
WHERE r.market_product_sk = j.market_product_sk AND r.product_id = j.product_id;

-- @step: match_resolve
CREATE TEMP TABLE tmp_match_resolved ON COMMIT DROP AS
WITH best AS (
    SELECT DISTINCT ON (market_product_sk, product_id) *
    FROM tmp_match_raw
    ORDER BY market_product_sk, product_id, priority
), norm AS (
    SELECT b.*,
           CASE WHEN b.method = 'NORMALIZED_SKU'
                 AND (count(*) FILTER (WHERE b.method = 'NORMALIZED_SKU') OVER (PARTITION BY b.market_product_sk) > 1
                   OR count(*) FILTER (WHERE b.method = 'NORMALIZED_SKU') OVER (PARTITION BY b.product_id) > 1)
                THEN 'CANDIDATE' ELSE b.status END AS status2
    FROM best b
), cnt AS (
    SELECT n.*,
           count(*) FILTER (WHERE n.status2 = 'CONFIRMED') OVER (PARTITION BY n.market_product_sk) AS mp_conf,
           count(*) FILTER (WHERE n.status2 = 'CONFIRMED' AND n.method = 'MANUAL')
               OVER (PARTITION BY n.market_product_sk) AS mp_manual,
           count(*) FILTER (WHERE n.status2 = 'CONFIRMED') OVER (PARTITION BY n.product_id) AS erp_conf,
           count(*) FILTER (WHERE n.status2 = 'CONFIRMED' AND n.method = 'MANUAL')
               OVER (PARTITION BY n.product_id) AS erp_manual
    FROM norm n
), fin AS (
    SELECT c.*,
           CASE WHEN c.status2 <> 'CONFIRMED' THEN c.status2
                WHEN c.method = 'MANUAL' AND c.mp_manual = 1 AND c.erp_manual = 1 THEN 'CONFIRMED'
                WHEN c.method <> 'MANUAL' AND c.mp_manual = 0 AND c.erp_manual = 0
                     AND c.mp_conf = 1 AND c.erp_conf = 1 THEN 'CONFIRMED'
                ELSE 'CANDIDATE' END AS final_status
    FROM cnt c
)
SELECT market_product_sk,
       product_id,
       final_status::varchar(10) AS status,
       method,
       CASE WHEN final_status = 'CONFIRMED' THEN confidence ELSE 0.50 END::numeric(3,2) AS confidence,
       decided_by,
       (CASE WHEN status2 = 'CONFIRMED' AND final_status = 'CANDIDATE'
             THEN 'conflicting confirmations - decide in product_match_override.csv'
             WHEN status2 = 'CANDIDATE'
             THEN 'several SKUs are equal ignoring punctuation - decide in product_match_override.csv'
             ELSE note END)::text AS note
FROM fin;

-- @step: match_variants
INSERT INTO tmp_match_resolved (market_product_sk, product_id, status, method, confidence, decided_by, note)
SELECT mm.market_product_sk, e.product_id, 'VARIANT', 'VARIANT_FAMILY', 0.80, 'RULE',
       'same variant family ' || mm.variant_family || ', different SKU'
FROM tmp_match_market mm
JOIN tmp_match_erp e ON e.variant_family = mm.variant_family AND e.sku_norm <> mm.sku_norm
WHERE NOT EXISTS (SELECT 1 FROM tmp_match_resolved r
                  WHERE r.market_product_sk = mm.market_product_sk AND r.status = 'CONFIRMED')
  AND NOT EXISTS (SELECT 1 FROM tmp_match_resolved r
                  WHERE r.market_product_sk = mm.market_product_sk AND r.product_id = e.product_id)
  AND NOT EXISTS (SELECT 1 FROM tmp_match_reject j
                  WHERE j.market_product_sk = mm.market_product_sk AND j.product_id = e.product_id);

-- @step: match_rejected_rows
INSERT INTO tmp_match_resolved (market_product_sk, product_id, status, method, confidence, decided_by, note)
SELECT j.market_product_sk, j.product_id, 'REJECTED', 'MANUAL', 1.00, COALESCE(j.decided_by, 'MANUAL'), j.note
FROM tmp_match_reject j
WHERE NOT EXISTS (SELECT 1 FROM tmp_match_resolved r
                  WHERE r.market_product_sk = j.market_product_sk AND r.product_id = j.product_id);

-- @step: match_decisions
CREATE TEMP TABLE tmp_decision ON COMMIT DROP AS
SELECT r.market_product_sk, r.product_id, e.product_sk, r.status, r.method, r.confidence, r.decided_by, r.note,
       mm.sku_norm AS web_sku_norm,
       e.manufacturer_sku AS erp_manufacturer_sku,
       (mm.web_brand_sk > 0 AND e.brand_sk > 0 AND mm.web_brand_sk <> e.brand_sk) AS is_brand_conflict,
       GREATEST(e.first_valid_from, COALESCE(mm.first_seen_date, DATE '1900-01-01')) AS first_valid_from
FROM tmp_match_resolved r
JOIN tmp_match_erp e     ON e.product_id = r.product_id
JOIN tmp_match_market mm ON mm.market_product_sk = r.market_product_sk;

-- @step: match_decision_hash_column
ALTER TABLE tmp_decision ADD COLUMN decision_hash char(32);

-- @step: match_decision_hash
UPDATE tmp_decision
SET decision_hash = etl.row_hash(status, method, confidence::text, decided_by, note, is_brand_conflict::text,
                                 web_sku_norm, erp_manufacturer_sku);

-- @step: bridge_overwrite_same_day
UPDATE dw.bridge_product_match b
SET match_status = d.status, match_method = d.method, match_confidence = d.confidence,
    matched_product_sk = d.product_sk, web_sku_norm = d.web_sku_norm,
    erp_manufacturer_sku = d.erp_manufacturer_sku, is_brand_conflict = d.is_brand_conflict,
    decided_by = d.decided_by, review_note = d.note, decision_hash = d.decision_hash,
    etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_decision d
WHERE b.market_product_sk = d.market_product_sk AND b.product_id = d.product_id
  AND b.is_current AND b.decision_hash <> d.decision_hash
  AND b.valid_from >= CAST(:business_date AS date);

-- @step: bridge_expire_changed
UPDATE dw.bridge_product_match b
SET valid_to = CAST(:business_date AS date) - 1, is_current = false, etl_batch_id = :batch_id, dw_updated_at = now()
FROM tmp_decision d
WHERE b.market_product_sk = d.market_product_sk AND b.product_id = d.product_id
  AND b.is_current AND b.decision_hash <> d.decision_hash
  AND b.valid_from < CAST(:business_date AS date);

-- @step: bridge_expire_vanished
UPDATE dw.bridge_product_match b
SET valid_to = CAST(:business_date AS date) - 1, is_current = false, etl_batch_id = :batch_id, dw_updated_at = now()
WHERE b.is_current
  AND b.valid_from < CAST(:business_date AS date)
  AND NOT EXISTS (SELECT 1 FROM tmp_decision d
                  WHERE d.market_product_sk = b.market_product_sk AND d.product_id = b.product_id);

-- @step: bridge_delete_vanished_same_day
-- A decision created earlier on this same business date that no longer applies
-- (rerun after a correction) is removed instead of leaving a zero-length row.
DELETE FROM dw.bridge_product_match b
WHERE b.is_current
  AND b.valid_from >= CAST(:business_date AS date)
  AND NOT EXISTS (SELECT 1 FROM tmp_decision d
                  WHERE d.market_product_sk = b.market_product_sk AND d.product_id = b.product_id);

-- @step: bridge_insert
INSERT INTO dw.bridge_product_match (market_product_sk, product_id, matched_product_sk, match_status, match_method,
                                     match_confidence, web_sku_norm, erp_manufacturer_sku, is_brand_conflict,
                                     decided_by, review_note, decision_hash, valid_from, valid_to, is_current,
                                     etl_batch_id)
SELECT d.market_product_sk, d.product_id, d.product_sk, d.status, d.method, d.confidence, d.web_sku_norm,
       d.erp_manufacturer_sku, d.is_brand_conflict, d.decided_by, d.note, d.decision_hash,
       CASE WHEN EXISTS (SELECT 1 FROM dw.bridge_product_match x
                         WHERE x.market_product_sk = d.market_product_sk AND x.product_id = d.product_id)
            THEN CAST(:business_date AS date)
            ELSE LEAST(d.first_valid_from, CAST(:business_date AS date)) END,
       DATE '9999-12-31', true, :batch_id
FROM tmp_decision d
WHERE NOT EXISTS (SELECT 1 FROM dw.bridge_product_match b
                  WHERE b.market_product_sk = d.market_product_sk AND b.product_id = d.product_id
                    AND b.is_current);
