#!/usr/bin/env python3
"""
Midea Egypt - Refrigerators Scraper (Arabic Multi-Page Fixed)
============================================================
Scrapes all Midea Refrigerators across pages and dynamic loads.
"""

from __future__ import annotations

import argparse
import json
import logging
import re
import sys
import time
from pathlib import Path
from urllib.parse import urljoin, urlparse

import pandas as pd
from openpyxl import load_workbook
from openpyxl.styles import Alignment, Font, PatternFill
from openpyxl.utils import get_column_letter
from playwright.sync_api import TimeoutError as PWTimeout
from playwright.sync_api import sync_playwright

# --------------------------------------------------------------------------- #
# Configuration
# --------------------------------------------------------------------------- #
SITE_HOST = "www.midea.com"
START_URL = f"https://{SITE_HOST}/eg-ar/refrigerators"

BASE_DIR = Path(__file__).resolve().parent
OUTPUT_DIR = BASE_DIR / "output"
OUTPUT_FILE = OUTPUT_DIR / "midea_refrigerators_ar.xlsx"
LOG_FILE = OUTPUT_DIR / "scraper_midea_refrigerators_ar.log"

POLITE_DELAY_S = 0.5
NAV_ATTEMPTS = 3

NON_PRODUCT_SEGMENTS = {
    "support", "news", "privacy-policy", "terms-of-use", "shopping-cart",
    "about-us", "contact-us", "faq", "search", "login", "register", "cart", "checkout",
}

EXCEL_COLUMNS_BASE = [
    "اسم المنتج", "كود المنتج", "السعر (جنيه)", "القسم", "المواصفات الفنية",
    "العرض (مم)", "العمق (مم)", "الارتفاع (مم)",
]
EXCEL_COLUMNS_GROSS = ["العرض الكلي (مم)", "العمق الكلي (مم)", "الارتفاع الكلي (مم)"]
EXCEL_COLUMNS_TAIL = ["رابط المنتج", "رابط الصورة"]

log = logging.getLogger("midea_refrigerators_ar")

# --------------------------------------------------------------------------- #
# Helpers & Parsing
# --------------------------------------------------------------------------- #
_AR_DIGITS = str.maketrans("٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹", "01234567890123456789")
_CTRL_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f]")
_INVISIBLE_RE = re.compile(r"[\u200b\u200c\u200d\u200e\u200f\u202a-\u202e\ufeff]")

def normalize_digits(s: str) -> str:
    return s.translate(_AR_DIGITS).replace("٬", ",").replace("٫", ".")

def clean_text(value) -> str:
    if value is None:
        return ""
    s = str(value).replace("\xa0", " ")
    s = _INVISIBLE_RE.sub("", s)
    s = _CTRL_RE.sub("", s)
    return re.sub(r"\s+", " ", s).strip()

def parse_price(raw):
    if raw is None or isinstance(raw, bool):
        return None
    if isinstance(raw, (int, float)):
        return (int(raw) if float(raw).is_integer() else float(raw)) if raw > 0 else None
    s = normalize_digits(str(raw))
    m = re.search(r"\d[\d,\s]*(?:\.\d+)?", s)
    if not m:
        return None
    num = m.group(0).replace(",", "").replace(" ", "")
    try:
        v = float(num)
        return int(v) if v.is_integer() else v if v > 0 else None
    except ValueError:
        return None

def normalize_code(raw) -> str | None:
    s = clean_text(raw)
    if not s:
        return None
    s = re.sub(r"^[^:：]{0,40}[:：]\s*", "", s)
    s = re.sub(r"[‐‑‒–—−]", "-", s)
    s = re.sub(r"\s+", "", s).upper()
    return s or None

def url_key(url: str) -> str:
    p = urlparse(url)
    return f"{p.netloc.lower()}{p.path.rstrip('/')}"

def _num(v: float):
    return int(round(v)) if abs(v - round(v)) < 1e-6 else round(v, 1)

# --------------------------------------------------------------------------- #
# Dimensions Logic
# --------------------------------------------------------------------------- #
AXIS_PATTERN = {
    "W": r"width|العرض|عرض|(?<![A-Za-z])W(?![A-Za-z])",
    "D": r"depth|العمق|عمق|(?<![A-Za-z])D(?![A-Za-z])",
    "H": r"height|الارتفاع|ارتفاع|(?<![A-Za-z])H(?![A-Za-z])",
}
AXIS_RE = {k: re.compile(v, re.I) for k, v in AXIS_PATTERN.items()}
AXIS_WORD_RE = {
    "W": re.compile(r"width|العرض|عرض", re.I),
    "D": re.compile(r"depth|العمق|عمق", re.I),
    "H": re.compile(r"height|الارتفاع|ارتفاع", re.I),
}

