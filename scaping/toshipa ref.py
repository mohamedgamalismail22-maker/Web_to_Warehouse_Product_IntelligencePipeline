#!/usr/bin/env python3
"""
Toshiba Lifestyle Egypt - refrigerator scraper
==============================================

Site analysis
-------------
The listing URLs (https://www.toshiba-lifestyle.com/eg/all-refrigerators?page=N)
return a page shell whose product cards are NOT present in the initial HTML.
The site is an AEM front end backed by Shopify (see the page's `meta-home.properties`),
and the product list / price / specs are injected by JavaScript. A plain
requests + BeautifulSoup approach therefore cannot see the products, so this
project drives a real browser with Playwright.

Run it once:

    python scraper.py

Useful flags:
    --headed   show the browser window
    --debug    save screenshots + rendered HTML of every page to output/debug/
    --limit N  only scrape the first N products (quick test)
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
SITE_HOST = "www.toshiba-lifestyle.com"
# الرابط الإنجليزي لمصر بيحتوي على eg-en
LISTING_URLS = [
    f"https://{SITE_HOST}/eg-en/all-refrigerators?page={n}" for n in (1, 2, 3)
]

BASE_DIR = Path(__file__).resolve().parent
OUTPUT_DIR = BASE_DIR / "output"
OUTPUT_FILE = OUTPUT_DIR / "toshiba_refrigerators-en.xlsx"
LOG_FILE = OUTPUT_DIR / "scraper.log"
DEBUG_DIR = OUTPUT_DIR / "debug"

NAV_TIMEOUT_MS = 45_000
ELEMENT_TIMEOUT_MS = 25_000
NETWORK_IDLE_TIMEOUT_MS = 10_000
MAX_SCROLL_ROUNDS = 15
POLITE_DELAY_S = 0.4          # small pause between product pages
NAV_ATTEMPTS = 3

# CSS selectors that (in order of preference) match product-card links on the
# listing page. The first selector that returns anything wins. If none match,
# a generic heuristic (links with images outside header/footer/nav) is used.
CARD_LINK_SELECTORS = [
    '[class*="product-card" i] a[href]',
    '[class*="productcard" i] a[href]',
    '[class*="product-item" i] a[href]',
    '[class*="product-list" i] a[href]',
    '[class*="plp" i] [class*="product" i] a[href]',
    '[data-product-id] a[href]',
    '[data-sku] a[href]',
]

NON_PRODUCT_SEGMENTS = {
    "support", "news", "privacy-policy", "terms-of-use", "shopping-cart",
    "our-heritage", "design-philosophy", "sustainability", "japandi-style",
    "contact-us", "faq", "search", "login", "register", "cart", "checkout",
}

EXCEL_COLUMNS_BASE = [
    "Product Name", "Product Code", "Price EGP", "Category", "Specifications",
    "Width (mm)", "Depth (mm)", "Height (mm)",
]
EXCEL_COLUMNS_GROSS = ["Gross Width (mm)", "Gross Depth (mm)", "Gross Height (mm)"]
EXCEL_COLUMNS_TAIL = ["Product URL", "Image URL"]

log = logging.getLogger("toshiba")


# --------------------------------------------------------------------------- #
# Text / number helpers
# --------------------------------------------------------------------------- #
_AR_DIGITS = str.maketrans("٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹", "01234567890123456789")
_CTRL_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f]")
_INVISIBLE_RE = re.compile(r"[\u200b\u200c\u200d\u200e\u200f\u202a-\u202e\ufeff]")


def normalize_digits(s: str) -> str:
    """Convert Arabic-Indic digits/separators to ASCII."""
    return s.translate(_AR_DIGITS).replace("٬", ",").replace("٫", ".")


def clean_text(value) -> str:
    """Collapse whitespace, strip invisible/control characters."""
    if value is None:
        return ""
    s = str(value).replace("\xa0", " ")
    s = _INVISIBLE_RE.sub("", s)
    s = _CTRL_RE.sub("", s)
    return re.sub(r"\s+", " ", s).strip()


def parse_price(raw):
    """Return a numeric price (int/float) or None. Removes currency symbols."""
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
    except ValueError:
        return None
    if v <= 0:
        return None
    return int(v) if v.is_integer() else v


def normalize_code(raw) -> str | None:
    """'Model: gr-rf610we-pma (06)' -> 'GR-RF610WE-PMA(06)'."""
    s = clean_text(raw)
    if not s:
        return None
    s = re.sub(r"^[^:：]{0,40}[:：]\s*", "", s)           # drop "Model:" style prefix
    s = re.sub(r"[‐‑‒–—−]", "-", s)                       # unify dash characters
    s = re.sub(r"\s+", "", s).upper()
    return s or None


def url_key(url: str) -> str:
    """Key used to detect duplicate URLs (host + path, no query/fragment/slash)."""
    p = urlparse(url)
    return f"{p.netloc.lower()}{p.path.rstrip('/')}"


def _num(v: float):
    return int(round(v)) if abs(v - round(v)) < 1e-6 else round(v, 1)


# --------------------------------------------------------------------------- #
# Dimension parsing
# --------------------------------------------------------------------------- #
# Axis keywords (English + Arabic). Single letters W/D/H are accepted only when
# they stand alone, e.g. "(W x D x H)" or "W700".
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

DIM_KEY_RE = re.compile(
    r"dimension|الأبعاد|أبعاد|الابعاد|ابعاد|size|مقاس|قياس|"
    r"W\s*[x×*]\s*D\s*[x×*]\s*H",
    re.I,
)
GROSS_RE = re.compile(
    r"gross|packed|packing|package|carton|shipping|إجمالي|اجمالي|الإجمالي|الاجمالي|"
    r"مع العبوة|مع التغليف|بالعبوة|العبوة|التغليف|الكرتون|الكرتونة",
    re.I,
)
NET_RE = re.compile(r"\bnet\b|unit|product|صافي|الصافي|المنتج|الوحدة", re.I)

_NUM = r"(\d{2,5}(?:\.\d+)?)"
_SEP = r"\s*[x×X*✕✖]\s*"
TRIPLE_RE = re.compile(_NUM + _SEP + _NUM + _SEP + _NUM, re.I)
UNIT_CM_RE = re.compile(r"(?<![A-Za-z])cm(?![A-Za-z])|سم", re.I)


COMPACT_AXES_RE = re.compile(
    r"(?<![A-Za-z])([WDH])\s*[x×X*✕✖]\s*([WDH])\s*[x×X*✕✖]\s*([WDH])(?![A-Za-z])", re.I)


def detect_axis_order(text: str):
    """Return e.g. ('W','D','H') if all three axes are named in `text`, else None."""
    if not text:
        return None
    compact = COMPACT_AXES_RE.search(text)               # "WxDxH", "H*W*D"
    if compact:
        order = tuple(g.upper() for g in compact.groups())
        if len(set(order)) == 3:
            return order
    pos = {}
    for ax, rx in AXIS_RE.items():
        m = rx.search(text)
        if m:
            pos[ax] = m.start()
    if len(pos) == 3:
        return tuple(sorted(pos, key=pos.get))
    return None


def _classify(text: str):
    if GROSS_RE.search(text or ""):
        return "gross"
    if NET_RE.search(text or ""):
        return "net"
    return None


def _labelled_dims(text: str):
    """Parse 'Width: 700 mm, Depth: 691 mm, Height: 1880 mm' (any order)."""
    vals = {}
    for ax, rx in AXIS_RE.items():
        m = re.search(r"(?:%s)\s*[:：=\-]?\s*%s" % (rx.pattern, _NUM), text, re.I)
        if not m:
            m2 = re.search(r"%s\s*(?:mm|cm|مم|سم)?\s*\(?\s*(?:%s)" % (_NUM, rx.pattern), text, re.I)
            if m2:
                vals[ax] = float(m2.group(1))
            continue
        vals[ax] = float(m.group(1))
    return vals if len(vals) == 3 else None


def parse_dimensions(pairs):
    """
    Extract net (and gross) dimensions in mm from specification pairs.

    Returns (dims_dict, assumed_order_flag). dims_dict keys:
      'Width (mm)', 'Depth (mm)', 'Height (mm)' and optionally the 'Gross ...' ones.
    The axis order always follows the website's labels when they exist;
    only if no label is present is W x D x H assumed (flag returned True).
    """
    found = {"net": None, "gross": None}
    assumed = False

    for key, value in pairs:
        if not DIM_KEY_RE.search(key):
            continue
        value = normalize_digits(value)
        factor = 10.0 if UNIT_CM_RE.search(f"{key} {value}") else 1.0
        key_cls = _classify(key)

        triples = list(TRIPLE_RE.finditer(value))
        if triples:
            for m in triples:
                pre = value[max(0, m.start() - 40): m.start()]
                post = value[m.end(): m.end() + 40]
                cls = _classify(pre) or key_cls or "net"
                if found[cls] is not None:
                    continue
                nums = [float(m.group(i)) * factor for i in (1, 2, 3)]
                order = detect_axis_order(key) or detect_axis_order(pre) or detect_axis_order(post)
                if order is None:
                    order, assumed = ("W", "D", "H"), True
                found[cls] = {ax: _num(v) for ax, v in zip(order, nums)}
        else:
            lab = _labelled_dims(f"{key} {value}")
            if lab:
                cls = key_cls or "net"
                if found[cls] is None:
                    found[cls] = {ax: _num(v * factor) for ax, v in lab.items()}

    # Fallback: separate rows such as "Width: 700", "Depth: 691", "Height: 1880".
    if found["net"] is None or found["gross"] is None:
        sep = {"net": {}, "gross": {}}
        for key, value in pairs:
            ax = next((a for a, rx in AXIS_WORD_RE.items() if rx.search(key)), None)
            if not ax:
                continue
            m = re.search(r"\d+(?:\.\d+)?", normalize_digits(value))
            if not m:
                continue
            cls = _classify(key) or "net"
            factor = 10.0 if UNIT_CM_RE.search(f"{key} {value}") else 1.0
            sep[cls].setdefault(ax, _num(float(m.group(0)) * factor))
        for cls in ("net", "gross"):
            if found[cls] is None and len(sep[cls]) == 3:
                found[cls] = sep[cls]

    out = {}
    if found["net"]:
        out.update({"Width (mm)": found["net"]["W"], "Depth (mm)": found["net"]["D"],
                    "Height (mm)": found["net"]["H"]})
    if found["gross"]:
        out.update({"Gross Width (mm)": found["gross"]["W"],
                    "Gross Depth (mm)": found["gross"]["D"],
                    "Gross Height (mm)": found["gross"]["H"]})
    return out, assumed


# --------------------------------------------------------------------------- #
# Record building (pure Python, works on the raw data pulled out of the page)
# --------------------------------------------------------------------------- #
MODEL_KEY_RE = re.compile(
    r"^(model|product\s*code|item\s*code|sku|type\s*no|الموديل|موديل|رقم الموديل|"
    r"رقم الطراز|الطراز|طراز|كود|رمز|رقم المنتج)",
    re.I,
)
MODEL_IN_TEXT_RE = re.compile(r"\b[A-Z]{1,4}-[A-Z0-9][A-Z0-9\-()/.]*[A-Z0-9)]")
HOME_WORDS = {"home", "الرئيسية", "الرئيسيه"}


def _iter_ld(node):
    if isinstance(node, list):
        for n in node:
            yield from _iter_ld(n)
    elif isinstance(node, dict):
        yield node
        if "@graph" in node:
            yield from _iter_ld(node["@graph"])


def extract_ld_product(ld_texts) -> dict:
    for t in ld_texts:
        try:
            data = json.loads(t)
        except (ValueError, TypeError):
            continue
        for obj in _iter_ld(data):
            types = obj.get("@type")
            types = types if isinstance(types, list) else [types]
            if "Product" in types:
                return obj
    return {}


def clean_pairs(raw_pairs):
    """Clean + dedupe (key, value) specification pairs, preserving order."""
    seen, out = set(), []
    for item in raw_pairs or []:
        if not item or len(item) != 2:
            continue
        k = clean_text(item[0]).rstrip(":：").strip()
        v = clean_text(item[1])
        if not k or not v or k == v or len(k) > 100 or len(v) > 600:
            continue
        if (k, v) in seen:
            continue
        seen.add((k, v))
        out.append((k, v))
    return out


def find_product_code(name, pairs, raw, ld):
    # 1) a specification row labelled Model / SKU / الموديل ...
    for k, v in pairs:
        if MODEL_KEY_RE.search(k) and len(v) <= 40:
            code = normalize_code(v)
            if code:
                return code
    # 2) a DOM element with a sku/model class
    for t in raw.get("codes") or []:
        if len(t) <= 60:
            code = normalize_code(t)
            if code and re.search(r"\d", code):
                return code
    # 3) JSON-LD mpn / sku
    for field in ("mpn", "sku"):
        v = ld.get(field)
        if v and re.search(r"[A-Za-z]", str(v)):
            return normalize_code(v)
    # 4) model-looking token inside the product name / page title
    for text in (name, raw.get("title"), raw.get("ogTitle")):
        for m in MODEL_IN_TEXT_RE.finditer(text or ""):
            if re.search(r"\d", m.group(0)):
                return normalize_code(m.group(0))
    return None


def find_price(raw, ld):
    candidates = []
    offers = ld.get("offers")
    if isinstance(offers, dict):
        offers = [offers]
    for o in offers or []:
        if isinstance(o, dict):
            candidates += [o.get("price"), o.get("lowPrice")]
    candidates.append(raw.get("metaPrice"))
    candidates += raw.get("priceTexts") or []
    for c in candidates:
        v = parse_price(c)
        if v:
            return v
    return None


def _same_as_name(text: str, name: str) -> bool:
    a, b = text.lower(), name.lower()
    if a == b:
        return True
    return min(len(a), len(b)) >= 15 and (a.startswith(b) or b.startswith(a))


def find_category(url, name, raw, ld):
    crumbs = []
    for c in raw.get("crumbs") or []:
        t = clean_text(c.get("t"))
        h = c.get("h") or ""
        if not t or t.lower() in HOME_WORDS or t in crumbs:
            continue
        if h:
            if re.fullmatch(r"/eg(-en)?", urlparse(h).path.rstrip("/")):
                continue                                   # home link
            if url_key(h) == url_key(url):
                continue                                   # the product itself
        if _same_as_name(t, name):
            continue
        crumbs.append(t)
    if crumbs:
        return crumbs[-1]                                   # deepest category crumb
    cat = ld.get("category")
    if isinstance(cat, str) and clean_text(cat):
        return clean_text(cat)
    segs = [s for s in urlparse(url).path.split("/") if s][1:]
    if len(segs) >= 3:
        return segs[-2].replace("-", " ").title()
    return None


def find_image(page_url, raw, ld):
    def ok(src):
        s = (src or "").lower()
        return bool(s) and not s.startswith("data:") and not re.search(
            r"logo|sprite|icon|placeholder|\.svg(\?|$)", s)

    imgs = [i for i in (raw.get("imgs") or []) if ok(i.get("src"))]
    for i in imgs:                                          # 1) first gallery image
        if i.get("gallery") and (i.get("w", 0) >= 200 or i.get("w", 0) == 0):
            return urljoin(page_url, i["src"])
    img = ld.get("image")                                   # 2) JSON-LD
    if isinstance(img, list):
        img = img[0] if img else None
    if isinstance(img, dict):
        img = img.get("url")
    if isinstance(img, str) and ok(img):
        return urljoin(page_url, img)
    if ok(raw.get("ogImage")):                              # 3) og:image
        return urljoin(page_url, raw["ogImage"])
    big = [i for i in imgs if i.get("w", 0) * i.get("h", 0) >= 200 * 200]
    if big:                                                 # 4) largest image
        best = max(big, key=lambda i: i["w"] * i["h"])
        return urljoin(page_url, best["src"])
    return None


def build_record(url: str, raw: dict) -> dict:
    ld = extract_ld_product(raw.get("ld") or [])
    pairs = clean_pairs(raw.get("specPairs"))

    name = clean_text(raw.get("h1")) or clean_text(ld.get("name")) or clean_text(raw.get("ogTitle"))
    if not name:
        raise ValueError("no product name found (not a product page?)")

    dims, assumed = parse_dimensions(pairs)
    if assumed:
        log.info("Dimension order not labelled on %s - assumed W x D x H", url)

    record = {
        "Product Name": name,
        "Product Code": find_product_code(name, pairs, raw, ld),
        "Price EGP": find_price(raw, ld),
        "Category": find_category(url, name, raw, ld),
        "Specifications": "\n".join(f"{k}: {v}" for k, v in pairs) or None,
        "Product URL": url,
        "Image URL": find_image(url, raw, ld),
    }
    record.update(dims)
    return record


# --------------------------------------------------------------------------- #
# JavaScript snippets executed inside the page
# --------------------------------------------------------------------------- #
JS_COLLECT_LINKS = r"""
(cardSelectors) => {
  const abs = h => { try { return new URL(h, location.href).href; } catch (e) { return null; } };
  const out = { card: [], generic: [], chrome: [] };
  const chromeSel = 'header, footer, nav, [role="navigation"], [class*="breadcrumb" i]';

  document.querySelectorAll(
    'header a[href], footer a[href], nav a[href], [role="navigation"] a[href], [class*="breadcrumb" i] a[href]'
  ).forEach(a => { const u = abs(a.getAttribute('href')); if (u) out.chrome.push(u); });

  for (const sel of cardSelectors) {
    let found = false;
    document.querySelectorAll(sel).forEach(a => {
      const u = abs(a.getAttribute('href'));
      if (u) { out.card.push(u); found = true; }
    });
    if (found) break;
  }

  document.querySelectorAll('a[href]').forEach(a => {
    if (a.closest(chromeSel)) return;
    if (!a.querySelector('img') && !a.closest('[class*="card" i], [class*="item" i]')) return;
    const u = abs(a.getAttribute('href'));
    if (u) out.generic.push(u);
  });
  return out;
}
"""

JS_WAIT_FOR_PRODUCTS = (
    "(sels) => { const o = (" + JS_COLLECT_LINKS + ")(sels); "
    "return (o.card.length + o.generic.length) > 0; }"
)

JS_EXPAND = r"""
() => {
  document.querySelectorAll('details').forEach(d => d.open = true);
  const want = /(specification|specs|technical|المواصفات|مواصفات|view more|show more|see more|عرض المزيد|عرض الكل|show all)/i;
  const bad = /(cart|سلة|buy|اشتر|compare|مقارنة|share|مشاركة|login)/i;
  let n = 0;
  document.querySelectorAll(
    'button, [role="tab"], [role="button"], a[href^="#"], a:not([href]), [class*="accordion" i], [class*="collapse" i]'
  ).forEach(el => {
    if (n >= 12 || el.closest('header, footer, nav')) return;
    const t = (el.innerText || '').trim();
    if (!t || t.length > 40 || !want.test(t) || bad.test(t)) return;
    try { el.click(); n++; } catch (e) {}
  });
  return n;
}
"""

JS_DISMISS = r"""
() => {
  const want = /^(accept|accept all|agree|allow|ok|continue|close|موافق|قبول|يكمل|إغلاق|اغلاق|متابعة)$/i;
  const vis = e => !!(e.offsetWidth || e.offsetHeight || e.getClientRects().length);
  let n = 0;
  document.querySelectorAll(
    '[class*="cookie" i] button, [id*="cookie" i] button, [class*="consent" i] button, ' +
    '[class*="modal" i] button, [class*="popup" i] button, [role="dialog"] button'
  ).forEach(b => {
    const t = (b.innerText || '').trim();
    if (n < 3 && vis(b) && want.test(t)) { try { b.click(); n++; } catch (e) {} }
  });
  return n;
}
"""

JS_EXTRACT = r"""
() => {
  const txt = e => ((e.innerText || e.textContent || '') + '').replace(/\s+/g, ' ').trim();
  const inChrome = e => !!e.closest('header, footer, nav, [role="navigation"]');
  const meta = sel => { const m = document.querySelector(sel); return m ? (m.getAttribute('content') || '') : ''; };

  const h1El = document.querySelector('main h1') || document.querySelector('h1');
  const raw = {
    h1: h1El ? txt(h1El) : '',
    title: document.title || '',
    ogTitle: meta('meta[property="og:title"]'),
    ogImage: meta('meta[property="og:image"]'),
    metaPrice: meta('meta[property="product:price:amount"]') || meta('meta[property="og:price:amount"]'),
    ld: [...document.querySelectorAll('script[type="application/ld+json"]')].map(s => s.textContent),
  };

  // price candidates (leaf-most price elements, skipping "old/compare" prices)
  raw.priceTexts = [];
  const oldRe = /(^|[\s_-])(old|origin\w*|compare\w*|regular|was|strike\w*|del|before|uvp|save|discount)($|[\s_-])/i;
  document.querySelectorAll('[class*="price" i], [itemprop="price"]').forEach(e => {
    if (inChrome(e)) return;
    const cls = (e.className && e.className.toString()) || '';
    if (oldRe.test(cls)) return;
    if (e.querySelector('[class*="price" i]')) return;
    const c = e.getAttribute('content');
    if (c) raw.priceTexts.push(c);
    const t = txt(e);
    if (t && t.length <= 40 && /[0-9٠-٩]/.test(t)) raw.priceTexts.push(t);
  });

  // breadcrumbs
  raw.crumbs = [];
  document.querySelectorAll('[class*="breadcrumb" i], [aria-label*="breadcrumb" i]').forEach(bc => {
    bc.querySelectorAll('a, li, span').forEach(e => {
      if (e.tagName !== 'A' && (e.querySelector('a') || e.children.length)) return;
      const t = txt(e);
      if (t && t.length < 120) raw.crumbs.push({ t, h: e.tagName === 'A' ? e.href : '' });
    });
  });

  // code / model elements
  raw.codes = [];
  document.querySelectorAll(
    '[class*="sku" i], [class*="model" i], [class*="product-code" i], [itemprop="sku"], [itemprop="mpn"]'
  ).forEach(e => {
    if (inChrome(e) || e.querySelector('[class*="sku" i], [class*="model" i]')) return;
    const t = txt(e);
    if (t && t.length < 80) raw.codes.push(t);
  });

  // specification (key, value) pairs from tables, definition lists and spec-like lists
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
  document.querySelectorAll(
    '[class*="spec" i] li, [class*="spec" i] [class*="row" i], [class*="spec" i] [class*="item" i], ' +
    '[class*="param" i] li, [class*="param" i] [class*="item" i], [class*="attribute" i] li'
  ).forEach(el => {
    if (inChrome(el)) return;
    const kids = [...el.children].filter(c => txt(c));
    if (kids.length === 2) {
      raw.specPairs.push([txt(kids[0]), txt(kids[1])]);
    } else if (kids.length < 2) {
      const t = txt(el);
      const i = t.indexOf(':');
      if (i > 0 && t.length < 200) raw.specPairs.push([t.slice(0, i), t.slice(i + 1)]);
    }
  });

  // images
  raw.imgs = [];
  document.querySelectorAll('img').forEach(img => {
    if (inChrome(img)) return;
    let src = img.currentSrc || img.getAttribute('src') || img.getAttribute('data-src') ||
              img.getAttribute('data-lazy-src') || img.getAttribute('data-original') || '';
    if (!src) {
      const ss = img.getAttribute('srcset') || img.getAttribute('data-srcset') || '';
      if (ss) src = ss.split(',')[0].trim().split(' ')[0];
    }
    if (!src || src.startsWith('data:')) return;
    raw.imgs.push({
      src, w: img.naturalWidth || 0, h: img.naturalHeight || 0,
      gallery: !!img.closest('[class*="gallery" i], [class*="slider" i], [class*="swiper" i], ' +
                             '[class*="carousel" i], [class*="product-image" i], [class*="pdp" i]'),
    });
  });
  return raw;
}
"""


# --------------------------------------------------------------------------- #
# Playwright helpers
# --------------------------------------------------------------------------- #
def goto_with_retry(page, url: str, attempts: int = NAV_ATTEMPTS):
    last = None
    for i in range(1, attempts + 1):
        try:
            resp = page.goto(url, wait_until="domcontentloaded", timeout=60_000)
            if resp is not None and resp.status >= 400:
                raise RuntimeError(f"HTTP {resp.status}")
            return resp
        except Exception as exc:  # noqa: BLE001
            last = exc
            log.warning("Load failed (%d/%d) %s: %s", i, attempts, url, exc)
            if i < attempts:
                time.sleep(2 * i)
    raise RuntimeError(f"could not load {url}: {last}") from last


def try_wait_idle(page, timeout=NETWORK_IDLE_TIMEOUT_MS):
    try:
        page.wait_for_load_state("networkidle", timeout=timeout)
    except PWTimeout:
        pass  # sites with analytics never go fully idle - that's fine


def dismiss_overlays(page):
    try:
        page.evaluate(JS_DISMISS)
    except Exception:  # noqa: BLE001
        pass


def scroll_to_load(page):
    """Scroll down until the page stops growing so lazy content gets rendered."""
    prev, stable = -1, 0
    for _ in range(MAX_SCROLL_ROUNDS):
        page.evaluate("window.scrollTo(0, document.body.scrollHeight)")
        page.wait_for_timeout(350)
        n = page.evaluate("document.querySelectorAll('a[href]').length + document.querySelectorAll('img').length")
        stable = stable + 1 if n == prev else 0
        prev = n
        if stable >= 2:
            break
    page.evaluate("window.scrollTo(0, 0)")


def is_product_candidate(url: str, chrome_keys: set) -> bool:
    p = urlparse(url)
    if p.scheme not in ("http", "https") or p.netloc.lower() != SITE_HOST:
        return False
    path = p.path.rstrip("/")
    if not re.match(r"^/eg(/|$)", path):
        return False
    segs = [s for s in path.split("/") if s][1:]
    if not segs or any(s in NON_PRODUCT_SEGMENTS for s in segs):
        return False
    if re.search(r"\.(pdf|jpe?g|png|webp|svg|gif|zip|mp4)$", path, re.I):
        return False
    # استبدل السطر الحالي بهذا السطر لدعم eg و eg-en
    if not re.match(r"^/eg(-en)?(/|$)", path):
        return False

# واستبعد رابط قائمة الإنجليزي أيضاً
    if path in {"/eg/all-refrigerators", "/eg-en/all-refrigerators", 
            "/eg/all-refrigerators/refrigerators", "/eg-en/all-refrigerators/refrigerators"}:
        return False                                   # listing/category pages
    return url_key(url) not in chrome_keys


def collect_product_urls(page, listing_url: str, debug: bool, idx: int) -> list[str]:
    goto_with_retry(page, listing_url)
    dismiss_overlays(page)
    try:
        page.wait_for_function(JS_WAIT_FOR_PRODUCTS, arg=CARD_LINK_SELECTORS,
                               polling=500, timeout=ELEMENT_TIMEOUT_MS)
    except PWTimeout:
        log.warning("No product links appeared within %ds on %s", ELEMENT_TIMEOUT_MS // 1000, listing_url)
    try_wait_idle(page)
    scroll_to_load(page)

    if debug:
        DEBUG_DIR.mkdir(parents=True, exist_ok=True)
        page.screenshot(path=str(DEBUG_DIR / f"listing_page_{idx}.png"), full_page=True)
        (DEBUG_DIR / f"listing_page_{idx}.html").write_text(page.content(), encoding="utf-8")

    data = page.evaluate(JS_COLLECT_LINKS, CARD_LINK_SELECTORS)
    chrome_keys = {url_key(u) for u in data.get("chrome", [])}
    source = data["card"] or data["generic"]
    mode = "card selectors" if data["card"] else "generic heuristic"

    urls, seen = [], set()
    for u in source:
        u = u.split("#")[0]
        if is_product_candidate(u, chrome_keys) and url_key(u) not in seen:
            seen.add(url_key(u))
            urls.append(u)
    log.info("%s -> %d product links (%s)", listing_url, len(urls), mode)
    print(f"  {listing_url} -> {len(urls)} product links ({mode})")
    return urls


def scrape_product(page, url: str, debug: bool = False, n: int = 0) -> dict:
    goto_with_retry(page, url)
    
    # انتظر ثواني بسيطة عشان السكريبتات تحمّل المحتوى
    page.wait_for_timeout(3000)
    
    dismiss_overlays(page)
    
    try:
        page.evaluate(JS_EXPAND)
    except Exception:  # noqa: BLE001
        pass

    page.wait_for_timeout(1000)
    raw = page.evaluate(JS_EXTRACT)
    
    if debug:
        DEBUG_DIR.mkdir(parents=True, exist_ok=True)
        (DEBUG_DIR / f"product_{n}.json").write_text(
            json.dumps(raw, ensure_ascii=False, indent=2), encoding="utf-8")
            
    return build_record(url, raw)


# --------------------------------------------------------------------------- #
# Excel output
# --------------------------------------------------------------------------- #
def save_excel(records: list[dict], path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    has_gross = any(r.get("Gross Width (mm)") is not None for r in records)
    columns = EXCEL_COLUMNS_BASE + (EXCEL_COLUMNS_GROSS if has_gross else []) + EXCEL_COLUMNS_TAIL

    df = pd.DataFrame(records, columns=columns).astype(object)
    df = df.where(df.notna(), None)                  # missing -> empty cell

    # drop duplicate products: same URL, or same (non-empty) product code
    df = df.drop_duplicates(subset=["Product URL"], keep="first")
    with_code = df["Product Code"].notna()
    df = pd.concat([df[with_code].drop_duplicates(subset=["Product Code"], keep="first"),
                    df[~with_code]]).sort_index()

    df.to_excel(path, index=False, sheet_name="Refrigerators", engine="openpyxl")

    wb = load_workbook(path)
    ws = wb.active
    header_fill = PatternFill("solid", fgColor="1F3864")
    for cell in ws[1]:
        cell.font = Font(bold=True, color="FFFFFF")
        cell.fill = header_fill
        cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
    ws.freeze_panes = "A2"
    ws.auto_filter.ref = ws.dimensions

    widths = {"Product Name": 45, "Product Code": 24, "Price EGP": 14, "Category": 20,
              "Specifications": 70, "Product URL": 55, "Image URL": 55}
    for i, col in enumerate(columns, start=1):
        ws.column_dimensions[get_column_letter(i)].width = widths.get(col, 14)
        for row in range(2, ws.max_row + 1):
            c = ws.cell(row=row, column=i)
            c.alignment = Alignment(vertical="top", wrap_text=(col in ("Specifications", "Product Name")))
            if col == "Price EGP" and c.value is not None:
                c.number_format = "#,##0" if float(c.value).is_integer() else "#,##0.00"
            elif col.endswith("(mm)") and c.value is not None:
                c.number_format = "0.#" if not float(c.value).is_integer() else "0"
    wb.save(path)
    return len(df)


# --------------------------------------------------------------------------- #
# Main
# --------------------------------------------------------------------------- #
def setup_logging():
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    log.setLevel(logging.INFO)
    fh = logging.FileHandler(LOG_FILE, mode="w", encoding="utf-8")
    fh.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
    ch = logging.StreamHandler(sys.stdout)
    ch.setLevel(logging.ERROR)
    ch.setFormatter(logging.Formatter("  ! %(message)s"))
    log.addHandler(fh)
    log.addHandler(ch)


def _route_handler(route):
    if route.request.resource_type in {"font", "media"}:
        route.abort()
    else:
        route.continue_()


def main():
    # إجبار الموقع على استخدام اللغة الإنجليزية عبر الكوكيز
    context.add_cookies([{
         "name": "language",
         "value": "en",
         "domain": ".toshiba-lifestyle.com",
         "path": "/"
    }])
    ap = argparse.ArgumentParser(description="Scrape Toshiba Egypt refrigerators to Excel.")
    ap.add_argument("--headed", action="store_true", help="show the browser window")
    ap.add_argument("--debug", action="store_true", help="save screenshots/HTML/raw JSON to output/debug")
    ap.add_argument("--limit", type=int, default=0, help="scrape only the first N products")
    args = ap.parse_args()

    setup_logging()
    records, failed = [], []
    all_urls, seen = [], set()

    with sync_playwright() as pw:
        browser = pw.chromium.launch(headless=not args.headed)
        
        # --- استبدل السطر القديم بتاع context بالسطر الجديد ده ---
        context = browser.new_context(
             locale="en-US",
             extra_http_headers={
             "Accept-Language": "en-US,en;q=0.9"
                                 },
             viewport={"width": 1440, "height": 900},
             user_agent="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36"
        )
        # ---------------------------------------------------------

        #context.route("**/*", _route_handler)

        # ---- Step 1: listing pages -> product URLs ---------------------------
        print("Collecting product URLs from 3 listing pages...")
        page = context.new_page()
        for idx, listing_url in enumerate(LISTING_URLS, start=1):
            try:
                urls = collect_product_urls(page, listing_url, args.debug, idx)
            except Exception as exc:  # noqa: BLE001
                log.error("Listing page failed %s: %s", listing_url, exc)
                continue
            new = 0
            for u in urls:
                if url_key(u) not in seen:
                    seen.add(url_key(u))
                    all_urls.append(u)
                    new += 1
            if urls and new == 0:
                log.warning("Page %d returned only products already seen "
                            "(the site may ignore ?page=%d)", idx, idx)
        page.close()

        if args.limit:
            all_urls = all_urls[: args.limit]
        total = len(all_urls)
        print(f"Unique product URLs: {total}\n")

        # ---- Step 2: product pages -------------------------------------------
        for n, url in enumerate(all_urls, start=1):
            print(f"[{n}/{total}] Scraping product... {url}")
            ppage = context.new_page()
            try:
                rec = scrape_product(ppage, url, args.debug, n)
                records.append(rec)
                price = rec["Price EGP"] if rec["Price EGP"] is not None else "n/a"
                print(f"        OK: {rec['Product Name'][:60]} | code={rec['Product Code'] or 'n/a'} | price={price}")
            except Exception as exc:  # noqa: BLE001
                failed.append((url, str(exc)))
                log.error("Product failed %s: %s", url, exc)
                print(f"        FAILED: {exc}")
            finally:
                ppage.close()
            time.sleep(POLITE_DELAY_S)

        context.close()
        browser.close()

    # ---- Step 3: Excel -------------------------------------------------------
    excel_status = "not created (no products scraped)"
    if records:
        saved = save_excel(records, OUTPUT_FILE)
        excel_status = f"{OUTPUT_FILE}  ({saved} rows)"

    print("\n" + "=" * 60)
    print(f"Total products found: {total}")
    print(f"Successfully scraped: {len(records)}")
    print(f"Failed: {len(failed)}")
    print(f"Excel file created: {excel_status}")
    for url, err in failed:
        print(f"  - {url}  ({err})")
    if total == 0:
        print("\nNo products found. Re-run with --debug --headed and inspect output/debug/ "
              "(see README: 'If no products are found').")
    print(f"Log file: {LOG_FILE}")


if __name__ == "__main__":
    main()