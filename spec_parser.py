"""
spec_parser.py - turns the scraped "Key: Value" specification text into
(1) one row per specification line and (2) a small set of typed attributes
used by dim_market_product and the similarity scoring.

The scraped data uses many spellings for the same attribute (Color, Colour,
Product Color ...), so keys are compacted (lower case, letters and digits
only, the multiplication sign and "*" read as "x") and mapped through KEY_MAP.
Unknown keys keep a snake_case version of their own name.
"""
from __future__ import annotations

import re
from dataclasses import dataclass, field
from decimal import Decimal, InvalidOperation

from sku_rules import clean_text

# compact key -> standard key
KEY_MAP = {
    "color": "color", "colour": "color", "productcolor": "color",
    "countryoforigin": "country_of_origin",
    "generalwarranty": "general_warranty", "warranty": "warranty",
    "motorwarranty": "motor_warranty", "compressorwarranty": "compressor_warranty",
    "netdimensionswxdxh": "net_dimensions", "netdimensions": "net_dimensions",
    "productdimensionsmmwxdxh": "net_dimensions", "productdimensionwxdxh": "net_dimensions",
    "productdimensionsinwxdxh": "net_dimensions", "productdimensions": "net_dimensions",
    "dimensions": "net_dimensions", "dimensiones": "net_dimensions",
    "grossdimensionswxdxh": "gross_dimensions", "grossdimensionwxdxh": "gross_dimensions",
    "packagedimensions": "gross_dimensions", "packagedimensionwxdxh": "gross_dimensions",
    "packagedimensionswxdxh": "gross_dimensions", "packingsize": "gross_dimensions",
    "netweightkg": "net_weight", "netweight": "net_weight", "weightkg": "net_weight",
    "grossweightkg": "gross_weight", "grossweight": "gross_weight",
    "capacity": "capacity", "capacityliters": "capacity", "capacityl": "capacity",
    "netcapacityl": "capacity", "totalcapacityl": "capacity",
    "washcapacitykg": "capacity", "washingcapacitykg": "capacity",
    "capacityplacesettings": "capacity",
    "grosscapacityl": "gross_capacity", "spincapacity": "spin_capacity",
    "compressortype": "compressor_type", "motortype": "motor_type", "invertermotor": "motor_type",
    "climateclass": "climate_class", "classeclimatica": "climate_class",
    "numberofprograms": "number_of_programs", "numberofprogram": "number_of_programs",
    "maxspinspeedrpm": "max_spin_speed_rpm",
    "power": "power", "powerw": "power", "heatingwattsw": "power",
    "heatingpowerformicrowavewatts": "power",
    "size": "size", "sizeinch": "size", "productsize": "size",
    "burner": "burners",
    "gastype": "gas_type", "controltype": "control_type", "filtertype": "filter_type",
}

# Priority order of keys that carry the main capacity of a product.
CAPACITY_KEYS = ("capacity",)
LARGE_APPLIANCE_WORDS = ("refrigerator", "fridge", "freezer", "washer", "laundry", "dishwasher",
                         "cooker", "air condition", "twin-tub", "twin tub", "washing machine")
TALL_APPLIANCE_WORDS = ("refrigerator", "fridge", "freezer", "washer", "laundry", "dishwasher",
                        "washing machine", "twin-tub", "twin tub")
COLOR_CODES = {"BK": "black", "RD": "red", "SL": "silver", "WH": "white"}

_NUM = r"(\d+(?:[.,]\d+)?)"
_DIMS_RE = re.compile(_NUM + r"\s*(?:mm|cm)?\s*[x×*]\s*" + _NUM + r"\s*(?:mm|cm)?\s*[x×*]\s*" + _NUM, re.I)
_WEIGHT_ONLY_RE = re.compile(r"^\s*" + _NUM + r"\s*(?:kg)?\s*$", re.I)
_YEARS_RE = re.compile(r"(\d+(?:\.\d+)?)\s*-?\s*years?", re.I)
_MADE_IN_RE = re.compile(r"made\s+in\s+([A-Za-z ]+)", re.I)
_TITLE_HP_RE = re.compile(r"(\d+(?:\.\d+)?)\s*HP\b", re.I)
_TITLE_LITER_RE = re.compile(r"(\d{2,4})\s*(?:L|Ltr|Liter|Liters|Litre|Litres)\b", re.I)
_TITLE_KG_RE = re.compile(r"(\d+(?:\.\d+)?)\s*KG\b", re.I)
_URL_LITER_RE = re.compile(r"(\d{2,4})-(?:l|liter|liters|litre|litres)\b", re.I)
_TITLE_CM_RE = re.compile(r"(\d{2,3})\s*cm\b", re.I)
_TITLE_BURNER_RE = re.compile(r"(\d)\s*burners?\b", re.I)


