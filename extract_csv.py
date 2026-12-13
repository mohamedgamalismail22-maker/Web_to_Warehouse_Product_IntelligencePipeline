"""
extract_csv.py - reads the scraped product CSV exactly as delivered.

* The file's SHA-256 identifies the scrape: the same file loaded twice is the
  same scrape batch, so reruns never duplicate listings.
* Every value is kept as text; cleaning happens in transform.py.
* The specifications column contains line breaks inside quotes, so a
  quote-aware parser (pandas/csv) is used, never line splitting.
"""
from __future__ import annotations

import hashlib
import io
import logging
from dataclasses import dataclass
from datetime import date, datetime
from pathlib import Path
from zoneinfo import ZoneInfo

import pandas as pd

log = logging.getLogger("appliance_dw.extract_csv")

# CSV header -> staging column
CSV_COLUMNS = {
    "product_name": "product_name",
    "sku": "sku",
    "price": "price",
    "category": "category",
    "source_company": "source_company",
    "product url": "product_url",
    "image url": "image_url",
    "specifications": "specifications",
    "width (mm)": "width_mm",
    "depth (mm)": "depth_mm",
    "height (mm)": "height_mm",
    "gross width (mm)": "gross_width_mm",
    "gross depth (mm)": "gross_depth_mm",
    "gross height (mm)": "gross_height_mm",
}
STG_COLUMNS = ["file_sha256", "source_row_number", "source_file_name", *CSV_COLUMNS.values(), "etl_batch_id"]


class CsvFormatError(ValueError):
    pass


@dataclass
class ScrapeFileInfo:
    file_name: str
    file_sha256: str
    rows_read: int
    scrape_date: date
    scrape_date_source: str


def read_scrape_file(path: Path, scrape_date_setting: date | None, timezone: str) -> tuple[pd.DataFrame, ScrapeFileInfo]:
    if not path.exists():
        raise FileNotFoundError(f"CSV file not found: {path}. Check CSV_PATH in .env")
    data = path.read_bytes()
    sha = hashlib.sha256(data).hexdigest()
    try:
        content = data.decode("utf-8-sig")
    except UnicodeDecodeError as exc:
        raise CsvFormatError(f"{path.name} is not UTF-8 encoded: {exc}. Save it as UTF-8 and rerun.") from exc

    df = pd.read_csv(io.StringIO(content), dtype=str, keep_default_na=False, na_filter=False)
    header = {c: c.strip().lower() for c in df.columns}
    df = df.rename(columns=header)
    missing = [c for c in CSV_COLUMNS if c not in df.columns]
    if missing:
        raise CsvFormatError(f"{path.name} is missing columns {missing}. Found: {list(df.columns)}")
    extra = [c for c in df.columns if c not in CSV_COLUMNS]
    if extra:
        log.warning("Ignoring unexpected CSV columns: %s", extra)

    df = df[list(CSV_COLUMNS)].rename(columns=CSV_COLUMNS)
    df.insert(0, "source_row_number", range(1, len(df) + 1))
    df.insert(0, "source_file_name", path.name)
    df.insert(0, "file_sha256", sha)

    if scrape_date_setting:
        scrape_date, source = scrape_date_setting, "SCRAPE_DATE"
    else:
        scrape_date = datetime.fromtimestamp(path.stat().st_mtime, ZoneInfo(timezone)).date()
        source = "FILE_DATE"
    info = ScrapeFileInfo(path.name, sha, len(df), scrape_date, source)
    log.info("Read %s: %d rows, sha256 %s..., scrape date %s (%s)", path.name, len(df), sha[:12], scrape_date, source)
    return df, info
