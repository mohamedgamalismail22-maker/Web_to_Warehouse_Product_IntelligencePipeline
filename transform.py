"""
transform.py - cleans the raw CSV rows and prepares the integration tables.

Input : stg.web_product_raw (current file), stg.brand, stg.product
Output: int.web_product       one row per feed and SKU (every SKU is kept)
        int.web_product_spec  one row per specification line of the kept rows
        int.web_source        one row per scrape feed
        int.erp_product_key   ERP SKUs normalised with the same rules (sku_rules)
        int.scrape_file       statistics updated
        etl.dq_issue          one row per problem found in the CSV

Nothing is dropped silently: rows without a SKU are rejected with an issue,
duplicate rows are collapsed into one listing that keeps all their row numbers.
"""
from __future__ import annotations

import json
import logging
import re
from collections import Counter, defaultdict
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from urllib.parse import quote, urlsplit, urlunsplit

import pandas as pd
from sqlalchemy import Engine, text

from db import copy_rows
from sku_rules import clean_text, compact_sku, normalize_brand, normalize_sku, variant_family
from spec_parser import extract_attributes, parse_specifications, specs_to_json

log = logging.getLogger("appliance_dw.transform")

# Known scrape sites. Unknown domains still load (site_type UNKNOWN).
SITE_CATALOG = {
    "midea.com": {"site_name": "Midea Egypt", "site_type": "MANUFACTURER", "default_brand": "MIDEA"},
    "toshiba-lifestyle.com": {"site_name": "Toshiba Lifestyle Egypt", "site_type": "MANUFACTURER",
                              "default_brand": "TOSHIBA"},
    "elarabygroup.com": {"site_name": "Elaraby Group", "site_type": "MANUFACTURER", "default_brand": "SHARP"},
}
FALLBACK_BRANDS = {"MIDEA", "TOSHIBA", "SHARP", "TORNADO"}
_LOCALE_SEGMENT = re.compile(r"^[a-z]{2}(-[a-z]{2})?$")
_SEO_WORDS = re.compile(r"\b(buy|price|prices|shop|shope|best|online)\b")

WEB_PRODUCT_COLUMNS = [
    "file_sha256", "feed_code", "sku_norm", "sku_raw", "sku_compact", "variant_family", "brand_name_norm",
    "brand_source", "market_product_key", "web_title", "title_quality", "web_display_name", "web_category",
    "category_map_key", "site_domain", "product_url", "image_url", "is_listing_page", "sku_url_match", "price",
    "color", "country_of_origin", "warranty_years", "capacity_value", "capacity_unit", "is_inverter",
    "net_width_mm", "net_depth_mm", "net_height_mm", "gross_width_mm", "gross_depth_mm", "gross_height_mm",
    "net_weight_kg", "gross_weight_kg", "package_volume_m3", "dimension_quality", "specs_jsonb",
    "spec_completeness_pct", "dq_flags", "source_row_numbers", "raw_row_count", "dropped_row_numbers",
    "dedupe_reason", "etl_batch_id",
]
SPEC_COLUMNS = ["file_sha256", "feed_code", "sku_norm", "spec_seq", "spec_key_raw", "spec_key_std",
                "spec_value_raw", "value_num", "value_unit", "is_flag", "etl_batch_id"]
DIM_FIELDS = {"width_mm": "net_width_mm", "depth_mm": "net_depth_mm", "height_mm": "net_height_mm",
              "gross_width_mm": "gross_width_mm", "gross_depth_mm": "gross_depth_mm",
              "gross_height_mm": "gross_height_mm"}


# ----------------------------------------------------------- small helpers ---
def site_domain(url: str) -> str | None:
    host = urlsplit(url).hostname if url else None
    if not host:
        return None
    host = host.lower()
    return host[4:] if host.startswith("www.") else host


def safe_url(url: str) -> str | None:
    """Percent-encode non-ASCII characters so the URL can be used anywhere."""
    if not url:
        return None
    parts = urlsplit(url)
    path = quote(parts.path, safe="/%:@!$&'()*+,;=-._~")
    query = quote(parts.query, safe="=&%:/?-._~+")
    return urlunsplit((parts.scheme, parts.netloc, path, query, parts.fragment))


