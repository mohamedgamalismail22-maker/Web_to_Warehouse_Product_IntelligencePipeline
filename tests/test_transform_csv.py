"""Transform rules, run on the real scraped file in data/ (no database needed)."""
from collections import Counter
from datetime import date
from decimal import Decimal
from pathlib import Path

import pytest

from extract_csv import CsvFormatError, read_scrape_file
from spec_parser import parse_specifications, specs_to_json
from transform import WEB_PRODUCT_COLUMNS, parse_price, transform_rows

DATA = Path(__file__).resolve().parents[1] / "data" / "all_scraped_data.csv"
pytestmark = pytest.mark.skipif(not DATA.exists(), reason="data/all_scraped_data.csv is not present")


@pytest.fixture(scope="module")
def result():
    df, info = read_scrape_file(DATA, date(2026, 12, 8), "Africa/Cairo")
    assert info.scrape_date == date(2026, 12, 8) and info.scrape_date_source == "SCRAPE_DATE"
    return transform_rows(df, set(), batch_id=0)


def col(name):
    return WEB_PRODUCT_COLUMNS.index(name)


def test_every_row_is_accounted_for(result):
    s = result.stats
    assert s["rows_read"] == 119
    assert s["rows_rejected"] == 0
    assert s["listings_kept"] == 113
    assert s["duplicate_rows_dropped"] == 6
    assert s["rows_read"] == s["rows_rejected"] + s["listings_kept"] + s["duplicate_rows_dropped"]


def test_every_distinct_sku_is_kept(result):
    skus = {r[col("sku_norm")] for r in result.web_rows}
    assert len(skus) == 113 == result.stats["distinct_market_products"]


def test_landing_pages_are_flagged_not_dropped(result):
    assert result.stats["landing_page_rows"] == 6


def test_market_product_key_is_brand_and_sku(result):
    for r in result.web_rows:
        assert r[col("market_product_key")] == f"{r[col('brand_name_norm')]}|{r[col('sku_norm')]}"


def test_centimetre_dimensions_converted(result):
    codes = Counter(i["issue_code"] for i in result.issues)
    assert codes["CM_CONVERTED_TO_MM"] == 3
    heights = [r[col("net_height_mm")] for r in result.web_rows if r[col("net_height_mm")] is not None]
    assert all(h >= 100 for h in heights)            # no fridge or washer is 18 mm tall


def test_price_parsing():
    assert parse_price("12,999.00") == Decimal("12999.00")
    assert parse_price("EGP 5,999") == Decimal("5999")
    assert parse_price("") is None
    assert parse_price("call us") is None


def test_spec_parsing_turns_flags_into_booleans():
    parsed = parse_specifications("Capacity: 12 Kg\nInverter:\nWi-Fi: No")
    js = specs_to_json(parsed)
    assert js.get("inverter") is True
    assert any(v is False for v in js.values())


def test_wrong_header_is_rejected(tmp_path):
    bad = tmp_path / "bad.csv"
    bad.write_text("a,b,c\n1,2,3\n", encoding="utf-8")
    with pytest.raises(CsvFormatError):
        read_scrape_file(bad, None, "Africa/Cairo")
