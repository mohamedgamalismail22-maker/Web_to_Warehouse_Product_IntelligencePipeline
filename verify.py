"""
verify.py - reconciliation of staging against the warehouse after a load.

Runs sql/checks/reconciliation.sql, stores every result in etl.dq_result
(group RECONCILIATION) and prints a compact report. A failed ERROR check
makes the batch FAILED; WARN checks are reported but do not fail it.
"""
from __future__ import annotations

import logging
from typing import Any

from sqlalchemy import Engine

from config import CHECK_SQL_DIR
from db import check_rows, run_sql_file
from etl_log import BatchRun

log = logging.getLogger("appliance_dw.verify")


def run_checks(pg: Engine, file_name: str, params: dict[str, Any]) -> list[dict]:
    with pg.connect() as conn:
        return check_rows(run_sql_file(conn, CHECK_SQL_DIR / file_name, params))


def verify(pg: Engine, params: dict[str, Any], batch: BatchRun) -> tuple[bool, dict]:
    checks = run_checks(pg, "reconciliation.sql", params)
    batch.record_dq_results("RECONCILIATION", checks)
    errors = [c for c in checks if not c["passed"] and c["severity"] == "ERROR"]
    warnings = [c for c in checks if not c["passed"] and c["severity"] == "WARN"]
    print_report(checks)
    return not errors, {"checks": len(checks), "failed_errors": len(errors), "failed_warnings": len(warnings),
                        "rows_affected": 0}


def print_report(checks: list[dict]) -> None:
    width = max((len(c["check_name"]) for c in checks), default=20)
    print("\nReconciliation report")
    print("-" * (width + 40))
    for c in checks:
        mark = "PASS" if c["passed"] else ("FAIL" if c["severity"] == "ERROR" else "WARN")
        print(f"{mark:5} {c['check_name']:<{width}}  {c.get('details') or ''}")
    print("-" * (width + 40))