def url_category_path(url: str, is_listing_page: bool) -> str | None:
    """Category folders of the URL: locale folder and product slug removed."""
    if not url:
        return None
    segments = [s for s in urlsplit(url).path.split("/") if s]
    if segments and _LOCALE_SEGMENT.match(segments[0].lower()):
        segments = segments[1:]
    if not is_listing_page:
        segments = segments[:-1]
    path = "/".join(s.lower() for s in segments)
    return path or None


def category_key(domain: str | None, url_path: str | None, feed_code: str, web_category: str | None) -> str:
    """Key into int.web_category_map. Same format as load_staging.category_map_key()."""
    if domain and url_path:
        return f"URL:{domain}/{url_path}"
    return f"FEED:{feed_code}|{(web_category or '').lower()}"


def title_quality(title: str, is_listing_page: bool) -> str:
    low = title.lower()
    if is_listing_page:
        return "LISTING_PAGE"
    if not title:
        return "EMPTY"
    if "corporation" in low:
        return "COMPANY_NAME"
    if "|" in title or _SEO_WORDS.search(low) or low.endswith(" egypt"):
        return "SEO_TITLE"
    if len(title.split()) <= 2:
        return "GENERIC"
    return "GOOD"


_CURRENCY_LABEL = re.compile(r"^(?:EGP|L\.?E\.?|E£)\s*|\s*(?:EGP|L\.?E\.?|E£)$", re.I)


def parse_price(raw: str) -> Decimal | None:
    """Consumer price in EGP. Accepts '12999.0', '12,999.00' and an optional EGP / LE / E£ label."""
    s = _CURRENCY_LABEL.sub("", clean_text(raw)).replace(",", "").strip()
    if not s:
        return None
    try:
        value = Decimal(s)
    except InvalidOperation:
        return None
    if value <= 0:
        return None
    return value.quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)


def humanize(segment: str | None) -> str | None:
    if not segment:
        return None
    return " ".join(w.capitalize() for w in re.split(r"[-_ ]+", segment) if w)


def _fmt_number(d: Decimal | None) -> str:
    if d is None:
        return ""
    return format(d.normalize(), "f")


def build_display_name(title: str, quality: str, brand: str, category_label: str | None, attrs: dict,
                       sku: str) -> str:
    if quality == "GOOD":
        name = title.rstrip(" -")
    else:
        capacity = ""
        if attrs.get("capacity_value") is not None:
            capacity = f"{_fmt_number(attrs['capacity_value'])} {attrs.get('capacity_unit') or ''}".strip()
        parts = [brand.title(), category_label or "Product", capacity, attrs.get("color") or "", sku]
        name = " ".join(p for p in parts if p)
    return name[:255]


@dataclass
class TransformResult:
    web_rows: list[tuple]
    spec_rows: list[tuple]
    source_rows: list[tuple]
    issues: list[dict]
    stats: dict


