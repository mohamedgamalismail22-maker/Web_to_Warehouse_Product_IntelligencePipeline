"""
extract_mysql.py - full extraction of the 24 ERP tables from MySQL.

All tables are read inside ONE "START TRANSACTION WITH CONSISTENT SNAPSHOT"
so they reflect the same moment, even while the ERP keeps writing (no order
line without its order, no movement without its receipt line).
Rows are streamed with a server-side cursor in chunks of MYSQL_CHUNK_SIZE.
"""
from __future__ import annotations

import logging
from dataclasses import dataclass
from typing import Callable

import pandas as pd
from sqlalchemy import Engine, text

log = logging.getLogger("appliance_dw.extract_mysql")

# Table -> columns, in the order of the ERP DDL. Loading order follows
# dependencies only for readability; staging has no foreign keys.
ERP_TABLES: dict[str, list[str]] = {
    "governorate": ["governorate_id", "governorate_name"],
    "brand": ["brand_id", "brand_name", "is_generic"],
    "product_category": ["category_id", "parent_category_id", "category_name"],
    "sales_channel": ["channel_id", "channel_name", "is_online"],
    "payment_method": ["payment_method_id", "method_name", "is_cash_on_delivery", "is_installment"],
    "campaign": ["campaign_id", "campaign_name", "campaign_family", "start_date", "end_date"],
    "store": ["store_id", "store_code", "store_name", "governorate_id", "city", "address", "phone",
              "opened_date", "is_active"],
    "supplier": ["supplier_id", "supplier_name", "payment_terms_days", "is_active"],
    "product": ["product_id", "product_code", "manufacturer_sku", "product_name", "brand_id", "category_id",
                "source_category", "needs_review", "review_reason", "is_active"],
    "customer": ["customer_id", "customer_code", "full_name", "phone_e164", "governorate_id"],
    "employee": ["employee_id", "full_name", "store_id", "role", "is_active"],
    "product_price": ["product_id", "valid_from", "list_price"],
    "store_product": ["store_id", "product_id", "shelf_location", "reorder_level", "reorder_qty", "is_active"],
    "supplier_product": ["supplier_id", "product_id", "is_preferred"],
    "sales_order": ["order_id", "order_number", "order_ts", "store_id", "channel_id", "customer_id",
                    "sales_rep_id", "delivery_method", "delivery_fee", "status"],
    "sales_order_line": ["order_line_id", "order_id", "line_no", "product_id", "quantity", "list_price",
                         "discount_type", "campaign_id", "discount_pct", "discount_amount", "unit_price_net",
                         "line_total_incl_vat", "vat_rate", "vat_amount", "unit_cost"],
    "order_payment": ["order_payment_id", "order_id", "payment_method_id", "amount"],
    "purchase_order": ["po_id", "po_number", "supplier_id", "ship_to_store_id", "po_date", "po_type",
                       "payment_terms_days"],
    "purchase_order_line": ["po_line_id", "po_id", "line_no", "product_id", "ordered_qty", "unit_cost",
                            "vat_rate", "expected_delivery_date"],
    "goods_receipt": ["grn_id", "grn_number", "po_id", "store_id", "received_date"],
    "goods_receipt_line": ["grn_line_id", "grn_id", "po_line_id", "received_qty"],
    "ap_invoice": ["ap_invoice_id", "invoice_number", "supplier_id", "grn_id", "invoice_date", "due_date",
                   "amount_ex_vat", "vat_amount", "amount_incl_vat", "payment_status"],
    "ap_payment": ["ap_payment_id", "ap_invoice_id", "payment_date", "amount"],
    "stock_movement": ["movement_id", "store_id", "product_id", "movement_type", "movement_date", "qty_delta",
                       "unit_cost", "grn_line_id", "order_line_id"],
}

# Order of the primary key, used for a deterministic read order.
PRIMARY_KEYS: dict[str, list[str]] = {
    "product_price": ["product_id", "valid_from"],
    "store_product": ["store_id", "product_id"],
    "supplier_product": ["supplier_id", "product_id"],
}


class ExtractionError(RuntimeError):
    pass


@dataclass
class TableExtract:
    table: str
    source_count: int
    rows_read: int


def _order_by(table: str) -> str:
    return ", ".join(PRIMARY_KEYS.get(table, [ERP_TABLES[table][0]]))


def check_source_tables(engine: Engine, database: str) -> list[str]:
    """Return the ERP tables or columns missing in MySQL (empty list = all present)."""
    problems: list[str] = []
    with engine.connect() as conn:
        rows = conn.execute(
            text("SELECT table_name AS t, column_name AS c FROM information_schema.columns "
                 "WHERE table_schema = :db"), {"db": database}
        ).all()
    found: dict[str, set[str]] = {}
    for t, c in rows:
        found.setdefault(t.lower(), set()).add(c.lower())
    for table, cols in ERP_TABLES.items():
        if table not in found:
            problems.append(f"table {table} is missing")
            continue
        missing = [c for c in cols if c not in found[table]]
        if missing:
            problems.append(f"table {table} is missing columns {missing}")
    return problems


def extract_all(engine: Engine, chunk_size: int,
                handle_chunk: Callable[[str, list[str], pd.DataFrame], None]) -> list[TableExtract]:
    """Stream every ERP table to handle_chunk(table, columns, dataframe).

    DataFrames use dtype=object so integers stay integers (no float NaN
    coercion), decimals stay Decimal and NULL stays None.
    """
    results: list[TableExtract] = []
    with engine.connect() as conn:
        conn.exec_driver_sql("SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        conn.exec_driver_sql("START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY")
        try:
            for table, columns in ERP_TABLES.items():
                source_count = conn.exec_driver_sql(f"SELECT COUNT(*) FROM `{table}`").scalar()
                col_sql = ", ".join(f"`{c}`" for c in columns)
                result = conn.execution_options(stream_results=True, max_row_buffer=chunk_size).exec_driver_sql(
                    f"SELECT {col_sql} FROM `{table}` ORDER BY {_order_by(table)}"
                )
                rows_read = 0
                while True:
                    rows = result.fetchmany(chunk_size)
                    if not rows:
                        break
                    df = pd.DataFrame([tuple(r) for r in rows], columns=columns, dtype=object)
                    handle_chunk(table, columns, df)
                    rows_read += len(df)
                result.close()
                if rows_read != source_count:
                    raise ExtractionError(
                        f"{table}: read {rows_read} rows but the snapshot count is {source_count}")
                log.info("Extracted %-20s %9d rows", table, rows_read)
                results.append(TableExtract(table, source_count, rows_read))
        finally:
            conn.exec_driver_sql("COMMIT")
    return results