DIM_KEY_RE = re.compile(r"dimension|الأبعاد|أبعاد|الابعاد|ابعاد|size|مقاس|قياس|W\s*[x×*]\s*D\s*[x×*]\s*H", re.I)
GROSS_RE = re.compile(r"gross|packed|packing|package|carton|shipping|إجمالي|اجمالي|الإجمالي|الاجمالي|مع العبوة|مع التغليف|بالعبوة|العبوة|التغليف|الكرتون|الكرتونة", re.I)
NET_RE = re.compile(r"\bnet\b|unit|product|صافي|الصافي|المنتج|الوحدة", re.I)

_NUM = r"(\d{2,5}(?:\.\d+)?)"
_SEP = r"\s*[x×X*✕✖]\s*"
TRIPLE_RE = re.compile(_NUM + _SEP + _NUM + _SEP + _NUM, re.I)
UNIT_CM_RE = re.compile(r"(?<![A-Za-z])cm(?![A-Za-z])|سم", re.I)

def parse_dimensions(pairs):
    found = {"net": None, "gross": None}
    assumed = False

    for key, value in pairs:
        if not DIM_KEY_RE.search(key): continue
        value = normalize_digits(value)
        factor = 10.0 if UNIT_CM_RE.search(f"{key} {value}") else 1.0
        key_cls = "gross" if GROSS_RE.search(key) else ("net" if NET_RE.search(key) else None)

        triples = list(TRIPLE_RE.finditer(value))
        if triples:
            for m in triples:
                pre = value[max(0, m.start() - 40): m.start()]
                cls = ("gross" if GROSS_RE.search(pre) else ("net" if NET_RE.search(pre) else None)) or key_cls or "net"
                if found[cls] is not None: continue
                nums = [float(m.group(i)) * factor for i in (1, 2, 3)]
                found[cls] = {"W": _num(nums[0]), "D": _num(nums[1]), "H": _num(nums[2])}

    out = {}
    if found["net"]:
        out.update({"العرض (مم)": found["net"]["W"], "العمق (مم)": found["net"]["D"], "الارتفاع (مم)": found["net"]["H"]})
    if found["gross"]:
        out.update({"العرض الكلي (مم)": found["gross"]["W"], "العمق الكلي (مم)": found["gross"]["D"], "الارتفاع الكلي (مم)": found["gross"]["H"]})
    return out, assumed

# --------------------------------------------------------------------------- #
# JavaScript Engine
# --------------------------------------------------------------------------- #
JS_DISMISS = r"""
() => {
  const want = /^(accept|accept all|agree|allow|ok|close|موافق|قبول|إغلاق|اغلاق|متابعة)$/i;
  document.querySelectorAll('[class*="cookie" i] button, [class*="consent" i] button, [class*="modal" i] button').forEach(b => {
    const t = (b.innerText || '').trim();
    if ((b.offsetWidth || b.offsetHeight) && want.test(t)) { try { b.click(); } catch (e) {} }
  });
}
"""