# --------------------------------------------------------------- the work ---
def transform_rows(raw: pd.DataFrame, erp_brands: set[str], batch_id: int) -> TransformResult:
    issues: list[dict] = []
    known_brands = sorted({b for b in erp_brands if b} | FALLBACK_BRANDS
                          | {c["default_brand"] for c in SITE_CATALOG.values()}, key=len, reverse=True)
    raw = raw.fillna("")
    urls = [clean_text(u).rstrip("/") for u in raw["product_url"]]
    url_set = [u for u in urls if u]

    prepared = []
    rejected = 0
    for idx, r in enumerate(raw.itertuples(index=False)):
        row_no = int(r.source_row_number)
        sku_raw = clean_text(r.sku)
        sku_norm = normalize_sku(sku_raw)
        feed = clean_text(r.source_company).lower()
        if not sku_norm or not feed:
            rejected += 1
            issues.append({"source": "CSV", "entity": "web_product_raw", "entity_key": f"row {row_no}",
                           "issue_code": "MISSING_SKU_OR_FEED", "severity": "ERROR",
                           "details": f"sku={sku_raw!r} source_company={feed!r}; row not loaded"})
            continue
        url = urls[idx]
        is_listing = bool(url) and any(other.startswith(url + "/") for other in url_set)
        domain = site_domain(url)
        title = clean_text(r.product_name)
        web_category = clean_text(r.category) or None
        compact = compact_sku(sku_norm)
        sku_in_url = bool(compact) and compact.lower() in re.sub(r"[^a-z0-9]", "", url.lower())

        site = SITE_CATALOG.get(domain or "", {})
        feed_brand = site.get("default_brand") or next(
            (t.upper() for t in feed.split("_") if t.upper() in known_brands), feed.split("_")[0].upper())
        title_upper = normalize_brand(title)
        title_brand = next((b for b in known_brands if title_upper == b or title_upper.startswith(b + " ")), None)
        brand, brand_source = (title_brand, "TITLE") if title_brand else (normalize_brand(feed_brand), "FEED")

        parsed = parse_specifications(r.specifications)
        url_path = url_category_path(url, is_listing)
        category_text = " ".join(filter(None, [web_category, url_path, title]))
        csv_dims = {DIM_FIELDS[k]: getattr(r, k) for k in DIM_FIELDS}
        attrs = extract_attributes(parsed, title, url, sku_norm, category_text, csv_dims)
        flags: set[str] = set(attrs.pop("flags"))

        price = parse_price(r.price)
        if price is None:
            flags.add("PRICE_INVALID")
        quality = title_quality(title, is_listing)
        if quality != "GOOD":
            flags.add(f"TITLE_{quality}")
        if is_listing:
            flags.add("LISTING_PAGE")
        if not sku_in_url:
            flags.add("SKU_NOT_IN_URL")
        if not parsed.lines:
            flags.add("NO_SPECIFICATIONS")
        image = safe_url(clean_text(r.image_url))
        if image and image != clean_text(r.image_url):
            flags.add("IMAGE_URL_ENCODED")

        category_label = humanize(url_path.split("/")[-1]) if url_path else web_category
        filled = sum(1 for v in [*csv_dims.values(), r.specifications, r.image_url] if clean_text(v))
        prepared.append({
            "row_no": row_no, "feed": feed, "sku_norm": sku_norm, "sku_raw": sku_raw[:200], "compact": compact,
            "family": variant_family(sku_norm), "brand": brand, "brand_source": brand_source,
            "title": title or None, "quality": quality,
            "display": build_display_name(title, quality, brand, category_label, attrs, sku_norm),
            "web_category": web_category, "map_key": category_key(domain, url_path, feed, web_category),
            "domain": domain, "url": safe_url(url), "image": image, "is_listing": is_listing,
            "sku_in_url": sku_in_url, "price": price, "attrs": attrs, "flags": flags, "parsed": parsed,
            "has_specs": bool(parsed.lines), "filled": filled, "site": site, "feed_brand": feed_brand,
        })

    # ---- duplicates: one listing per feed and SKU, best row wins ---------
    groups: dict[tuple[str, str], list[dict]] = defaultdict(list)
    for p in prepared:
        groups[(p["feed"], p["sku_norm"])].append(p)
    image_owners: dict[str, set[str]] = defaultdict(set)
    for p in prepared:
        if p["image"]:
            image_owners[p["image"]].add(p["sku_norm"])

    web_rows, spec_rows = [], []
    duplicates_dropped = 0
    for (feed, sku), rows in groups.items():
        rows.sort(key=lambda p: (p["is_listing"], not p["sku_in_url"], not p["has_specs"], -p["filled"], p["row_no"]))
        keep, dropped = rows[0], rows[1:]
        duplicates_dropped += len(dropped)
        flags = set(keep["flags"])
        reason = None
        if dropped:
            prices = {p["price"] for p in rows if p["price"] is not None}
            if len(prices) > 1:
                flags.add("PRICE_CONFLICT")
                issues.append({"source": "CSV", "entity": "web_product", "entity_key": f"{feed} / {sku}",
                               "issue_code": "PRICE_CONFLICT", "severity": "WARN",
                               "details": f"prices {sorted(str(x) for x in prices)}; kept {keep['price']}"})
            why = []
            if not keep["is_listing"]:
                why.append("product page")
            if keep["sku_in_url"]:
                why.append("SKU in URL")
            if keep["has_specs"]:
                why.append("has specifications")
            reason = (f"kept row {keep['row_no']} of rows {sorted(p['row_no'] for p in rows)}: "
                      f"{', '.join(why) or 'first row'}")
            issues.append({"source": "CSV", "entity": "web_product", "entity_key": f"{feed} / {sku}",
                           "issue_code": "DUPLICATE_SKU_ROWS", "severity": "INFO", "details": reason})
        if keep["image"] and len(image_owners[keep["image"]]) > 1:
            flags.add("SHARED_IMAGE")
        a = keep["attrs"]
        for code in sorted(f for f in flags if f in {"CM_CONVERTED_TO_MM", "VALUE_UNDER_WRONG_KEY",
                                                      "NET_WEIGHT_ABOVE_GROSS", "GROSS_DIMENSION_BELOW_NET",
                                                      "WIDTH_ABOVE_HEIGHT", "TITLE_SPEC_CONFLICT",
                                                      "SKU_COLOR_CONFLICT", "PRICE_INVALID"}):
            issues.append({"source": "CSV", "entity": "web_product", "entity_key": f"{feed} / {sku}",
                           "issue_code": code, "severity": "WARN" if code != "CM_CONVERTED_TO_MM" else "INFO",
                           "details": f"row {keep['row_no']}"})
        web_rows.append((
            None, feed, sku, keep["sku_raw"], keep["compact"], keep["family"], keep["brand"],
            keep["brand_source"], f"{keep['brand']}|{sku}", keep["title"], keep["quality"], keep["display"],
            keep["web_category"], keep["map_key"], keep["domain"], keep["url"], keep["image"], keep["is_listing"],
            keep["sku_in_url"], keep["price"], a["color"], a["country_of_origin"], a["warranty_years"],
            a["capacity_value"], a["capacity_unit"], a["is_inverter"], a["net_width_mm"], a["net_depth_mm"],
            a["net_height_mm"], a["gross_width_mm"], a["gross_depth_mm"], a["gross_height_mm"],
            a["net_weight_kg"], a["gross_weight_kg"], a["package_volume_m3"], a["dimension_quality"],
            json.dumps(specs_to_json(keep["parsed"]), ensure_ascii=False, sort_keys=True) if keep["has_specs"] else None,
            a["spec_completeness_pct"], sorted(flags), sorted(p["row_no"] for p in rows), len(rows),
            sorted(p["row_no"] for p in dropped), reason, batch_id,
        ))
        for line in keep["parsed"].lines:
            spec_rows.append((None, feed, sku, line.seq, line.key_raw, line.key_std, line.value_raw,
                              line.value_num, line.value_unit, line.is_flag, batch_id))

    # ---- feeds -----------------------------------------------------------
    feed_counts = Counter(p["feed"] for p in prepared)
    source_rows = []
    for feed in sorted(feed_counts):
        domains = Counter(p["domain"] for p in prepared if p["feed"] == feed and p["domain"])
        domain = domains.most_common(1)[0][0] if domains else None
        site = SITE_CATALOG.get(domain or "", {})
        feed_brand = next(p["feed_brand"] for p in prepared if p["feed"] == feed)
        source_rows.append((
            feed, domain, site.get("site_name") or domain or feed, site.get("site_type", "UNKNOWN"),
            normalize_brand(site.get("default_brand") or feed_brand), "EG",
            "en" if re.search(r"_en(_|$)", feed) else None, batch_id,
        ))

    stats = {
        "rows_read": len(raw), "rows_rejected": rejected, "listings_kept": len(web_rows),
        "duplicate_rows_dropped": duplicates_dropped,
        "landing_page_rows": sum(1 for p in prepared if p["is_listing"]),
        "feeds_present": sorted(feed_counts), "feed_row_counts": dict(sorted(feed_counts.items())),
        "distinct_market_products": len({(r[6], r[2]) for r in web_rows}),
    }
    return TransformResult(web_rows, spec_rows, source_rows, issues, stats)


