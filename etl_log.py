"""
etl_log.py - logging to files/console and run bookkeeping in the etl schema.

The bookkeeping connection runs in AUTOCOMMIT mode on purpose: a step that
fails and rolls back its own transaction still leaves its FAILED status and
error message in etl.step_run and etl.batch_run.
"""
from __future__ import annotations

import json
import logging
import sys
import time
from contextlib import contextmanager
from datetime import date
from pathlib import Path
from typing import Any, Iterable, Iterator

from sqlalchemy import Engine, text

LOGGER_NAME = "appliance_dw"
LOCK_KEY = "appliance_dw_etl"


def setup_logging(log_dir: Path, level: str = "INFO") -> logging.Logger:
    log_dir.mkdir(parents=True, exist_ok=True)
    logger = logging.getLogger(LOGGER_NAME)
    if logger.handlers:  # already configured (tests, repeated calls)
        return logger
    logger.setLevel(level)
    fmt = logging.Formatter("%(asctime)s %(levelname)-7s %(name)s - %(message)s", "%Y-%m-%d %H:%M:%S")
    file_handler = logging.FileHandler(log_dir / f"etl_{date.today():%Y%m%d}.log", encoding="utf-8")
    file_handler.setFormatter(fmt)
    # On Windows a redirected stdout uses the ANSI code page; never let a product name with an
    # unusual character break logging (run_etl.bat also sets PYTHONUTF8=1).
    if hasattr(sys.stdout, "reconfigure"):
        try:
            sys.stdout.reconfigure(errors="backslashreplace")
        except (ValueError, OSError):
            pass
    console = logging.StreamHandler(sys.stdout)
    console.setFormatter(fmt)
    logger.addHandler(file_handler)
    logger.addHandler(console)
    logger.propagate = False
    return logger


class BatchRun:
    """One ETL run: an etl.batch_run row, step rows, DQ results and DQ issues."""

    def __init__(self, engine: Engine, business_date: date, steps_requested: str, logger: logging.Logger):
        self.engine = engine
        self.logger = logger
        self._conn = engine.connect().execution_options(isolation_level="AUTOCOMMIT")
        self._lock_conn = None
        self.batch_id: int = self._conn.execute(
            text("INSERT INTO etl.batch_run (business_date, steps_requested) "
                 "VALUES (:d, :s) RETURNING batch_id"),
            {"d": business_date, "s": steps_requested},
        ).scalar_one()
        self.summary: dict[str, Any] = {}

    # ------------------------------------------------------------- locking ---
    def acquire_lock(self) -> bool:
        """Session-level advisory lock so two runs can never overlap."""
        self._lock_conn = self.engine.connect().execution_options(isolation_level="AUTOCOMMIT")
        got = self._lock_conn.execute(
            text("SELECT pg_try_advisory_lock(hashtext(:k))"), {"k": LOCK_KEY}
        ).scalar()
        return bool(got)

    def release_lock(self) -> None:
        if self._lock_conn is not None:
            try:
                self._lock_conn.execute(text("SELECT pg_advisory_unlock(hashtext(:k))"), {"k": LOCK_KEY})
            finally:
                self._lock_conn.close()
                self._lock_conn = None

    # --------------------------------------------------------------- steps ---
    @contextmanager
    def step(self, name: str) -> Iterator[dict]:
        """Context manager that records a step. Put row counts into the yielded dict."""
        info: dict[str, Any] = {}
        step_id = self._conn.execute(
            text("INSERT INTO etl.step_run (batch_id, step_name) VALUES (:b, :n) RETURNING step_run_id"),
            {"b": self.batch_id, "n": name},
        ).scalar_one()
        started = time.monotonic()
        self.logger.info("Step %s started", name)
        try:
            yield info
        except Exception as exc:
            self._conn.execute(
                text("UPDATE etl.step_run SET finished_at = now(), status = 'FAILED', message = :m, "
                     "details = CAST(:d AS jsonb) WHERE step_run_id = :id"),
                {"m": str(exc)[:4000], "d": json.dumps(info, default=str), "id": step_id},
            )
            self.logger.error("Step %s FAILED after %.1fs: %s", name, time.monotonic() - started, exc)
            raise
        rows = info.get("rows_affected")
        self._conn.execute(
            text("UPDATE etl.step_run SET finished_at = now(), status = 'SUCCEEDED', rows_affected = :r, "
                 "details = CAST(:d AS jsonb) WHERE step_run_id = :id"),
            {"r": rows, "d": json.dumps(info, default=str), "id": step_id},
        )
        self.summary[name] = info
        self.logger.info("Step %s finished in %.1fs (%s)", name, time.monotonic() - started,
                         ", ".join(f"{k}={v}" for k, v in info.items() if k != "steps") or "no counts")

    def finish(self, status: str, message: str | None = None, scrape_file: str | None = None) -> None:
        self._conn.execute(
            text("UPDATE etl.batch_run SET finished_at = now(), status = :s, message = :m, "
                 "summary = CAST(:j AS jsonb), scrape_file = COALESCE(:f, scrape_file) WHERE batch_id = :b"),
            {"s": status, "m": (message or "")[:4000] or None, "j": json.dumps(self.summary, default=str),
             "f": scrape_file, "b": self.batch_id},
        )

    def close(self) -> None:
        self.release_lock()
        self._conn.close()

    # ------------------------------------------------------ data quality ---
    def record_dq_results(self, check_group: str, results: Iterable[dict]) -> list[dict]:
        """Store check rows: check_name, severity, passed, failed_count, total_count, details."""
        stored = []
        for r in results:
            row = {
                "b": self.batch_id,
                "g": r.get("check_group") or check_group,
                "n": r["check_name"],
                "s": r["severity"],
                "p": bool(r["passed"]),
                "f": r.get("failed_count"),
                "t": r.get("total_count"),
                "d": r.get("details"),
            }
            self._conn.execute(
                text("INSERT INTO etl.dq_result (batch_id, check_group, check_name, severity, passed, "
                     "failed_count, total_count, details) VALUES (:b, :g, :n, :s, :p, :f, :t, :d)"),
                row,
            )
            stored.append(r)
            level = logging.INFO if r["passed"] else (logging.ERROR if r["severity"] == "ERROR" else logging.WARNING)
            self.logger.log(level, "DQ %-5s %-4s %s: failed=%s total=%s %s", r["severity"],
                            "PASS" if r["passed"] else "FAIL", r["check_name"], r.get("failed_count"),
                            r.get("total_count"), r.get("details") or "")
        return stored

    def record_dq_issues(self, issues: Iterable[dict]) -> int:
        """Store row-level issues: source, entity, entity_key, issue_code, severity, details."""
        rows = [
            {"b": self.batch_id, "src": i["source"], "e": i["entity"], "k": i.get("entity_key"),
             "c": i["issue_code"], "s": i.get("severity", "WARN"), "d": i.get("details")}
            for i in issues
        ]
        if rows:
            self._conn.execute(
                text("INSERT INTO etl.dq_issue (batch_id, source, entity, entity_key, issue_code, severity, details) "
                     "VALUES (:b, :src, :e, :k, :c, :s, :d)"),
                rows,
            )
        return len(rows)
