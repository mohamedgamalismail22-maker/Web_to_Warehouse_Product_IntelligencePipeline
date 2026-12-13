"""
main.py - command line entry point of the appliance_dw ETL.

    python main.py init-db                 create schemas, tables, views (runs sql/01..09)
    python main.py check                   test MySQL, PostgreSQL, CSV and seed files
    python main.py run                     full daily pipeline
    python main.py run --from-step facts   resume from a step using the data already staged
    python main.py verify                  reconciliation checks only
    python main.py export-category-keys    write seed/category_keys_report.csv for the purchasing team

Exit codes: 0 success, 1 failure, 2 loaded but a reconciliation ERROR check
failed, 3 another run is already in progress, 4 configuration error.
"""
from __future__ import annotations

import argparse
import logging
import sys
import traceback
from pathlib import Path

from sqlalchemy import text

from config import INIT_SQL_FILES, PROJECT_ROOT, SQL_DIR, ConfigError, Settings, load_settings
from db import mysql_engine, pg_engine, run_ddl_file
from etl_log import BatchRun, setup_logging
from extract_csv import read_scrape_file
from extract_mysql import check_source_tables
from load_dimensions import load_dimensions
from load_facts import load_facts
from load_staging import load_csv_to_staging, load_erp_to_staging, load_seed_files
from market_products import export_category_keys, load_market_products
from transform import csv_quality_results, run_transform
from verify import run_checks, verify

STEPS = ["extract", "transform", "dimensions", "market", "facts", "verify"]
EXIT_OK, EXIT_FAILED, EXIT_VERIFY_FAILED, EXIT_LOCKED, EXIT_CONFIG = 0, 1, 2, 3, 4


class PipelineError(RuntimeError):
    pass


def build_params(settings: Settings, batch_id: int, full_snapshot: bool = False) -> dict:
    return {
        "batch_id": batch_id,
        "snapshot_full": full_snapshot,
        "business_date": settings.business_date,
        "fiscal_start_month": settings.fiscal_year_start_month,
        "revenue_statuses": [s.lower() for s in settings.revenue_statuses],
        "feed_threshold": settings.feed_completeness_threshold,
        "learn_threshold": settings.category_learn_threshold,
        "top_n": settings.similarity_top_n,
        "min_score": settings.similarity_min_score,
        "tolerance": settings.reconciliation_tolerance,
    }


# ------------------------------------------------------------------ steps ---
def step_extract(ctx: dict, info: dict) -> None:
    s: Settings = ctx["settings"]
    batch: BatchRun = ctx["batch"]
    info.update(load_erp_to_staging(ctx["pg"], ctx["mysql"], s.mysql_chunk_size, batch.batch_id))
    df, file_info = read_scrape_file(s.csv_path, s.scrape_date, s.timezone)
    if file_info.scrape_date > s.business_date:
        raise PipelineError(f"Scrape date {file_info.scrape_date} is after the business date {s.business_date}. "
                            "Fix SCRAPE_DATE or BUSINESS_DATE.")
    csv_info = load_csv_to_staging(ctx["pg"], df, file_info, batch.batch_id)
    seed_info, seed_issues = load_seed_files(ctx["pg"], s.seed_dir, batch.batch_id)
    batch.record_dq_issues(seed_issues)
    batch.record_dq_results("SEED", [{
        "check_name": "seed_files_valid", "severity": "ERROR",
        "passed": not any(i["severity"] == "ERROR" for i in seed_issues),
        "failed_count": sum(1 for i in seed_issues if i["severity"] == "ERROR"),
        "total_count": seed_info["category_map_rows"] + seed_info["match_override_rows"] + seed_info["invalid_rows"],
        "details": "invalid rows are skipped; see etl.dq_issue (source SEED)"}])
    ctx["scrape_file"] = file_info.file_name
    info.update({"csv": csv_info, "seeds": seed_info,
                 "rows_affected": info["rows_affected"] + csv_info["rows_affected"]})


def step_transform(ctx: dict, info: dict) -> None:
    batch: BatchRun = ctx["batch"]
    stats, issues = run_transform(ctx["pg"], batch.batch_id)
    batch.record_dq_issues(issues)
    batch.record_dq_results("CSV_SOURCE", csv_quality_results(stats, issues))
    erp_checks = run_checks(ctx["pg"], "erp_source_checks.sql", ctx["params"])
    batch.record_dq_results("ERP_SOURCE", erp_checks)
    info.update(stats)
    blocking = [c["check_name"] for c in erp_checks if not c["passed"] and c["severity"] == "ERROR"]
    if stats["rows_read"] != stats["rows_rejected"] + stats["listings_kept"] + stats["duplicate_rows_dropped"]:
        blocking.append("csv_every_row_accounted_for")
    if blocking:
        raise PipelineError(f"Source data checks failed before loading the warehouse: {blocking}")