@dataclass
class SpecLine:
    seq: int
    key_raw: str
    key_std: str
    value_raw: str | None
    value_num: Decimal | None
    value_unit: str | None
    is_flag: bool


@dataclass
class ParsedSpecs:
    lines: list[SpecLine] = field(default_factory=list)
    flags: set[str] = field(default_factory=set)

    def values(self, key_std: str) -> list[str]:
        return [l.value_raw for l in self.lines if l.key_std == key_std and l.value_raw]

    def first(self, key_std: str) -> str | None:
        vals = self.values(key_std)
        return vals[0] if vals else None

    def has_flag_key(self, word: str) -> bool:
        return any(word in l.key_std and l.is_flag for l in self.lines)


def to_decimal(text: str | None) -> Decimal | None:
    """First number in the text; '10,5' is read as 10.5 (decimal comma)."""
    if not text:
        return None
    m = re.search(_NUM, text)
    if not m:
        return None
    try:
        return Decimal(m.group(1).replace(",", "."))
    except InvalidOperation:
        return None


def compact_key(key: str) -> str:
    k = clean_text(key).lower().replace("×", "x").replace("*", "x")
    return re.sub(r"[^a-z0-9]", "", k)


def standard_key(key: str) -> str:
    compact = compact_key(key)
    if compact in KEY_MAP:
        return KEY_MAP[compact]
    slug = re.sub(r"[^a-z0-9]+", "_", clean_text(key).lower()).strip("_")
    return (slug or "unknown")[:80]


def _unit_of(value: str) -> str | None:
    v = value.lower()
    if re.search(r"\bkg\b|\dkg", v):
        return "kg"
    if re.search(r"\bmm\b|\dmm", v):
        return "mm"
    if re.search(r"\bcm\b|\dcm", v):
        return "cm"
    if re.search(r"\b(l|liter|liters|litre|litres)\b|\dl\b", v):
        return "L"
    if "place" in v:
        return "place_settings"
    if re.search(r"\bw\b|\dw\b|watt", v):
        return "W"
    if "rpm" in v:
        return "rpm"
    if "year" in v:
        return "years"
    return None


def parse_specifications(text: str | None) -> ParsedSpecs:
    parsed = ParsedSpecs()
    if not text or not str(text).strip():
        return parsed
    seen: dict[str, int] = {}
    seq = 0
    for raw_line in str(text).splitlines():
        line = clean_text(raw_line)
        if not line:
            continue
        if ":" in line:
            key, value = line.split(":", 1)
        else:  # a line without a key continues the previous value
            if parsed.lines:
                prev = parsed.lines[-1]
                prev.value_raw = f"{prev.value_raw or ''} {line}".strip()
            continue
        key, value = key.strip(), value.strip()
        if not key:
            continue
        seq += 1
        key_std = standard_key(key)
        seen[key_std] = seen.get(key_std, 0) + 1
        if seen[key_std] == 2:
            parsed.flags.add("DUPLICATE_SPEC_KEY")
        is_flag = value == ""
        parsed.lines.append(SpecLine(
            seq=seq, key_raw=key[:300], key_std=key_std, value_raw=value or None,
            value_num=to_decimal(value), value_unit=_unit_of(value) if value else None, is_flag=is_flag,
        ))
    return parsed


def specs_to_json(parsed: ParsedSpecs) -> dict:
    """Standard key -> value. Empty values become true (feature present); the first value wins."""
    out: dict[str, object] = {}
    for line in parsed.lines:
        if line.key_std in out:
            continue
        if line.is_flag:
            out[line.key_std] = True
        elif line.value_raw.lower() == "no":
            out[line.key_std] = False
        else:
            out[line.key_std] = line.value_raw
    return out


