"""
load_dimensions.py - loads all ERP-driven and conformed dimensions.

Every script in DIMENSION_FILES runs inside ONE transaction: either all
dimensions move to the new state or none does. Order matters: brand and
category before product (product points to them), the web feeds and the
scrape audit row before the market product step.
"""
from __future__ import annotations

import logging
from typing import Any

from sqlalchemy import Engine, text

from config import LOAD_SQL_DIR
from db import run_sql_file

log = logging.getLogger("appliance_dw.load_dimensions")

DIMENSION_FILES = [
    "10_dim_date_time.sql",
    "11_dim_brand.sql",
    "12_dim_product_category.sql",
    "13_dim_web_source_scrape_batch.sql",
    "14_dim_store.sql",
    "15_dim_customer.sql",
    "16_dim_employee.sql",
    "17_dim_supplier_reference.sql",
    "18_dim_order_profile.sql",
    "19_dim_product.sql",
]
MAX_CATEGORY_DEPTH = 3


class DimensionLoadError(RuntimeError):
    pass


def check_category_depth(pg: Engine) -> int:
    """Stop with a clear message when the ERP category tree is deeper than 3 levels."""
    with pg.connect() as conn:
        depth = conn.execute(text("""
            WITH RECURSIVE tree AS (
                SELECT category_id, 1 AS depth, ARRAY[category_id] AS path
                FROM stg.product_category WHERE parent_category_id IS NULL
                UNION ALL
                SELECT c.category_id, t.depth + 1, t.path || c.category_id
                FROM stg.product_category c JOIN tree t ON c.parent_category_id = t.category_id
                WHERE NOT (c.category_id = ANY (t.path)))
            SELECT COALESCE(max(depth), 0) FROM tree""")).scalar()
    if depth > MAX_CATEGORY_DEPTH:
        raise DimensionLoadError(
            f"The ERP category tree is {depth} levels deep; the warehouse flattens at most "
            f"{MAX_CATEGORY_DEPTH} (level_1..level_3). Add level columns or shorten the tree.")
    return depth


def load_dimensions(pg: Engine, params: dict[str, Any]) -> dict:
    depth = check_category_depth(pg)
    counts: dict[str, int] = {}
    with pg.begin() as conn:
        for file_name in DIMENSION_FILES:
            for res in run_sql_file(conn, LOAD_SQL_DIR / file_name, params):
                counts[f"{file_name[:-4]}.{res.step}"] = res.rowcount
    changed = sum(v for k, v in counts.items()
                  if not k.endswith(("_stage", "scrape_batch_touch", "dim_date_extend")))
    log.info("Dimensions loaded: %d rows inserted or updated", changed)
    return {"rows_affected": changed, "category_depth": depth, "steps": counts}
