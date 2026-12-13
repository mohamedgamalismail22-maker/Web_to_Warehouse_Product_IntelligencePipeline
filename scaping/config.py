"""
config.py - central configuration for the ETL.

Values come from environment variables or from a ".env" file located next to
this file (see .env.example). Nothing here needs editing for a normal run.
"""
import os
from pathlib import Path

try:
    from dotenv import load_dotenv
    load_dotenv(Path(__file__).resolve().parent / ".env")
except ImportError:  # python-dotenv is optional; plain environment variables still work
    pass

BASE_DIR = Path(__file__).resolve().parent

# ---------------------------------------------------------------- database
DB_HOST = os.getenv("DB_HOST", "127.0.0.1")
DB_PORT = int(os.getenv("DB_PORT", "3306"))
DB_USER = os.getenv("DB_USER", "root")
DB_PASSWORD = os.getenv("DB_PASSWORD", "2356563Mg#")
DB_NAME = os.getenv("DB_NAME", "appliance_erp")

# ------------------------------------------------------------------- files
DATA_DIR = Path(os.getenv("DATA_DIR", BASE_DIR / "data"))
ORDERS_CSV = DATA_DIR / "orders_and_sales.csv"
PURCHASES_CSV = DATA_DIR / "purchases.csv"
INVENTORY_CSV = DATA_DIR / "store_inventory.csv"
LOG_DIR = BASE_DIR / "logs"

# --------------------------------------------------------------- behaviour
BATCH_SIZE = int(os.getenv("BATCH_SIZE", "2000"))

# Business rules / documented assumptions (see docs/DATA_MAPPING.md)
VAT_RATE = 0.14                                   # Egypt VAT; verified against both CSVs
NON_CAMPAIGN_LABELS = {"No Campaign": "NONE", "Negotiated": "NEGOTIATED"}
GENERIC_BRAND_NAMES = {"unbranded", "generic", "no brand"}
STOCK_AFFECTING_ORDER_STATUSES = {"Completed", "Processing"}   # verified: matches snapshot 100 %

# valid_from for the (single, constant) list price of every product. Blank = earliest date in the data.
PRICE_VALID_FROM = os.getenv("PRICE_VALID_FROM") or None

# ap_payment has no source data for date/amount - see mapping doc.
AP_PAYMENT_DATE_RULE = os.getenv("AP_PAYMENT_DATE_RULE", "due_date")      # due_date | invoice_date
_ratio = os.getenv("PARTIAL_PAYMENT_RATIO")
PARTIAL_PAYMENT_RATIO = float(_ratio) if _ratio else None                 # None = skip partially-paid payments