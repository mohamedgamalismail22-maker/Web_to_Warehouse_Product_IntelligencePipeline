"""
load_staging.py - lands raw data in PostgreSQL.

* ERP tables  -> stg.<table>            (TRUNCATE, then COPY, one transaction)
* CSV rows    -> stg.web_product_raw     (TRUNCATE, then COPY)
              -> int.web_product_raw_archive (permanent; INSERT ... ON CONFLICT DO NOTHING)
              -> int.scrape_file         (file metadata for this run)
* Seed files  -> int.web_category_map_seed, int.product_match_override
  (both maintained by the purchasing team, reloaded on every run)
"""
from __future__ import annotations

import csv
import logging
from datetime import datetime
from pathlib import Path

import pandas as pd
from sqlalchemy import Engine, text

from db import copy_dataframe, copy_rows
from extract_csv import STG_COLUMNS, ScrapeFileInfo
from extract_mysql import ERP_TABLES, TableExtract, extract_all
from sku_rules import clean_text, normalize_sku

log = logging.getLogger("appliance_dw.load_staging")

CATEGORY_MAP_FILE = "web_category_map.csv"
MATCH_OVERRIDE_FILE = "product_match_override.csv"
CATEGORY_MAP_HEADER = ["key_type", "key_value", "erp_category_name", "erp_category_id", "notes"]
MATCH_OVERRIDE_HEADER = ["web_sku", "erp_manufacturer_sku", "decision", "decided_by", "decided_at", "note"]


class StagingError(RuntimeError):
    pass


class SeedFileError(ValueError):
    pass


# ------------------------------------------------------------------- ERP ---
def load_erp_to_staging(pg: Engine, mysql: Engine, chunk_size: int, batch_id: int) -> dict:
    """Full extract of the 24 ERP tables into stg, in ONE PostgreSQL transaction."""
    staged: dict[str, int] = {}
    with pg.begin() as conn:
        for table in ERP_TABLES:
            conn.execute(text(f"TRUNCATE TABLE stg.{table}"))

        def handle(table: str, columns: list[str], df: pd.DataFrame) -> None:
            df = df.copy()
            df["etl_batch_id"] = batch_id
            staged[table] = staged.get(table, 0) + copy_dataframe(conn, f"stg.{table}", df, [*columns, "etl_batch_id"])

        extracts: list[TableExtract] = extract_all(mysql, chunk_size, handle)
        for ex in extracts:
            in_stg = conn.execute(text(f"SELECT count(*) FROM stg.{ex.table}")).scalar()
            if in_stg != ex.source_count:
                raise StagingError(f"stg.{ex.table} holds {in_stg} rows but MySQL returned {ex.source_count}")
    return {"tables": len(staged), "rows_affected": sum(staged.values()),
            "per_table": {e.table: e.source_count for e in extracts}}


# ------------------------------------------------------------------- CSV ---
def load_csv_to_staging(pg: Engine, df: pd.DataFrame, info: ScrapeFileInfo, batch_id: int) -> dict:
    """Raw CSV rows to stg, the permanent archive and int.scrape_file (one transaction)."""
    df = df.copy()
    df["etl_batch_id"] = batch_id
    with pg.begin() as conn:
        conn.execute(text("TRUNCATE TABLE stg.web_product_raw"))
        rows = copy_dataframe(conn, "stg.web_product_raw", df, STG_COLUMNS)
        archived = conn.execute(text(
            "INSERT INTO int.web_product_raw_archive (file_sha256, source_row_number, source_file_name, "
            "product_name, sku, price, category, source_company, product_url, image_url, specifications, "
            "width_mm, depth_mm, height_mm, gross_width_mm, gross_depth_mm, gross_height_mm, first_batch_id) "
            "SELECT file_sha256, source_row_number, source_file_name, product_name, sku, price, category, "
            "source_company, product_url, image_url, specifications, width_mm, depth_mm, height_mm, "
            "gross_width_mm, gross_depth_mm, gross_height_mm, etl_batch_id FROM stg.web_product_raw "
            "ON CONFLICT (file_sha256, source_row_number) DO NOTHING")).rowcount
        conn.execute(text("TRUNCATE TABLE int.scrape_file"))
        conn.execute(text(
            "INSERT INTO int.scrape_file (file_sha256, file_name, scrape_date, scrape_date_source, rows_read, "
            "rows_rejected, listings_kept, duplicate_rows_dropped, landing_page_rows, feeds_present, "
            "feed_row_counts, etl_batch_id) VALUES (:sha, :name, :d, :src, :n, 0, 0, 0, 0, '{}', '{}'::jsonb, :b)"),
            {"sha": info.file_sha256, "name": info.file_name, "d": info.scrape_date,
             "src": info.scrape_date_source, "n": info.rows_read, "b": batch_id})
    return {"rows_affected": rows, "rows_archived_new": archived, "file": info.file_name,
            "scrape_date": str(info.scrape_date)}