def step_dimensions(ctx: dict, info: dict) -> None:
    info.update(load_dimensions(ctx["pg"], ctx["params"]))


def step_market(ctx: dict, info: dict) -> None:
    summary, issues = load_market_products(ctx["pg"], ctx["params"])
    batch: BatchRun = ctx["batch"]
    batch.record_dq_issues(issues)
    cat_bad = sum(1 for i in issues if i["issue_code"] == "SEED_CATEGORY_NOT_FOUND")
    sku_bad = sum(1 for i in issues if i["issue_code"] == "SEED_SKU_NOT_FOUND")
    batch.record_dq_results("SEED", [
        {"check_name": "seed_category_map_rows_resolved", "severity": "ERROR", "passed": cat_bad == 0,
         "failed_count": cat_bad, "total_count": summary["seed_category_rows"],
         "details": "web_category_map.csv rows whose ERP category does not exist (row ignored)"},
        {"check_name": "seed_match_override_rows_resolved", "severity": "WARN", "passed": sku_bad == 0,
         "failed_count": sku_bad, "total_count": summary["seed_override_rows"],
         "details": "product_match_override.csv rows whose web SKU or ERP SKU does not exist (row has no effect)"},
    ])
    info.update(summary)


def step_facts(ctx: dict, info: dict) -> None:
    info.update(load_facts(ctx["pg"], ctx["params"]))


def step_verify(ctx: dict, info: dict) -> None:
    ok, summary = verify(ctx["pg"], ctx["params"], ctx["batch"])
    info.update(summary)
    ctx["verified_ok"] = ok


STEP_FUNCTIONS = {"extract": step_extract, "transform": step_transform, "dimensions": step_dimensions,
                  "market": step_market, "facts": step_facts, "verify": step_verify}


# --------------------------------------------------------------- commands ---
def cmd_run(settings: Settings, args, logger: logging.Logger) -> int:
    steps = STEPS[STEPS.index(args.from_step):] if args.from_step else STEPS
    if args.only:
        steps = [s for s in STEPS if s in args.only]
    pg = pg_engine(settings.pg)
    mysql = mysql_engine(settings.mysql) if "extract" in steps else None

    with pg.connect() as conn:
        last = conn.execute(text("SELECT max(business_date) FROM etl.batch_run WHERE status = 'SUCCEEDED'")).scalar()
    if last and settings.business_date < last and not args.allow_backdate:
        logger.error("Business date %s is before the last successful run (%s). Use --allow-backdate only if "
                     "you really want to load an older day.", settings.business_date, last)
        return EXIT_CONFIG

    batch = BatchRun(pg, settings.business_date, ",".join(steps), logger)
    if not batch.acquire_lock():
        batch.finish("FAILED", "another ETL run holds the lock")
        batch.close()
        logger.error("Another appliance_dw ETL run is in progress; nothing was done.")
        return EXIT_LOCKED

    ctx = {"settings": settings, "pg": pg, "mysql": mysql, "batch": batch,
           "params": build_params(settings, batch.batch_id, args.full_snapshot), "verified_ok": True, "scrape_file": None}
    logger.info("Batch %s started: business date %s%s, steps %s", batch.batch_id, settings.business_date,
                " (override)" if settings.business_date_is_override else "", ", ".join(steps))
    try:
        for step in steps:
            with batch.step(step) as info:
                STEP_FUNCTIONS[step](ctx, info)
    except Exception as exc:
        logger.debug(traceback.format_exc())
        batch.finish("FAILED", f"{type(exc).__name__}: {exc}", ctx["scrape_file"])
        batch.close()
        logger.error("Batch %s FAILED: %s", batch.batch_id, exc)
        return EXIT_FAILED

    if not ctx["verified_ok"]:
        batch.finish("FAILED", "reconciliation ERROR checks failed; see etl.dq_result", ctx["scrape_file"])
        batch.close()
        logger.error("Batch %s loaded but reconciliation failed. See etl.dq_result.", batch.batch_id)
        return EXIT_VERIFY_FAILED
    seed_errors = 0
    with pg.connect() as conn:
        seed_errors = conn.execute(text(
            "SELECT count(*) FROM etl.dq_result WHERE batch_id = :b AND NOT passed AND severity = 'ERROR'"),
            {"b": batch.batch_id}).scalar()
    if seed_errors:
        batch.finish("FAILED", "data loaded, but ERROR data quality checks failed (see etl.dq_result)",
                     ctx["scrape_file"])
        batch.close()
        logger.error("Batch %s loaded with %s failed ERROR checks.", batch.batch_id, seed_errors)
        return EXIT_VERIFY_FAILED
    batch.finish("SUCCEEDED", None, ctx["scrape_file"])
    batch.close()
    logger.info("Batch %s SUCCEEDED", batch.batch_id)
    return EXIT_OK


