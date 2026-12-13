#!/usr/bin/env python3
"""
Midea Egypt - Dishwashers Scraper (English Version - Fixed for Dynamic JS)
========================================================================
Scrapes all Midea Dishwashers from /eg/dishwashers handling dynamic loading.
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
from playwright.sync_api import sync_playwright

# --------------------------------------------------------------------------- #
# Configuration
# --------------------------------------------------------------------------- #
SITE_HOST = "www.midea.com"
START_URL = f"https://{SITE_HOST}/eg/dishwashers"

BASE_DIR = Path(__file__).resolve().parent
OUTPUT_DIR = BASE_DIR / "output"
OUTPUT_FILE = OUTPUT_DIR / "midea_dishwashers_en.xlsx"

POLITE_DELAY_S = 1.0
NAV_ATTEMPTS = 3

EXCEL_COLUMNS_BASE = [
    "Product Name", "SKU / Model", "Price (EGP)", "Category", "Specifications",
    "Width (mm)", "Depth (mm)", "Height (mm)",
]
EXCEL_COLUMNS_GROSS = ["Gross Width (mm)", "Gross Depth (mm)", "Gross Height (mm)"]
EXCEL_COLUMNS_TAIL = ["Product URL", "Image URL"]

log = logging.getLogger("midea_dishwashers_en")

# --------------------------------------------------------------------------- #
# Helpers & Cleaners
# --------------------------------------------------------------------------- #
_CTRL_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f]")
_INVISIBLE_RE = re.compile(r"[\u200b\u200c\u200d\u200e\u200f\u202a-\u202e\ufeff]")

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
    s = clean_text(str(raw))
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

def _num(v: float):
    return int(round(v)) if abs(v - round(v)) < 1e-6 else round(v, 1)

# --------------------------------------------------------------------------- #
# Dimensions Logic
# --------------------------------------------------------------------------- #
DIM_KEY_RE = re.compile(r"dimension|size|W\s*[x×*]\s*D\s*[x×*]\s*H", re.I)
GROSS_RE = re.compile(r"gross|packed|packing|package|carton|shipping", re.I)
NET_RE = re.compile(r"\bnet\b|unit|product", re.I)

_NUM = r"(\d{2,5}(?:\.\d+)?)"
_SEP = r"\s*[x×X*✕✖]\s*"
TRIPLE_RE = re.compile(_NUM + _SEP + _NUM + _SEP + _NUM, re.I)
UNIT_CM_RE = re.compile(r"(?<![A-Za-z])cm(?![A-Za-z])", re.I)

def parse_dimensions(pairs):
    found = {"net": None, "gross": None}
    for key, value in pairs:
        if not DIM_KEY_RE.search(key): continue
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
        out.update({"Width (mm)": found["net"]["W"], "Depth (mm)": found["net"]["D"], "Height (mm)": found["net"]["H"]})
    if found["gross"]:
        out.update({"Gross Width (mm)": found["gross"]["W"], "Gross Depth (mm)": found["gross"]["D"], "Gross Height (mm)": found["gross"]["H"]})
    return out

# --------------------------------------------------------------------------- #
# JS Extraction Script
# --------------------------------------------------------------------------- #
JS_EXTRACT = r"""
() => {
  const txt = e => ((e.innerText || e.textContent || '') + '').replace(/\s+/g, ' ').trim();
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
    const t = txt(e);
    if (t && t.length <= 40 && /[0-9]/.test(t)) raw.priceTexts.push(t);
  });

  raw.codes = [];
  document.querySelectorAll('[class*="sku" i], [class*="model" i], [itemprop="sku"]').forEach(e => {
    const t = txt(e);
    if (t && t.length < 80) raw.codes.push(t);
  });

  raw.specPairs = [];
  document.querySelectorAll('tr, dl, [class*="spec" i] li, [class*="parameter" i] div').forEach(el => {
    const kids = [...el.children];
    if (kids.length === 2) {
      raw.specPairs.push([txt(kids[0]), txt(kids[1])]);
    }
  });

  raw.imgs = [];
  document.querySelectorAll('img').forEach(img => {
    let src = img.currentSrc || img.getAttribute('src') || img.getAttribute('data-src') || '';
    if (src && !src.startsWith('data:')) {
      raw.imgs.push({ src, w: img.naturalWidth || 0, gallery: !!img.closest('[class*="gallery" i], [class*="slider" i]') });
    }
  });

  return raw;
}
"""

def build_record(url: str, raw: dict) -> dict:
    ld = {}
    for t in raw.get("ld") or []:
        try:
            d = json.loads(t)
            if isinstance(d, dict) and d.get("@type") == "Product":
                ld = d
                break
        except Exception: pass

    pairs = raw.get("specPairs", [])
    name = clean_text(raw.get("h1")) or clean_text(ld.get("name")) or clean_text(raw.get("ogTitle"))
    if not name:
        raise ValueError("Product Name missing")

    dims = parse_dimensions(pairs)

    return {
        "Product Name": name,
        "SKU / Model": normalize_code(ld.get("sku") or (raw.get("codes")[0] if raw.get("codes") else "")),
        "Price (EGP)": parse_price(ld.get("offers", {}).get("price") if isinstance(ld.get("offers"), dict) else raw.get("metaPrice")),
        "Category": "Dishwashers",
        "Specifications": "\n".join(f"{k}: {v}" for k, v in pairs) or None,
        "Width (mm)": dims.get("Width (mm)"),
        "Depth (mm)": dims.get("Depth (mm)"),
        "Height (mm)": dims.get("Height (mm)"),
        "Product URL": url,
        "Image URL": raw.get("ogImage") or (raw.get("imgs")[0]["src"] if raw.get("imgs") else None)
    }

# --------------------------------------------------------------------------- #
# Enhanced Link Collector
# --------------------------------------------------------------------------- #
def collect_product_urls(page) -> list[str]:
    print(f"Opening Listing Page: {START_URL}")
    page.goto(START_URL, wait_until="networkidle", timeout=60000)
    
    # Wait for potential rendering
    page.wait_for_timeout(4000)

    # Click cookies accept if exists
    try:
        page.locator("button:has-text('Accept'), button:has-text('OK'), button:has-text('Agree')").first.click(timeout=3000)
    except Exception:
        pass

    # Auto Scroll to trigger Lazy Load & Fetching API
    last_height = page.evaluate("document.body.scrollHeight")
    for _ in range(10):
        page.evaluate("window.scrollTo(0, document.body.scrollHeight);")
        page.wait_for_timeout(1500)
        # Try clicking 'Load More' if button exists
        try:
            load_more = page.locator("text=/load more|view more|show more/i").first
            if load_more.is_visible():
                load_more.click()
                page.wait_for_timeout(2000)
        except Exception:
            pass

        new_height = page.evaluate("document.body.scrollHeight")
        if new_height == last_height:
            break
        last_height = new_height

    # Extract all links that lead to dishwashers product pages
    hrefs = page.evaluate("""() => {
        return Array.from(document.querySelectorAll('a[href]'))
            .map(a => a.href)
            .filter(href => href.includes('/dishwashers/') || href.includes('/product/'));
    }""")

    valid_urls = []
    for href in set(hrefs):
        clean_url = href.split("#")[0].split("?")[0]
        # Ignore main category page link
        if clean_url.rstrip("/") != START_URL.rstrip("/"):
            valid_urls.append(clean_url)

    return list(set(valid_urls))

# --------------------------------------------------------------------------- #
# Main Execution
# --------------------------------------------------------------------------- #
def main():
    records = []
    with sync_playwright() as pw:
        browser = pw.chromium.launch(
            headless=True,
            args=["--disable-blink-features=AutomationControlled", "--no-sandbox"]
        )
        context = browser.new_context(
            locale="en-US",
            viewport={"width": 1920, "height": 1080},
            user_agent="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        )
        
        page = context.new_page()
        urls = collect_product_urls(page)
        page.close()

        print(f"Found {len(urls)} product link(s).")

        for idx, url in enumerate(urls, 1):
            print(f"[{idx}/{len(urls)}] Scraping: {url}")
            p_page = context.new_page()
            try:
                p_page.goto(url, wait_until="domcontentloaded", timeout=45000)
                p_page.wait_for_timeout(2000)
                raw_data = p_page.evaluate(JS_EXTRACT)
                rec = build_record(url, raw_data)
                records.append(rec)
                print(f" -> Success: {rec['Product Name']}")
            except Exception as e:
                print(f" -> Failed ({url}): {e}")
            finally:
                p_page.close()
            time.sleep(POLITE_DELAY_S)

        browser.close()

    # Save Results
    if records:
        OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
        df = pd.DataFrame(records)
        df.to_excel(OUTPUT_FILE, index=False)
        print(f"\nSaved {len(records)} products to {OUTPUT_FILE}")
    else:
        print("\nNo products were extracted. Please check if the site blocks headless browser access.")

if __name__ == "__main__":
    main()