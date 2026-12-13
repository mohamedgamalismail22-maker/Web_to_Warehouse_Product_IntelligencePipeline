"""
sku_rules.py - one place for SKU normalisation, used for BOTH the ERP products
and the scraped web products, so the two sides are always compared with
identical rules.

    normalize_sku("  gr-rt702we-pmn(06) ")  -> "GR-RT702WE-PMN(06)"   (match key 1: exact)
    compact_sku("GR-RT702WE-PMN(06)")       -> "GRRT702WEPMN06"        (match key 2: punctuation-free)
    variant_family("SJ-GV73J-RD")           -> "SJ-GV73J"              (colour / region variants)
"""
from __future__ import annotations

import re
import unicodedata

# Look-alike letters seen in scraped text (Cyrillic/Greek) mapped to Latin.
_HOMOGLYPHS = str.maketrans({
    "А": "A", "В": "B", "С": "C", "Е": "E", "Н": "H", "К": "K",
    "М": "M", "О": "O", "Р": "P", "Т": "T", "Х": "X", "а": "a",
    "с": "c", "е": "e", "о": "o", "р": "p", "х": "x", "у": "y",
    "Α": "A", "Β": "B", "Ε": "E", "Η": "H", "Κ": "K", "Μ": "M",
    "Ν": "N", "Ο": "O", "Ρ": "P", "Τ": "T", "Χ": "X",
    " ": " ", " ": " ", " ": " ", "​": "",
})

# Trailing codes that only change colour, finish or sales region. They are
# stripped (at most twice) to get the variant family. Extend with care: a code
# that changes the actual model (capacity, inverter vs fixed) must NOT be here.
_PAREN_SUFFIX = re.compile(r"\([A-Z0-9]{1,3}\)(?:PRO)?$")
_HYPHEN_SUFFIX = re.compile(
    r"-(?:RD|BK|SL|DST|WH|W|S|B|GR|SG|MG|SK|MK|EG|EM|WI-EG|W-EG|WU-EG|C|VT)$"
)
_MIN_FAMILY_LENGTH = 4


def clean_text(value: object) -> str:
    """Unicode NFKC, look-alike letters to Latin, collapsed whitespace."""
    if value is None:
        return ""
    s = unicodedata.normalize("NFKC", str(value)).translate(_HOMOGLYPHS)
    return re.sub(r"\s+", " ", s).strip()


def normalize_sku(raw: object) -> str:
    """Upper case, no whitespace. Empty string when there is no SKU."""
    return re.sub(r"\s+", "", clean_text(raw)).upper()


def compact_sku(sku_norm: str) -> str:
    """Letters and digits only."""
    return re.sub(r"[^A-Z0-9]", "", sku_norm or "")


def variant_family(sku_norm: str) -> str:
    """SKU with trailing colour/region codes removed; the SKU itself if nothing applies."""
    family = sku_norm or ""
    for _ in range(2):
        stripped = _PAREN_SUFFIX.sub("", family)
        stripped = _HYPHEN_SUFFIX.sub("", stripped)
        if stripped == family or len(stripped) < _MIN_FAMILY_LENGTH:
            break
        family = stripped
    return family


def normalize_brand(raw: object) -> str:
    return clean_text(raw).upper()