def run_transform(pg: Engine, batch_id: int) -> tuple[dict, list[dict]]:
    """Read staging, transform, write int.* in one transaction."""
    with pg.connect() as conn:
        raw = pd.read_sql(text("SELECT * FROM stg.web_product_raw ORDER BY source_row_number"), conn)
        sha_rows = conn.execute(text("SELECT file_sha256 FROM int.scrape_file")).scalars().all()
        erp_brands = {normalize_brand(b) for b in
                      conn.execute(text("SELECT brand_name FROM stg.brand")).scalars().all()}
        erp_products = conn.execute(text("SELECT product_id, manufacturer_sku FROM stg.product")).all()
    if len(sha_rows) != 1:
        raise RuntimeError("int.scrape_file must hold exactly one file; run the extract step first")
    sha = sha_rows[0]
    if raw.empty:
        raise RuntimeError("stg.web_product_raw is empty; run the extract step first")

    result = transform_rows(raw, erp_brands, batch_id)
    web_rows = [(sha, *r[1:]) for r in result.web_rows]
    spec_rows = [(sha, *r[1:]) for r in result.spec_rows]

    erp_rows, erp_issues = [], []
    for product_id, sku in erp_products:
        norm = normalize_sku(sku)
        if not norm:
            erp_issues.append({"source": "ERP", "entity": "product", "entity_key": str(product_id),
                               "issue_code": "EMPTY_MANUFACTURER_SKU", "severity": "WARN",
                               "details": "product cannot be matched to the web catalog"})
        erp_rows.append((product_id, sku, norm, compact_sku(norm), variant_family(norm), batch_id))

    s = result.stats
    with pg.begin() as conn:
        for table in ("int.web_product", "int.web_product_spec", "int.web_source", "int.erp_product_key"):
            conn.execute(text(f"TRUNCATE TABLE {table}"))
        copy_rows(conn, "int.web_product", WEB_PRODUCT_COLUMNS, web_rows)
        copy_rows(conn, "int.web_product_spec", SPEC_COLUMNS, spec_rows)
        copy_rows(conn, "int.web_source", ["feed_code", "site_domain", "site_name", "site_type", "default_brand",
                                           "country_code", "language_code", "etl_batch_id"], result.source_rows)
        copy_rows(conn, "int.erp_product_key", ["product_id", "manufacturer_sku", "sku_norm", "sku_compact",
                                                "variant_family", "etl_batch_id"], erp_rows)
        conn.execute(text(
            "UPDATE int.scrape_file SET rows_rejected = :rej, listings_kept = :kept, "
            "duplicate_rows_dropped = :dup, landing_page_rows = :land, feeds_present = :feeds, "
            "feed_row_counts = CAST(:counts AS jsonb), etl_batch_id = :b WHERE file_sha256 = :sha"),
            {"rej": s["rows_rejected"], "kept": s["listings_kept"], "dup": s["duplicate_rows_dropped"],
             "land": s["landing_page_rows"], "feeds": s["feeds_present"],
             "counts": json.dumps(s["feed_row_counts"]), "b": batch_id, "sha": sha})
    stats = {**{k: v for k, v in s.items() if k not in ("feeds_present", "feed_row_counts")},
             "spec_lines": len(spec_rows), "erp_product_keys": len(erp_rows), "rows_affected": len(web_rows)}
    return stats, result.issues + erp_issues