# ----------------------------------------------------------------- seeds ---
def _read_seed(path: Path, expected: list[str]) -> list[tuple[int, dict]]:
    if not path.exists():
        raise SeedFileError(f"Seed file {path} not found. Restore it (header row at least) and rerun.")
    with path.open("r", encoding="utf-8-sig", newline="") as fh:
        reader = csv.DictReader(fh)
        header = [h.strip().lower() for h in (reader.fieldnames or [])]
        if header[: len(expected)] != expected:
            raise SeedFileError(f"{path.name}: header must start with {','.join(expected)}; found {','.join(header)}")
        rows = []
        for i, raw in enumerate(reader, start=2):  # line 1 is the header
            row = {k.strip().lower(): clean_text(v) for k, v in raw.items() if k is not None}
            if any(row.values()):
                rows.append((i, row))
        return rows


def category_map_key(key_type: str, key_value: str) -> str:
    """Same key format as transform.category_key()."""
    value = clean_text(key_value).lower()
    if key_type == "URL_PATH":
        return "URL:" + value.strip("/")
    feed, _, category = value.partition("|")
    return "FEED:" + feed.strip() + "|" + category.strip()


def load_seed_files(pg: Engine, seed_dir: Path, batch_id: int) -> tuple[dict, list[dict]]:
    issues: list[dict] = []
    cat_rows, override_rows = [], {}

    for line_no, r in _read_seed(seed_dir / CATEGORY_MAP_FILE, CATEGORY_MAP_HEADER):
        key_type = r.get("key_type", "").upper()
        key_value = r.get("key_value", "")
        cat_id_raw = r.get("erp_category_id", "")
        cat_name = r.get("erp_category_name", "") or None
        problem = None
        if key_type not in ("URL_PATH", "FEED_CATEGORY"):
            problem = f"key_type must be URL_PATH or FEED_CATEGORY, got {key_type!r}"
        elif not key_value:
            problem = "key_value is empty"
        elif key_type == "FEED_CATEGORY" and "|" not in key_value:
            problem = "FEED_CATEGORY key_value must look like feed_code|web category"
        elif not cat_id_raw and not cat_name:
            problem = "give erp_category_name or erp_category_id"
        cat_id = None
        if not problem and cat_id_raw:
            try:
                cat_id = int(cat_id_raw)
            except ValueError:
                problem = f"erp_category_id must be a whole number, got {cat_id_raw!r}"
        if problem:
            issues.append({"source": "SEED", "entity": CATEGORY_MAP_FILE, "entity_key": f"line {line_no}",
                           "issue_code": "INVALID_SEED_ROW", "severity": "ERROR", "details": problem})
            continue
        cat_rows.append((line_no, key_type, key_value, category_map_key(key_type, key_value), cat_id, cat_name,
                         r.get("notes") or None, batch_id))

    for line_no, r in _read_seed(seed_dir / MATCH_OVERRIDE_FILE, MATCH_OVERRIDE_HEADER):
        web, erp = normalize_sku(r.get("web_sku")), normalize_sku(r.get("erp_manufacturer_sku"))
        decision = r.get("decision", "").upper()
        decided_at = None
        problem = None
        if not web or not erp:
            problem = "web_sku and erp_manufacturer_sku are both required"
        elif decision not in ("CONFIRM", "REJECT"):
            problem = f"decision must be CONFIRM or REJECT, got {decision!r}"
        elif r.get("decided_at"):
            try:
                decided_at = datetime.strptime(r["decided_at"], "%Y-%m-%d").date()
            except ValueError:
                problem = f"decided_at must use YYYY-MM-DD, got {r['decided_at']!r}"
        if problem:
            issues.append({"source": "SEED", "entity": MATCH_OVERRIDE_FILE, "entity_key": f"line {line_no}",
                           "issue_code": "INVALID_SEED_ROW", "severity": "ERROR", "details": problem})
            continue
        if (web, erp) in override_rows:
            issues.append({"source": "SEED", "entity": MATCH_OVERRIDE_FILE, "entity_key": f"{web} / {erp}",
                           "issue_code": "DUPLICATE_SEED_ROW", "severity": "WARN",
                           "details": f"line {line_no} replaces line {override_rows[(web, erp)][2]}"})
        override_rows[(web, erp)] = (web, erp, line_no, decision, r.get("decided_by") or None, decided_at,
                                     r.get("note") or None, batch_id)

    with pg.begin() as conn:
        conn.execute(text("TRUNCATE TABLE int.web_category_map_seed"))
        conn.execute(text("TRUNCATE TABLE int.product_match_override"))
        n_map = copy_rows(conn, "int.web_category_map_seed",
                          ["seed_row_number", "key_type", "key_value", "category_map_key", "erp_category_id",
                           "erp_category_name", "notes", "loaded_batch_id"], cat_rows)
        n_ovr = copy_rows(conn, "int.product_match_override",
                          ["web_sku_norm", "erp_sku_norm", "seed_row_number", "decision", "decided_by",
                           "decided_at", "note", "loaded_batch_id"], override_rows.values())
    return {"category_map_rows": n_map, "match_override_rows": n_ovr, "invalid_rows": len(issues)}, issues


