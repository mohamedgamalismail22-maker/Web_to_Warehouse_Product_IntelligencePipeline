"""
db.py - database connections and SQL helpers shared by every ETL module.

* ``mysql_engine`` / ``pg_engine`` build SQLAlchemy engines (PyMySQL, psycopg2).
* ``copy_rows`` bulk-loads rows into PostgreSQL with COPY (fast, transactional).
* ``run_sql_file`` executes a load script split into named steps
  (``-- @step: <name>`` markers) and returns per-step row counts.
* ``run_ddl_file`` executes a DDL script as-is through the driver.
"""
from __future__ import annotations

import csv
import io
import json
import logging
import re
from dataclasses import dataclass
from datetime import date, datetime, time
from decimal import Decimal
from pathlib import Path
from typing import Any, Iterable, Sequence

from sqlalchemy import URL, Connection, Engine, create_engine, text

from config import DbSettings

log = logging.getLogger("appliance_dw.db")

NULL_MARKER = "\\N"
STEP_MARKER = re.compile(r"^--\s*@step:\s*(?P<name>[A-Za-z0-9_.\-]+)\s*$", re.MULTILINE)
BIND_PARAM = re.compile(r"(?<![:\w]):(?P<name>[A-Za-z_][A-Za-z0-9_]*)\b")


class SqlStepError(RuntimeError):
    """A named SQL step failed; the message names the file and the step."""


def mysql_engine(cfg: DbSettings) -> Engine:
    url = URL.create(
        "mysql+pymysql",
        username=cfg.user,
        password=cfg.password,
        host=cfg.host,
        port=cfg.port,
        database=cfg.database,
        query={"charset": "utf8mb4"},
    )
    return create_engine(url, pool_pre_ping=True, pool_recycle=3600)


def pg_engine(cfg: DbSettings) -> Engine:
    url = URL.create(
        "postgresql+psycopg2",
        username=cfg.user,
        password=cfg.password,
        host=cfg.host,
        port=cfg.port,
        database=cfg.database,
    )
    return create_engine(
        url,
        pool_pre_ping=True,
        connect_args={"application_name": "appliance_dw_etl", "client_encoding": "utf8"},
    )


# ----------------------------------------------------------------- COPY ---
def _pg_array(values: Sequence[Any]) -> str:
    parts = []
    for v in values:
        if v is None:
            parts.append("NULL")
        elif isinstance(v, (int, float, Decimal)) and not isinstance(v, bool):
            parts.append(str(v))
        else:
            s = str(v).replace("\\", "\\\\").replace('"', '\\"')
            parts.append(f'"{s}"')
    return "{" + ",".join(parts) + "}"


def _to_copy_text(value: Any) -> str:
    """Convert one Python value into the text COPY expects (CSV format)."""
    if value is None:
        return NULL_MARKER
    if isinstance(value, float) and value != value:  # NaN from pandas
        return NULL_MARKER
    if isinstance(value, bool):
        return "t" if value else "f"
    if isinstance(value, (datetime, date, time)):
        return value.isoformat(sep=" ") if isinstance(value, datetime) else value.isoformat()
    if isinstance(value, Decimal):
        return format(value, "f")
    if isinstance(value, (list, tuple)):
        return _pg_array(value)
    if isinstance(value, dict):
        return json.dumps(value, ensure_ascii=False, sort_keys=True)
    if isinstance(value, bytes):
        return value.decode("utf-8")
    text_value = str(value)
    if text_value == NULL_MARKER:  # a real "\N" text value would be read as NULL
        raise ValueError("The text value '\\N' cannot be loaded with COPY")
    return text_value


