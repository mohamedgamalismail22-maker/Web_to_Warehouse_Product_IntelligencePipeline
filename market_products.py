"""
market_products.py - the market-product (web catalog) part of the warehouse.

Runs, in ONE transaction:
  30 upsert every scraped SKU into dw.dim_market_product (never deleted)
  31 SKU matching -> dw.bridge_product_match (SCD2 on the decision)
  32 resolve the web category map (manual seed rows + rows learned from matches)
  33 refresh the ERP link, presence status, brand, category and display name

Afterwards it lists the cases that need a person (candidates, conflicts,
unmapped categories) in etl.dq_issue, and offers export_category_keys() to
help the purchasing team maintain seed/web_category_map.csv.
"""
from __future__ import annotations

import csv
import logging
from pathlib import Path
from typing import Any

from sqlalchemy import Engine, text

from config import LOAD_SQL_DIR
from db import run_sql_file

log = logging.getLogger("appliance_dw.market_products")

MARKET_FILES = [
    "30_market_product_upsert.sql",
    "31_market_match.sql",
    "32_market_category_map.sql",
    "33_market_product_link.sql",
]
_COUNT_STEPS = ("market_insert_new", "market_update_web_attributes", "market_first_seen", "market_delist",
                "bridge_overwrite_same_day", "bridge_expire_changed", "bridge_expire_vanished",
                "bridge_delete_vanished_same_day", "bridge_insert", "link_update")


def load_market_products(pg: Engine, params: dict[str, Any]) -> tuple[dict, list[dict]]:
    counts: dict[str, int] = {}
    with pg.begin() as conn:
        for file_name in MARKET_FILES:
            for res in run_sql_file(conn, LOAD_SQL_DIR / file_name, params):
                counts[res.step] = res.rowcount
    with pg.connect() as conn:
        status = dict(conn.execute(text(
            "SELECT erp_presence_status, count(*) FROM dw.dim_market_product "
            "WHERE market_product_sk > 0 GROUP BY 1")).all())
        seed_category_rows = conn.execute(text("SELECT count(*) FROM int.web_category_map_seed")).scalar()
        seed_override_rows = conn.execute(text("SELECT count(*) FROM int.product_match_override")).scalar()
        issues = _review_issues(conn)
    summary = {
        "rows_affected": sum(counts.get(s, 0) for s in _COUNT_STEPS),
        "market_products_new": counts.get("market_insert_new", 0),
        "bridge_rows_inserted": counts.get("bridge_insert", 0),
        "category_map_manual": counts.get("category_map_manual", 0),
        "category_map_learned": counts.get("category_map_learned", 0),
        "presence": status,
        "seed_category_rows": seed_category_rows,
        "seed_override_rows": seed_override_rows,
        "steps": counts,
    }
    log.info("Market products by ERP presence: %s", status)
    return summary, issues


def _review_issues(conn) -> list[dict]:
    issues: list[dict] = []
    for sku, product_id, note in conn.execute(text(
            "SELECT b.web_sku_norm, b.product_id, b.review_note FROM dw.bridge_product_match b "
            "WHERE b.is_current AND b.match_status = 'CANDIDATE' ORDER BY 1, 2")):
        issues.append({"source": "DW", "entity": "bridge_product_match", "entity_key": f"{sku} / ERP {product_id}",
                       "issue_code": "MATCH_CANDIDATE", "severity": "WARN", "details": note})
    for sku, product_id, erp_sku in conn.execute(text(
            "SELECT b.web_sku_norm, b.product_id, b.erp_manufacturer_sku FROM dw.bridge_product_match b "
            "WHERE b.is_current AND b.is_brand_conflict AND b.match_status IN ('CONFIRMED', 'VARIANT') ORDER BY 1")):
        issues.append({"source": "DW", "entity": "bridge_product_match", "entity_key": f"{sku} / ERP {product_id}",
                       "issue_code": "MATCH_BRAND_CONFLICT", "severity": "WARN",
                       "details": f"web brand differs from the ERP brand of {erp_sku}"})
    for key, n in conn.execute(text(
            "SELECT category_map_key, count(*) FROM dw.dim_market_product "
            "WHERE market_product_sk > 0 AND is_currently_listed AND category_sk = -1 "
            "GROUP BY 1 ORDER BY 1")):
        issues.append({"source": "DW", "entity": "dim_market_product", "entity_key": key,
                       "issue_code": "UNMAPPED_WEB_CATEGORY", "severity": "WARN",
                       "details": f"{n} listed products; add this key to seed/web_category_map.csv"})
    for line, key in conn.execute(text(
            "SELECT s.seed_row_number, s.key_value FROM int.web_category_map_seed s "
            "WHERE NOT EXISTS (SELECT 1 FROM int.web_category_map m "
            "                  WHERE m.category_map_key = s.category_map_key AND m.mapping_source = 'MANUAL') "
            "ORDER BY 1")):
        issues.append({"source": "SEED", "entity": "web_category_map.csv", "entity_key": f"line {line}",
                       "issue_code": "SEED_CATEGORY_NOT_FOUND", "severity": "ERROR",
                       "details": f"{key}: the ERP category name or id does not exist"})
    for line, web, erp in conn.execute(text(
            "SELECT o.seed_row_number, o.web_sku_norm, o.erp_sku_norm FROM int.product_match_override o "
            "WHERE NOT EXISTS (SELECT 1 FROM dw.dim_market_product m WHERE m.sku_norm = o.web_sku_norm) "
            "   OR NOT EXISTS (SELECT 1 FROM int.erp_product_key k WHERE k.sku_norm = o.erp_sku_norm) "
            "ORDER BY 1")):
        issues.append({"source": "SEED", "entity": "product_match_override.csv", "entity_key": f"line {line}",
                       "issue_code": "SEED_SKU_NOT_FOUND", "severity": "WARN",
                       "details": f"{web} / {erp}: web SKU or ERP SKU not found; the row has no effect"})
    return issues


def export_category_keys(pg: Engine, out_path: Path) -> int:
    """Write every web category key with its current mapping, to help maintain the seed file."""
    with pg.connect() as conn:
        rows = conn.execute(text("""
            SELECT CASE WHEN m.category_map_key LIKE 'URL:%' THEN 'URL_PATH' ELSE 'FEED_CATEGORY' END AS key_type,
                   substr(m.category_map_key, strpos(m.category_map_key, ':') + 1) AS key_value,
                   count(*) FILTER (WHERE m.is_currently_listed)    AS listed_products,
                   count(*) FILTER (WHERE m.erp_presence_status = 'NOT_IN_ERP') AS web_only_products,
                   max(map.mapping_source)                          AS current_mapping,
                   max(c.category_name)                             AS mapped_erp_category,
                   string_agg(DISTINCT m.web_category, ' / ')       AS web_categories,
                   (array_agg(m.display_name ORDER BY m.display_name))[1:3] AS sample_products
            FROM dw.dim_market_product m
            LEFT JOIN int.web_category_map map     ON map.category_map_key = m.category_map_key
            LEFT JOIN dw.dim_product_category c    ON c.category_id = map.category_id
            WHERE m.market_product_sk > 0 AND m.category_map_key IS NOT NULL
            GROUP BY m.category_map_key
            ORDER BY 1, 2""")).all()
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with out_path.open("w", encoding="utf-8-sig", newline="") as fh:
        writer = csv.writer(fh)
        writer.writerow(["key_type", "key_value", "listed_products", "web_only_products", "current_mapping",
                         "mapped_erp_category", "web_categories", "sample_products"])
        for r in rows:
            writer.writerow([*r[:7], " | ".join(r[7] or [])])
    return len(rows)
