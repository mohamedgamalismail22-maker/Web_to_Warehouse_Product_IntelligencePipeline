"""SKU normalisation and variant-family rules (no database needed)."""
import pytest

from sku_rules import clean_text, compact_sku, normalize_brand, normalize_sku, variant_family


def test_normalize_sku_trims_and_uppercases():
    assert normalize_sku("  sj-gv73j-rd ") == "SJ-GV73J-RD"
    assert normalize_sku("GR-RT 702WE") == "GR-RT702WE"
    assert normalize_sku(None) == ""


def test_compact_sku_keeps_letters_and_digits_only():
    assert compact_sku("GR-RT702WE-PMN(06)") == "GRRT702WEPMN06"
    assert compact_sku("GR-RT702WE-PMN-06") == "GRRT702WEPMN06"   # punctuation-only difference matches


def test_clean_text_fixes_homoglyphs_and_spaces():
    assert clean_text("Сapacity  (L)") == "Capacity (L)"   # Cyrillic capital ES -> Latin C
    assert clean_text(None) == ""


@pytest.mark.parametrize("sku, family", [
    ("SJ-GV73J-RD", "SJ-GV73J"),                      # colour suffix
    ("SJ-GV73J-SL", "SJ-GV73J"),
    ("RT2-60MG4GE(MG)-EM", "RT2-60MG4GE"),            # colour code plus regional suffix
    ("MDWEF1533GUR(BS)-WU-EG", "MDWEF1533GUR"),
    ("AW-UK1100HUPEG(SK)", "AW-UK1100HUPEG"),
    ("VC-BL200(B)", "VC-BL200"),
    ("TH-H12BEE", "TH-H12BEE"),                       # no suffix: the SKU is its own family
    ("MF-TN40D2", "MF-TN40D2"),
])
def test_variant_family(sku, family):
    assert variant_family(normalize_sku(sku)) == family


def test_variant_family_never_shorter_than_minimum():
    assert variant_family("AB-W") == "AB-W"


def test_normalize_brand():
    assert normalize_brand(" midea ") == "MIDEA"