def copy_rows(conn: Connection, table: str, columns: Sequence[str], rows: Iterable[Sequence[Any]]) -> int:
    """Bulk-insert rows with COPY inside the caller's transaction. Returns the row count."""
    buffer = io.StringIO()
    writer = csv.writer(buffer, lineterminator="\n")
    count = 0
    for row in rows:
        writer.writerow([_to_copy_text(v) for v in row])
        count += 1
    if count == 0:
        return 0
    buffer.seek(0)
    column_list = ", ".join(columns)
    sql = f"COPY {table} ({column_list}) FROM STDIN WITH (FORMAT csv, NULL '{NULL_MARKER}')"
    raw = conn.connection.dbapi_connection
    with raw.cursor() as cur:
        cur.copy_expert(sql, buffer)
    return count


def copy_dataframe(conn: Connection, table: str, df, columns: Sequence[str] | None = None) -> int:
    """COPY a pandas DataFrame; NaN/None become NULL."""
    cols = list(columns or df.columns)
    records = df[cols].astype(object).where(df[cols].notna(), None).itertuples(index=False, name=None)
    return copy_rows(conn, table, cols, records)


# ------------------------------------------------------------- SQL files ---
@dataclass
class StepResult:
    file: str
    step: str
    rowcount: int
    rows: list[tuple] | None = None
    columns: list[str] | None = None


def split_steps(sql_text: str, file_label: str) -> list[tuple[str, str]]:
    """Split a load script on '-- @step: name' markers into (name, sql) pairs."""
    matches = list(STEP_MARKER.finditer(sql_text))
    if not matches:
        raise SqlStepError(f"{file_label}: no '-- @step:' markers found")
    steps = []
    for i, m in enumerate(matches):
        end = matches[i + 1].start() if i + 1 < len(matches) else len(sql_text)
        body = sql_text[m.end():end].strip()
        body = body.rstrip().rstrip(";").strip()
        if body:
            steps.append((m.group("name"), body))
    return steps


def run_sql_file(conn: Connection, path: Path, params: dict[str, Any] | None = None) -> list[StepResult]:
    """Run each step of a load script in the caller's transaction.

    Only the bind parameters that a step references (``:name``) are passed to it.
    A step that returns rows (SELECT) has them returned as tuples, with the
    column names in ``columns``.
    """
    params = params or {}
    sql_text = path.read_text(encoding="utf-8")
    results: list[StepResult] = []
    for name, body in split_steps(sql_text, path.name):
        needed = {m.group("name") for m in BIND_PARAM.finditer(body)}
        missing = needed - params.keys()
        if missing:
            raise SqlStepError(f"{path.name} step {name}: missing parameters {sorted(missing)}")
        try:
            result = conn.execute(text(body), {k: params[k] for k in needed})
        except Exception as exc:
            detail = str(getattr(exc, "orig", None) or exc).strip()
            raise SqlStepError(f"{path.name} step '{name}' failed: {detail}") from exc
        if result.returns_rows:
            columns = list(result.keys())
            rows = [tuple(r) for r in result]
            rowcount = len(rows)
        else:
            columns, rows = None, None
            rowcount = max(result.rowcount, 0)
        log.debug("%s / %s: %s rows", path.name, name, rowcount)
        results.append(StepResult(path.name, name, rowcount, rows, columns))
    return results


def check_rows(results: list[StepResult]) -> list[dict]:
    """Turn check-step rows (check_name, severity, passed, failed, total, details) into dicts."""
    checks = []
    for res in results:
        for row in res.rows or []:
            name, severity, passed, failed, total, details = row[:6]
            checks.append({"check_name": name, "severity": severity, "passed": bool(passed),
                           "failed_count": int(failed) if failed is not None else None,
                           "total_count": int(total) if total is not None else None,
                           "details": details})
    return checks


def run_ddl_file(conn: Connection, path: Path) -> None:
    """Execute a DDL script exactly as written (no bind parameters, % is literal)."""
    sql_text = path.read_text(encoding="utf-8")
    raw = conn.connection.dbapi_connection
    with raw.cursor() as cur:
        cur.execute(sql_text)


def scalar(conn: Connection, sql: str, params: dict[str, Any] | None = None) -> Any:
    return conn.execute(text(sql), params or {}).scalar()