# --------------------------------------------------------------- attributes ---
def _normalize_country(value: str | None) -> str | None:
    if not value:
        return None
    m = _MADE_IN_RE.search(value)
    country = (m.group(1) if m else value).strip().strip(".")
    return country.title() if country else None


def _normalize_color(value: str | None) -> str | None:
    if not value:
        return None
    v = clean_text(value)
    return v.title() if (v.islower() or v.isupper()) else v


def _capacity_from_value(value: str, key_raw: str) -> tuple[Decimal | None, str | None]:
    number = to_decimal(value)
    if number is None:
        return None, None
    unit = _unit_of(value)
    if unit not in ("kg", "L", "place_settings"):
        k = key_raw.lower()
        if "kg" in k:
            unit = "kg"
        elif "place" in k:
            unit = "place_settings"
        elif "(l)" in k or "liter" in k or "litre" in k:
            unit = "L"
        else:
            unit = None
    return number, unit


def _is_large(category_text: str) -> bool:
    t = category_text.lower()
    return any(w in t for w in LARGE_APPLIANCE_WORDS)


def _is_tall(category_text: str) -> bool:
    t = category_text.lower()
    return any(w in t for w in TALL_APPLIANCE_WORDS)


def _num(value) -> Decimal | None:
    if value is None:
        return None
    s = str(value).strip()
    if s == "" or s.lower() == "nan":
        return None
    try:
        d = Decimal(s)
    except InvalidOperation:
        return None
    return d if d > 0 else None


