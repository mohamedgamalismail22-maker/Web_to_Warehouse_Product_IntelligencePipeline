"""Static checks on the SQL files: they exist, are ASCII, split into named steps and use only known parameters."""
from datetime import date
from pathlib import Path

import pytest

from config import CHECK_SQL_DIR, INIT_SQL_FILES, LOAD_SQL_DIR, SQL_DIR
from db import BIND_PARAM, split_steps
from load_dimensions import DIMENSION_FILES
from load_facts import FACT_FILES
from market_products import MARKET_FILES

ALL_SQL = sorted(SQL_DIR.rglob("*.sql"))
STEP_FILES = [LOAD_SQL_DIR / f for f in DIMENSION_FILES + MARKET_FILES + FACT_FILES] + sorted(CHECK_SQL_DIR.glob("*.sql"))
KNOWN_PARAMS = {"batch_id", "snapshot_full", "business_date", "fiscal_start_month", "revenue_statuses", "feed_threshold",
                "learn_threshold", "top_n", "min_score", "tolerance"}


def test_build_params_matches_known_parameters():
    from main import build_params

    class _S:
        business_date = date(2026, 12, 10)
        fiscal_year_start_month = 1
        revenue_statuses = ["Completed"]
        feed_completeness_threshold = 0.7
        category_learn_threshold = 0.8
        similarity_top_n = 5
        similarity_min_score = 40
        reconciliation_tolerance = 0.01

    assert set(build_params(_S(), 1)) == KNOWN_PARAMS


def test_every_listed_file_exists():
    missing = [p for p in [SQL_DIR / f for f in INIT_SQL_FILES] + STEP_FILES if not p.exists()]
    assert not missing


def test_every_load_file_is_used():
    used = set(DIMENSION_FILES + MARKET_FILES + FACT_FILES)
    assert {p.name for p in LOAD_SQL_DIR.glob("*.sql")} == used


@pytest.mark.parametrize("path", ALL_SQL, ids=lambda p: p.name)
def test_sql_is_ascii(path: Path):
    path.read_text(encoding="ascii")          # psql on Windows reads files in the console code page


@pytest.mark.parametrize("path", STEP_FILES, ids=lambda p: p.name)
def test_steps_and_parameters(path: Path):
    steps = split_steps(path.read_text(encoding="utf-8"), path.name)
    names = [n for n, _ in steps]
    assert steps and len(names) == len(set(names)), "step names must be unique"
    for name, sql in steps:
        unknown = {m.group("name") for m in BIND_PARAM.finditer(sql)} - KNOWN_PARAMS
        assert not unknown, f"{path.name}:{name} uses unknown parameters {unknown}"
