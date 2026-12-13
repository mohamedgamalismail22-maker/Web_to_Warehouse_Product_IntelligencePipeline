"""
config.py - settings for the appliance_dw ETL.

All settings come from environment variables. A local ``.env`` file (see
``.env.example``) is loaded automatically; real environment variables win over
the file. No password is ever hard-coded in this project.
"""
from __future__ import annotations

import os
from dataclasses import dataclass
from datetime import date, datetime
from pathlib import Path
from zoneinfo import ZoneInfo

from dotenv import load_dotenv

PROJECT_ROOT = Path(__file__).resolve().parent
SQL_DIR = PROJECT_ROOT / "sql"
LOAD_SQL_DIR = SQL_DIR / "load"
CHECK_SQL_DIR = SQL_DIR / "checks"

# Scripts executed by "python main.py init-db", in order (00 needs superuser and psql).
INIT_SQL_FILES = [
    "01_schemas_and_roles.sql",
    "02_etl_control.sql",
    "03_staging_tables.sql",
    "04_integration_tables.sql",
    "05_dimensions.sql",
    "06_facts_and_bridge.sql",
    "07_indexes.sql",
    "08_seed_date_time_unknown.sql",
    "09_reporting_views.sql",
]


class ConfigError(ValueError):
    """Raised when a setting is missing or invalid."""


@dataclass(frozen=True)
class DbSettings:
    host: str
    port: int
    user: str
    password: str
    database: str

    def describe(self) -> str:
        """Connection description without the password, safe for logs."""
        return f"{self.user}@{self.host}:{self.port}/{self.database}"


@dataclass(frozen=True)
class Settings:
    mysql: DbSettings
    pg: DbSettings
    csv_path: Path
    scrape_date: date | None
    seed_dir: Path
    business_date: date
    business_date_is_override: bool
    timezone: str
    revenue_statuses: tuple[str, ...]
    fiscal_year_start_month: int
    mysql_chunk_size: int
    feed_completeness_threshold: float
    category_learn_threshold: float
    similarity_top_n: int
    similarity_min_score: float
    reconciliation_tolerance: float
    log_dir: Path
    log_level: str


def _get(name: str, default: str | None = None, required: bool = False) -> str | None:
    value = os.getenv(name)
    if value is None or value.strip() == "":
        if required:
            raise ConfigError(f"Missing required setting {name}. Add it to .env or the environment.")
        return default
    return value.strip()


def _int(name: str, default: int, low: int | None = None, high: int | None = None) -> int:
    raw = _get(name, str(default))
    try:
        value = int(raw)
    except ValueError as exc:
        raise ConfigError(f"Setting {name} must be a whole number, got {raw!r}") from exc
    if (low is not None and value < low) or (high is not None and value > high):
        raise ConfigError(f"Setting {name} must be between {low} and {high}, got {value}")
    return value


def _float(name: str, default: float, low: float | None = None, high: float | None = None) -> float:
    raw = _get(name, str(default))
    try:
        value = float(raw)
    except ValueError as exc:
        raise ConfigError(f"Setting {name} must be a number, got {raw!r}") from exc
    if (low is not None and value < low) or (high is not None and value > high):
        raise ConfigError(f"Setting {name} must be between {low} and {high}, got {value}")
    return value


def _date(name: str) -> date | None:
    raw = _get(name)
    if raw is None:
        return None
    try:
        return datetime.strptime(raw, "%Y-%m-%d").date()
    except ValueError as exc:
        raise ConfigError(f"Setting {name} must use the format YYYY-MM-DD, got {raw!r}") from exc


def _path(name: str, default: str) -> Path:
    path = Path(_get(name, default))
    return path if path.is_absolute() else (PROJECT_ROOT / path)


def _db(prefix: str, default_port: int) -> DbSettings:
    return DbSettings(
        host=_get(f"{prefix}_HOST", "localhost"),
        port=_int(f"{prefix}_PORT", default_port, 1, 65535),
        user=_get(f"{prefix}_USER", required=True),
        password=_get(f"{prefix}_PASSWORD", required=True),
        database=_get(f"{prefix}_DATABASE", required=True),
    )


def load_settings(env_file: str | os.PathLike | None = None) -> Settings:
    """Read and validate every setting. Raises ConfigError with a clear message."""
    load_dotenv(env_file or PROJECT_ROOT / ".env", override=False, encoding="utf-8")

    tz_name = _get("ETL_TIMEZONE", "Africa/Cairo")
    try:
        tz = ZoneInfo(tz_name)
    except Exception as exc:  # zoneinfo raises several exception types
        raise ConfigError(
            f"Unknown time zone {tz_name!r}. On Windows install the 'tzdata' package (it is in requirements.txt)."
        ) from exc

    business_override = _date("BUSINESS_DATE")
    business_date = business_override or datetime.now(tz).date()

    statuses = tuple(s.strip() for s in (_get("REVENUE_STATUSES", "Completed") or "").split(",") if s.strip())
    if not statuses:
        raise ConfigError("REVENUE_STATUSES must list at least one order status, e.g. Completed")

    log_level = (_get("LOG_LEVEL", "INFO") or "INFO").upper()
    if log_level not in {"DEBUG", "INFO", "WARNING", "ERROR"}:
        raise ConfigError(f"LOG_LEVEL must be DEBUG, INFO, WARNING or ERROR, got {log_level}")

    return Settings(
        mysql=_db("MYSQL", 3306),
        pg=_db("PG", 5432),
        csv_path=_path("CSV_PATH", "data/all_scraped_data.csv"),
        scrape_date=_date("SCRAPE_DATE"),
        seed_dir=_path("SEED_DIR", "seed"),
        business_date=business_date,
        business_date_is_override=business_override is not None,
        timezone=tz_name,
        revenue_statuses=statuses,
        fiscal_year_start_month=_int("FISCAL_YEAR_START_MONTH", 1, 1, 12),
        mysql_chunk_size=_int("MYSQL_CHUNK_SIZE", 50_000, 1_000, 1_000_000),
        feed_completeness_threshold=_float("FEED_COMPLETENESS_THRESHOLD", 0.70, 0.0, 1.0),
        category_learn_threshold=_float("CATEGORY_LEARN_THRESHOLD", 0.80, 0.5, 1.0),
        similarity_top_n=_int("SIMILARITY_TOP_N", 5, 1, 50),
        similarity_min_score=_float("SIMILARITY_MIN_SCORE", 40.0, 0.0, 100.0),
        reconciliation_tolerance=_float("RECONCILIATION_TOLERANCE", 0.01, 0.0, 1000.0),
        log_dir=_path("LOG_DIR", "logs"),
        log_level=log_level,
    )