def cmd_verify(settings: Settings, args, logger: logging.Logger) -> int:
    pg = pg_engine(settings.pg)
    batch = BatchRun(pg, settings.business_date, "verify", logger)
    ok, _ = verify(pg, build_params(settings, batch.batch_id), batch)
    batch.finish("SUCCEEDED" if ok else "FAILED", None if ok else "reconciliation ERROR checks failed")
    batch.close()
    return EXIT_OK if ok else EXIT_VERIFY_FAILED


def cmd_init_db(settings: Settings, args, logger: logging.Logger) -> int:
    pg = pg_engine(settings.pg)
    for name in INIT_SQL_FILES:
        with pg.begin() as conn:
            run_ddl_file(conn, SQL_DIR / name)
        logger.info("Applied %s", name)
    logger.info("Database objects are ready in %s", settings.pg.describe())
    return EXIT_OK


def cmd_check(settings: Settings, args, logger: logging.Logger) -> int:
    ok = True
    try:
        with mysql_engine(settings.mysql).connect() as conn:
            version = conn.exec_driver_sql("SELECT VERSION()").scalar()
        problems = check_source_tables(mysql_engine(settings.mysql), settings.mysql.database)
        logger.info("MySQL %s OK (%s)", version, settings.mysql.describe())
        for p in problems:
            ok = False
            logger.error("MySQL schema problem: %s", p)
    except Exception as exc:
        ok = False
        logger.error("MySQL connection failed (%s): %s", settings.mysql.describe(), exc)
    try:
        with pg_engine(settings.pg).connect() as conn:
            version = conn.execute(text("SHOW server_version")).scalar()
            ready = conn.execute(text("SELECT to_regclass('dw.dim_market_product') IS NOT NULL")).scalar()
        logger.info("PostgreSQL %s OK (%s)", version, settings.pg.describe())
        if not ready:
            ok = False
            logger.error("Warehouse tables not found: run python main.py init-db")
    except Exception as exc:
        ok = False
        logger.error("PostgreSQL connection failed (%s): %s", settings.pg.describe(), exc)
    try:
        df, info = read_scrape_file(settings.csv_path, settings.scrape_date, settings.timezone)
        logger.info("CSV OK: %s rows, scrape date %s (%s)", info.rows_read, info.scrape_date, info.scrape_date_source)
    except Exception as exc:
        ok = False
        logger.error("CSV problem: %s", exc)
    for name in ("web_category_map.csv", "product_match_override.csv"):
        path = settings.seed_dir / name
        if path.exists():
            logger.info("Seed file OK: %s", path)
        else:
            ok = False
            logger.error("Seed file missing: %s", path)
    logger.info("Business date %s (%s), revenue statuses %s", settings.business_date,
                "BUSINESS_DATE setting" if settings.business_date_is_override else f"today in {settings.timezone}",
                ", ".join(settings.revenue_statuses))
    return EXIT_OK if ok else EXIT_FAILED


def cmd_export_keys(settings: Settings, args, logger: logging.Logger) -> int:
    out = Path(args.out) if args.out else PROJECT_ROOT / "reports" / "category_keys_report.csv"
    n = export_category_keys(pg_engine(settings.pg), out)
    logger.info("Wrote %s web category keys to %s", n, out)
    return EXIT_OK


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="appliance_dw ETL: MySQL ERP + scraped CSV -> PostgreSQL")
    parser.add_argument("--env-file", help="path of the .env file (default: .env next to main.py)")
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("run", help="run the pipeline")
    run.add_argument("--from-step", choices=STEPS, help="start at this step, reusing data already staged")
    run.add_argument("--only", nargs="+", choices=STEPS, help="run only these steps")
    run.add_argument("--full-snapshot", action="store_true",
                     help="rebuild the whole inventory snapshot instead of only the changed days")
    run.add_argument("--allow-backdate", action="store_true",
                     help="allow a business date earlier than the last successful run")
    sub.add_parser("verify", help="run the reconciliation checks only")
    sub.add_parser("init-db", help="create schemas, tables, functions and views (sql/01..09)")
    sub.add_parser("check", help="test connections, CSV and seed files")
    exp = sub.add_parser("export-category-keys", help="list web category keys for seed/web_category_map.csv")
    exp.add_argument("--out", help="output CSV path")
    args = parser.parse_args(argv)

    try:
        settings = load_settings(args.env_file)
    except ConfigError as exc:
        print(f"Configuration error: {exc}", file=sys.stderr)
        return EXIT_CONFIG
    logger = setup_logging(settings.log_dir, settings.log_level)
    commands = {"run": cmd_run, "verify": cmd_verify, "init-db": cmd_init_db, "check": cmd_check,
                "export-category-keys": cmd_export_keys}
    try:
        return commands[args.command](settings, args, logger)
    except Exception as exc:
        logger.error("%s failed: %s", args.command, exc)
        logger.debug(traceback.format_exc())
        return EXIT_FAILED


if __name__ == "__main__":
    sys.exit(main())