JS_EXTRACT = r"""
() => {
  const txt = e => ((e.innerText || e.textContent || '') + '').replace(/\s+/g, ' ').trim();
  const inChrome = e => !!e.closest('header, footer, nav');
  const meta = sel => { const m = document.querySelector(sel); return m ? (m.getAttribute('content') || '') : ''; };

  const h1El = document.querySelector('main h1') || document.querySelector('h1') || document.querySelector('[class*="product-title" i]');
  const raw = {
    h1: h1El ? txt(h1El) : '',
    title: document.title || '',
    ogTitle: meta('meta[property="og:title"]'),
    ogImage: meta('meta[property="og:image"]'),
    metaPrice: meta('meta[property="product:price:amount"]') || meta('meta[property="og:price:amount"]'),
    ld: [...document.querySelectorAll('script[type="application/ld+json"]')].map(s => s.textContent),
  };

  raw.priceTexts = [];
  document.querySelectorAll('[class*="price" i], [itemprop="price"]').forEach(e => {
    if (inChrome(e) || e.querySelector('[class*="price" i]')) return;
    const c = e.getAttribute('content');
    if (c) raw.priceTexts.push(c);
    const t = txt(e);
    if (t && t.length <= 40 && /[0-9٠-٩]/.test(t)) raw.priceTexts.push(t);
  });

  raw.codes = [];
  document.querySelectorAll('[class*="sku" i], [class*="model" i], [itemprop="sku"]').forEach(e => {
    if (inChrome(e) || e.querySelector('[class*="sku" i], [class*="model" i]')) return;
    const t = txt(e);
    if (t && t.length < 80) raw.codes.push(t);
  });

  raw.specPairs = [];
  document.querySelectorAll('tr').forEach(tr => {
    if (inChrome(tr)) return;
    const cells = [...tr.children].filter(c => /^(TD|TH)$/.test(c.tagName));
    if (cells.length === 2) raw.specPairs.push([txt(cells[0]), txt(cells[1])]);
  });
  document.querySelectorAll('dt').forEach(dt => {
    if (inChrome(dt)) return;
    const dd = dt.nextElementSibling;
    if (dd && dd.tagName === 'DD') raw.specPairs.push([txt(dt), txt(dd)]);
  });
  document.querySelectorAll('[class*="spec" i] li, [class*="param" i] li, [class*="attribute" i] li').forEach(el => {
    if (inChrome(el)) return;
    const kids = [...el.children].filter(c => txt(c));
    if (kids.length === 2) {
      raw.specPairs.push([txt(kids[0]), txt(kids[1])]);
    } else {
      const t = txt(el);
      const i = t.indexOf(':');
      if (i > 0 && t.length < 200) raw.specPairs.push([t.slice(0, i), t.slice(i + 1)]);
    }
  });

  raw.imgs = [];
  document.querySelectorAll('img').forEach(img => {
    if (inChrome(img)) return;
    let src = img.currentSrc || img.getAttribute('src') || img.getAttribute('data-src') || '';
    if (!src || src.startsWith('data:')) return;
    raw.imgs.push({
      src, w: img.naturalWidth || 0, h: img.naturalHeight || 0,
      gallery: !!img.closest('[class*="gallery" i], [class*="slider" i], [class*="carousel" i]'),
    });
  });
  return raw;
}
"""

# --------------------------------------------------------------------------- #
# Helper Functions for Extraction
# --------------------------------------------------------------------------- #
MODEL_KEY_RE = re.compile(r"^(model|product\s*code|sku|الموديل|موديل|رقم الموديل|كود)", re.I)
MODEL_IN_TEXT_RE = re.compile(r"\b[A-Z0-9]{2,8}-[A-Z0-9\-()/.]*[A-Z0-9)]", re.I)

def clean_pairs(raw_pairs):
    seen, out = set(), []
    for item in raw_pairs or []:
        if not item or len(item) != 2: continue
        k = clean_text(item[0]).rstrip(":：").strip()
        v = clean_text(item[1])
        if not k or not v or k == v or len(k) > 100 or len(v) > 600: continue
        if (k, v) in seen: continue
        seen.add((k, v))
        out.append((k, v))
    return out

def find_product_code(name, pairs, raw, ld):
    for k, v in pairs:
        if MODEL_KEY_RE.search(k) and len(v) <= 40:
            code = normalize_code(v)
            if code: return code
    for t in raw.get("codes") or []:
        if len(t) <= 60:
            code = normalize_code(t)
            if code and re.search(r"\d", code): return code
    for field in ("mpn", "sku"):
        v = ld.get(field)
        if v and re.search(r"[A-Za-z0-9]", str(v)): return normalize_code(v)
    for text in (name, raw.get("title"), raw.get("ogTitle")):
        for m in MODEL_IN_TEXT_RE.finditer(text or ""):
            if re.search(r"\d", m.group(0)): return normalize_code(m.group(0))
    return None

def find_price(raw, ld):
    candidates = []
    offers = ld.get("offers")
    if isinstance(offers, dict): offers = [offers]
    for o in offers or []:
        if isinstance(o, dict): candidates += [o.get("price"), o.get("lowPrice")]
    candidates.append(raw.get("metaPrice"))
    candidates += raw.get("priceTexts") or []
    for c in candidates:
        v = parse_price(c)
        if v: return v
    return None