def extract_attributes(parsed: ParsedSpecs, title: str, url: str, sku_norm: str, category_text: str,
                       csv_dims: dict[str, object]) -> dict:
    """Typed attributes plus data quality flags for one product row."""
    flags: set[str] = set(parsed.flags)
    attrs: dict[str, object] = {}

    # Colour, country, warranty
    attrs["color"] = _normalize_color(parsed.first("color"))
    country = parsed.first("country_of_origin")
    warranty_text = parsed.first("general_warranty")
    for gw in parsed.values("general_warranty"):
        if _MADE_IN_RE.search(gw):
            flags.add("VALUE_UNDER_WRONG_KEY")
            country = country or gw
    attrs["country_of_origin"] = _normalize_country(country)
    years = None
    for candidate in parsed.values("general_warranty") + parsed.values("warranty"):
        low = candidate.lower()
        if any(x in low for x in ("magnetron", "heat exchanger", "drum", "compressor", "motor")):
            continue
        m = _YEARS_RE.search(candidate)
        if m:
            years = Decimal(m.group(1))
            break
    attrs["warranty_years"] = years if warranty_text or years else None

    # Capacity: specification first, then title (HP for air conditioners, litres, kg)
    cap_value, cap_unit = None, None
    for line in parsed.lines:
        if line.key_std in CAPACITY_KEYS and line.value_raw:
            cap_value, cap_unit = _capacity_from_value(line.value_raw, line.key_raw)
            if cap_value is not None:
                break
    if cap_value is None:
        for regex, unit in ((_TITLE_HP_RE, "HP"), (_TITLE_LITER_RE, "L"), (_TITLE_KG_RE, "kg")):
            m = regex.search(title or "")
            if m:
                cap_value, cap_unit = Decimal(m.group(1)), unit
                break
    attrs["capacity_value"] = cap_value
    attrs["capacity_unit"] = cap_unit if cap_value is not None else None

    # Inverter technology
    inverter = None
    for key in ("compressor_type", "motor_type"):
        val = (parsed.first(key) or "").lower()
        if "inverter" in val:
            inverter = True
            break
        if "fixed" in val:
            inverter = False
            break
    if inverter is None and (parsed.has_flag_key("inverter")):
        inverter = True
    if inverter is None and "inverter" in (title or "").lower():
        inverter = True
    attrs["is_inverter"] = inverter

    # Weights (a dimension-shaped value under a weight key is ignored and flagged)
    def weight(key_std: str) -> Decimal | None:
        for v in parsed.values(key_std):
            if _DIMS_RE.search(v) or "mm" in v.lower():
                flags.add("VALUE_UNDER_WRONG_KEY")
                continue
            return to_decimal(v)
        return None

    net_w, gross_w = weight("net_weight"), weight("gross_weight")
    for v in parsed.values("net_dimensions"):  # "Net Dimensions: 45 KG" -> it is a weight
        if _WEIGHT_ONLY_RE.match(v) and "kg" in v.lower():
            flags.add("VALUE_UNDER_WRONG_KEY")
            net_w = net_w or to_decimal(v)
    if net_w is not None and gross_w is not None and net_w > gross_w:
        flags.add("NET_WEIGHT_ABOVE_GROSS")
    attrs["net_weight_kg"], attrs["gross_weight_kg"] = net_w, gross_w

    # Dimensions from the scraper's numeric columns, with plausibility rules
    dims = {k: _num(v) for k, v in csv_dims.items()}
    quality = "OK"
    if all(dims[k] is None for k in ("net_width_mm", "net_depth_mm", "net_height_mm")):
        quality = "MISSING"
    if _is_large(category_text):
        for k, v in list(dims.items()):
            if v is not None and v < 250:
                dims[k] = v * 10
                quality = "CONVERTED_CM"
                flags.add("CM_CONVERTED_TO_MM")
    suspect = False
    for part in ("width", "depth", "height"):
        net, gross = dims[f"net_{part}_mm"], dims[f"gross_{part}_mm"]
        if net is not None and gross is not None and gross < net:
            suspect = True
            flags.add("GROSS_DIMENSION_BELOW_NET")
    if (_is_tall(category_text) and dims["net_width_mm"] and dims["net_height_mm"]
            and dims["net_width_mm"] > dims["net_height_mm"]):
        suspect = True
        flags.add("WIDTH_ABOVE_HEIGHT")
    if suspect:
        quality = "SUSPECT"
    attrs.update(dims)
    attrs["dimension_quality"] = quality
    g = [dims["gross_width_mm"], dims["gross_depth_mm"], dims["gross_height_mm"]]
    attrs["package_volume_m3"] = (
        (g[0] * g[1] * g[2] / Decimal(1_000_000_000)).quantize(Decimal("0.0001"))
        if all(x is not None for x in g) and quality != "SUSPECT" else None
    )

    # Title / URL against specification contradictions
    spec_l = cap_value if cap_unit == "L" else None
    for regex, source in ((_URL_LITER_RE, url or ""), (_TITLE_LITER_RE, title or "")):
        m = regex.search(source)
        if m and spec_l is not None and abs(Decimal(m.group(1)) - spec_l) > spec_l * Decimal("0.02"):
            flags.add("TITLE_SPEC_CONFLICT")
    m = _TITLE_CM_RE.search(title or "")
    size = to_decimal(parsed.first("size"))
    if m and size is not None and "cm" in (parsed.first("size") or "").lower() and Decimal(m.group(1)) != size:
        flags.add("TITLE_SPEC_CONFLICT")
    m = _TITLE_BURNER_RE.search(title or "")
    burners = to_decimal(parsed.first("burners"))
    if m and burners is not None and Decimal(m.group(1)) != burners:
        flags.add("TITLE_SPEC_CONFLICT")
    color_code = re.search(r"(?:\(|-)(BK|RD|SL|WH)\)?$", sku_norm or "")
    if color_code and attrs["color"]:
        expected = COLOR_CODES[color_code.group(1)]
        if expected not in attrs["color"].lower():
            flags.add("SKU_COLOR_CONFLICT")

    # Completeness of the ten core attributes
    core = [attrs["color"], attrs["country_of_origin"], attrs["warranty_years"], attrs["capacity_value"],
            attrs["is_inverter"], dims["net_width_mm"], dims["gross_width_mm"], net_w, gross_w,
            parsed.first("power") or parsed.first("number_of_programs") or parsed.first("climate_class")]
    attrs["spec_completeness_pct"] = Decimal(sum(1 for c in core if c is not None) * 10)
    attrs["flags"] = flags
    return attrs
