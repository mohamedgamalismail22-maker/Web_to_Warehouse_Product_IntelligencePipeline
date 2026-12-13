"""
load_facts.py - loads the 15 fact tables.

Each script runs in its own transaction (a failure rolls back only that fact
family, and the error names the file and step). The order matters:
  40 sales, 41 purchasing, 42 list prices + assortment + supplier catalog,
  43 stock movements (and the snapshot rebuild request), 44 daily inventory
  snapshot from the earliest changed day (needs 43),
  45 web listings (needs 42 list prices), 46 coverage (needs 44 and 45),
  47 similarity (needs 45 and 42).
"""
from __future__ import annotations

import logging
from typing import Any

from sqlalchemy import Engine

from config import LOAD_SQL_DIR
from db import run_sql_file

log = logging.getLogger("appliance_dw.load_facts")

FACT_FILES = [
    "40_fact_sales.sql",
    "41_fact_purchasing.sql",
    "42_fact_product_lists.sql",
    "43_fact_inventory_movement.sql",
    "44_fact_inventory_snapshot.sql",
    "45_fact_web_listing.sql",
    "46_fact_coverage.sql",
    "47_fact_similarity.sql",
]
# Steps that rebuild derived rows or only do bookkeeping: not counted as source changes.
REBUILD_STEPS = {"inventory_snapshot_window", "inventory_snapshot_clear", "inventory_snapshot_build",
                 "inventory_rebuild_request_consume", "inventory_snapshot_window_info",
                 "movement_rebuild_request", "coverage_clear_day", "coverage_build_day",
                 "similarity_clear", "similarity_build"}


def load_facts(pg: Engine, params: dict[str, Any]) -> dict:
    counts: dict[str, int] = {}
    snapshot_from = None
    for file_name in FACT_FILES:
        with pg.begin() as conn:
            for res in run_sql_file(conn, LOAD_SQL_DIR / file_name, params):
                counts[res.step] = res.rowcount
                if res.step == "inventory_snapshot_window_info" and res.rows:
                    snapshot_from = res.rows[0][0]
        log.info("%s done", file_name)
    if snapshot_from is not None:
        log.info("Inventory snapshot rebuilt from %s to %s (%s rows)", snapshot_from, params["business_date"],
                 counts.get("inventory_snapshot_build", 0))
    changed = sum(v for k, v in counts.items() if k not in REBUILD_STEPS)
    return {
        "rows_affected": changed,
        "inventory_snapshot_rows": counts.get("inventory_snapshot_build", 0),
        "inventory_snapshot_from": str(snapshot_from) if snapshot_from else None,
        "coverage_rows": counts.get("coverage_build_day", 0),
        "similarity_rows": counts.get("similarity_build", 0),
        "steps": counts,
    }