def find_image(page_url, raw, ld):
    def ok(src):
        s = (src or "").lower()
        return bool(s) and not s.startswith("data:") and not re.search(r"logo|sprite|icon|\.svg(\?|$)", s)

    imgs = [i for i in (raw.get("imgs") or []) if ok(i.get("src"))]
    for i in imgs:
        if i.get("gallery") and (i.get("w", 0) >= 200 or i.get("w", 0) == 0):
            return urljoin(page_url, i["src"])
    img = ld.get("image")
    if isinstance(img, list): img = img[0] if img else None
    if isinstance(img, dict): img = img.get("url")
    if isinstance(img, str) and ok(img): return urljoin(page_url, img)
    if ok(raw.get("ogImage")): return urljoin(page_url, raw["ogImage"])
    return None

def build_record(url: str, raw: dict) -> dict:
    ld = {}
    for t in raw.get("ld") or []:
        try:
            d = json.loads(t)
            if isinstance(d, dict) and d.get("@type") == "Product":
                ld = d
                break
        except Exception: pass

    pairs = clean_pairs(raw.get("specPairs"))
    name = clean_text(raw.get("h1")) or clean_text(ld.get("name")) or clean_text(raw.get("ogTitle"))
    if not name:
        raise ValueError("Product name not found")

    dims, assumed = parse_dimensions(pairs)

    record = {
        "اسم المنتج": name,
        "كود المنتج": find_product_code(name, pairs, raw, ld),
        "السعر (جنيه)": find_price(raw, ld),
        "القسم": "الثلاجات",
        "المواصفات الفنية": "\n".join(f"{k}: {v}" for k, v in pairs) or None,
        "رابط المنتج": url,
        "رابط الصورة": find_image(url, raw, ld),
    }
    record.update(dims)
    return record

# --------------------------------------------------------------------------- #
# Core Scraper Logic
# --------------------------------------------------------------------------- #
def goto_with_retry(page, url: str, attempts: int = NAV_ATTEMPTS):
    for i in range(1, attempts + 1):
        try:
            resp = page.goto(url, wait_until="domcontentloaded", timeout=60_000)
            return resp
        except Exception as exc:
            if i == attempts:
                raise RuntimeError(f"Could not load {url}: {exc}") from exc
            time.sleep(2 * i)

def is_product_url(href: str) -> bool:
    if not href:
        return False
    href_lower = href.lower()
    # Check for Midea refrigerator product link patterns
    if "/refrigerators/" in href_lower or "/product" in href_lower or ".html" in href_lower:
        p = urlparse(href)
        path = p.path.rstrip("/")
        if path.endswith("/refrigerators") or path in ["/eg-ar/refrigerators"]:
            return False
        segs = [s for s in path.split("/") if s]
        if any(s in NON_PRODUCT_SEGMENTS for s in segs):
            return False
        return True
    return False

def extract_links_from_page(page) -> list[str]:
    links = page.evaluate("""() => {
        return Array.from(document.querySelectorAll('a[href]'))
            .map(a => a.href)
            .filter(href => href.startsWith('http'));
    }""")
    valid_links = []
    for link in links:
        if is_product_url(link):
            clean_link = link.split("#")[0]
            if clean_link not in valid_links:
                valid_links.append(clean_link)
    return valid_links

def collect_all_product_urls(page) -> list[str]:
    all_product_urls = set()
    
    # Check page 1 & page 2 via direct URLs if pagination parameter exists
    pages_to_check = [
        START_URL,
        f"{START_URL}?page=1",
        f"{START_URL}?page=2",
        f"{START_URL}?p=2",
        f"{START_URL}/page/2"
    ]

    for p_url in pages_to_check:
        print(f"  جاري فحص: {p_url}")
        try:
            goto_with_retry(page, p_url)
            page.wait_for_timeout(3000)
            
            # Dismiss popups
            try: page.evaluate(JS_DISMISS)
            except Exception: pass

            # Scroll down to trigger Lazy Loading and Pagination Rendering
            for _ in range(6):
                page.evaluate("window.scrollTo(0, document.body.scrollHeight)")
                page.wait_for_timeout(1000)
                
                # Try clicking "Load More" or "عرض المزيد" or "التالي"
                page.evaluate("""() => {
                    const btns = Array.from(document.querySelectorAll('button, a'));
                    const target = btns.find(b => /المزيد|التالي|more|next/i.test(b.innerText));
                    if (target) target.click();
                }""")

            found_links = extract_links_from_page(page)
            before_count = len(all_product_urls)
            all_product_urls.update(found_links)
            added = len(all_product_urls) - before_count
            print(f"    <- عثر على {added} منتج جديد.")
            
            # If page parameter fails or returns no new products, don't over-loop unnecessary URL attempts
            if added == 0 and p_url != START_URL:
                continue

        except Exception as e:
            log.warning("Failed on URL %s: %s", p_url, e)

    return list(all_product_urls)