def csv_quality_results(stats: dict, issues: list[dict]) -> list[dict]:
    """Aggregated CSV checks for etl.dq_result."""
    codes = Counter(i["issue_code"] for i in issues if i["source"] == "CSV")
    listings = stats["listings_kept"]
    results = [
        {"check_name": "csv_rows_have_sku_and_feed", "severity": "ERROR",
         "passed": stats["rows_rejected"] == 0, "failed_count": stats["rows_rejected"],
         "total_count": stats["rows_read"], "details": "rows without SKU or source_company are not loaded"},
        {"check_name": "csv_every_row_accounted_for", "severity": "ERROR",
         "passed": stats["rows_read"] == stats["rows_rejected"] + listings + stats["duplicate_rows_dropped"],
         "failed_count": None, "total_count": stats["rows_read"],
         "details": f"kept {listings} + duplicates {stats['duplicate_rows_dropped']} + rejected {stats['rows_rejected']}"},
    ]
    for code, sev in (("PRICE_INVALID", "WARN"), ("PRICE_CONFLICT", "WARN"), ("DUPLICATE_SKU_ROWS", "INFO"),
                      ("CM_CONVERTED_TO_MM", "INFO"), ("VALUE_UNDER_WRONG_KEY", "WARN"),
                      ("GROSS_DIMENSION_BELOW_NET", "WARN"), ("WIDTH_ABOVE_HEIGHT", "WARN"),
                      ("NET_WEIGHT_ABOVE_GROSS", "WARN"), ("TITLE_SPEC_CONFLICT", "WARN"),
                      ("SKU_COLOR_CONFLICT", "WARN")):
        results.append({"check_name": f"csv_{code.lower()}", "severity": sev, "passed": codes.get(code, 0) == 0,
                        "failed_count": codes.get(code, 0), "total_count": listings,
                        "details": "see etl.dq_issue for the listings"})
    return results