def scrape_product(page, url: str) -> dict:
    goto_with_retry(page, url)
    page.wait_for_timeout(2500)
    try: page.evaluate(JS_DISMISS)
    except Exception: pass
    page.wait_for_timeout(1000)
    raw = page.evaluate(JS_EXTRACT)
    return build_record(url, raw)

# --------------------------------------------------------------------------- #
# Excel Output
# --------------------------------------------------------------------------- #
def save_excel(records: list[dict], path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    has_gross = any(r.get("العرض الكلي (مم)") is not None for r in records)
    columns = EXCEL_COLUMNS_BASE + (EXCEL_COLUMNS_GROSS if has_gross else []) + EXCEL_COLUMNS_TAIL

    df = pd.DataFrame(records, columns=columns).astype(object)
    df = df.where(df.notna(), None)
    df = df.drop_duplicates(subset=["رابط المنتج"], keep="first")

    df.to_excel(path, index=False, sheet_name="ثلاجات ميديا", engine="openpyxl")

    wb = load_workbook(path)
    ws = wb.active
    header_fill = PatternFill("solid", fgColor="004B87")
    for cell in ws[1]:
        cell.font = Font(bold=True, color="FFFFFF")
        cell.fill = header_fill
        cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
    ws.freeze_panes = "A2"
    ws.auto_filter.ref = ws.dimensions

    widths = {"اسم المنتج": 45, "كود المنتج": 24, "السعر (جنيه)": 14, "القسم": 20,
              "المواصفات الفنية": 70, "رابط المنتج": 55, "رابط الصورة": 55}
    for i, col in enumerate(columns, start=1):
        ws.column_dimensions[get_column_letter(i)].width = widths.get(col, 14)
        for row in range(2, ws.max_row + 1):
            c = ws.cell(row=row, column=i)
            c.alignment = Alignment(vertical="top", wrap_text=(col in ("المواصفات الفنية", "اسم المنتج")))
            if col == "السعر (جنيه)" and c.value is not None:
                c.number_format = "#,##0" if float(c.value).is_integer() else "#,##0.00"
            elif col.endswith("(مم)") and c.value is not None:
                c.number_format = "0.#" if not float(c.value).is_integer() else "0"
    wb.save(path)
    return len(df)

# --------------------------------------------------------------------------- #
# Main
# --------------------------------------------------------------------------- #
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--headed", action="store_true")
    ap.add_argument("--limit", type=int, default=0)
    args = ap.parse_args()

    records, failed = [], []

    with sync_playwright() as pw:
        # Launch Chromium with extra flags to bypass bot detections
        browser = pw.chromium.launch(
            headless=not args.headed,
            args=["--disable-blink-features=AutomationControlled"]
        )
        context = browser.new_context(
            locale="ar-EG",
            extra_http_headers={"Accept-Language": "ar-EG,ar;q=0.9,en;q=0.8"},
            viewport={"width": 1440, "height": 900},
            user_agent="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36"
        )

        print("بدء جلب جميع روابط منتجات الثلاجات...")
        page = context.new_page()
        all_urls = collect_all_product_urls(page)
        page.close()

        if args.limit > 0:
            all_urls = all_urls[:args.limit]

        total = len(all_urls)
        print(f"\nإجمالي عدد المنتجات التي تم التوصل إليها: {total}\n")

        for n, url in enumerate(all_urls, start=1):
            print(f"[{n}/{total}] جاري سحب المنتج... {url}")
            ppage = context.new_page()
            try:
                rec = scrape_product(ppage, url)
                records.append(rec)
                price = rec["السعر (جنيه)"] if rec["السعر (جنيه)"] is not None else "غير متوفر"
                print(f"        تم: {rec['اسم المنتج'][:50]} | الكود={rec['كود المنتج'] or 'غير متوفر'} | السعر={price}")
            except Exception as exc:
                failed.append((url, str(exc)))
                print(f"        فشل: {exc}")
            finally:
                ppage.close()
            time.sleep(POLITE_DELAY_S)

        context.close()
        browser.close()

    if records:
        saved = save_excel(records, OUTPUT_FILE)
        print("\n" + "=" * 60)
        print(f"تم حفظ البيانات بنجاح في الملف: {OUTPUT_FILE}")
        print(f"عدد الصفوف المكتوبة: {saved}")
    else:
        print("\nلم يتم العثور على أية منتجات.")

if __name__ == "__main__":
    main()