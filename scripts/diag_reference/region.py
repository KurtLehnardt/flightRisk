"""The region verdict (plan section 8.4) and its EU, EEA and UK country and time-zone table.

Signals: the locale region, the SIM country and the network country (Android only), and the time
zone id. Each signal is classified as ``absent``, ``in`` (the EU, the EEA or the UK), ``out`` or
``unclear``. The verdict:

* any signal ``in`` gives ``consent_required``;
* otherwise, when every available signal is ``out`` and at least two are available, ``default_on``;
* anything else gives ``ask``.

The time-zone table is hand-authored from the IANA tz database (https://www.iana.org/time-zones),
release 2026f: ``zone.tab`` for the one country of every id a phone reports (phones report the
per-country id, such as Europe/Copenhagen, not the merged canonical zone), ``backward`` for the
legacy names, and ``zone1970.tab`` for the canonical zones that cover several countries. A
canonical zone whose principal country is outside but which also covers a listed country (for
instance Europe/Zurich, which covers DE and LI) classifies as ``unclear``, so the user is asked.

ASSUMPTIONs, all in the privacy-safe direction (they add prompts, never remove one):
the EEA counts with the EU; the EU's outermost regions with their own ISO codes (GF, GP, MQ, RE,
YT, MF) and Åland (AX) count as EU; Svalbard and Jan Mayen (SJ) counts with Norway; Gibraltar and
the Crown Dependencies (GI, GG, JE, IM), which have GDPR-equivalent laws, count with the UK.
"""

from __future__ import annotations

import re

EU = [
    "AT", "BE", "BG", "CY", "CZ", "DE", "DK", "EE", "ES", "FI", "FR", "GR", "HR", "HU",
    "IE", "IT", "LT", "LU", "LV", "MT", "NL", "PL", "PT", "RO", "SE", "SI", "SK",
]
EU_REGIONS = ["AX", "GF", "GP", "MF", "MQ", "RE", "YT"]
EEA = ["IS", "LI", "NO", "SJ"]
UK = ["GB"]
UK_RELATED = ["GG", "GI", "IM", "JE"]
#: Codes that are not ISO 3166-1 country codes but name the region: CLDR's EU and EZ, and the
#: EU's own spellings UK and EL.
ALIASES = ["EL", "EU", "EZ", "UK"]

IN_COUNTRIES = frozenset(EU + EU_REGIONS + EEA + UK + UK_RELATED + ALIASES)

#: Values a platform returns when it has no answer.
ABSENT_COUNTRY_VALUES = ["", "--", "XX", "ZZ"]

#: Every time-zone id that maps to a listed country, with that country.
TIME_ZONES: dict[str, str] = {
    # zone.tab
    "Africa/Ceuta": "ES",
    "America/Cayenne": "GF",
    "America/Guadeloupe": "GP",
    "America/Marigot": "MF",
    "America/Martinique": "MQ",
    "Arctic/Longyearbyen": "SJ",
    "Asia/Famagusta": "CY",
    "Asia/Nicosia": "CY",
    "Atlantic/Azores": "PT",
    "Atlantic/Canary": "ES",
    "Atlantic/Madeira": "PT",
    "Atlantic/Reykjavik": "IS",
    "Europe/Amsterdam": "NL",
    "Europe/Athens": "GR",
    "Europe/Berlin": "DE",
    "Europe/Bratislava": "SK",
    "Europe/Brussels": "BE",
    "Europe/Bucharest": "RO",
    "Europe/Budapest": "HU",
    "Europe/Busingen": "DE",
    "Europe/Copenhagen": "DK",
    "Europe/Dublin": "IE",
    "Europe/Gibraltar": "GI",
    "Europe/Guernsey": "GG",
    "Europe/Helsinki": "FI",
    "Europe/Isle_of_Man": "IM",
    "Europe/Jersey": "JE",
    "Europe/Lisbon": "PT",
    "Europe/Ljubljana": "SI",
    "Europe/London": "GB",
    "Europe/Luxembourg": "LU",
    "Europe/Madrid": "ES",
    "Europe/Malta": "MT",
    "Europe/Mariehamn": "AX",
    "Europe/Oslo": "NO",
    "Europe/Paris": "FR",
    "Europe/Prague": "CZ",
    "Europe/Riga": "LV",
    "Europe/Rome": "IT",
    "Europe/Sofia": "BG",
    "Europe/Stockholm": "SE",
    "Europe/Tallinn": "EE",
    "Europe/Vaduz": "LI",
    "Europe/Vienna": "AT",
    "Europe/Vilnius": "LT",
    "Europe/Warsaw": "PL",
    "Europe/Zagreb": "HR",
    "Indian/Mayotte": "YT",
    "Indian/Reunion": "RE",
    # backward (legacy names that still resolve)
    "Atlantic/Jan_Mayen": "SJ",
    "Eire": "IE",
    "Europe/Belfast": "GB",
    "Europe/Nicosia": "CY",
    "GB": "GB",
    "GB-Eire": "GB",
    "Iceland": "IS",
    "Poland": "PL",
    "Portugal": "PT",
}

#: Canonical zones of zone1970.tab whose principal country is outside but which also cover a
#: listed country, with the full country list. They classify as unclear.
MIXED_TIME_ZONES: dict[str, list[str]] = {
    "Africa/Abidjan": ["CI", "BF", "GH", "GM", "GN", "IS", "ML", "MR", "SH", "SL", "SN", "TG"],
    "Africa/Nairobi": ["KE", "DJ", "ER", "ET", "KM", "MG", "SO", "TZ", "UG", "YT"],
    "America/Puerto_Rico": [
        "PR", "AG", "CA", "AI", "AW", "BL", "BQ", "CW", "DM", "GD", "GP", "KN", "LC", "MF", "MS", "SX",
        "TT", "VC", "VG", "VI",
    ],
    "Asia/Dubai": ["AE", "OM", "RE", "SC", "TF"],
    "Europe/Belgrade": ["RS", "BA", "HR", "ME", "MK", "SI"],
    "Europe/Zurich": ["CH", "DE", "LI"],
}

#: Ids that name an offset or a wide region, not a place.
UNCLEAR_TIME_ZONES = [
    "CET", "EET", "Etc/GMT", "Etc/Greenwich", "Etc/UCT", "Etc/UTC", "Etc/Universal", "Etc/Zulu",
    "Factory", "GMT", "GMT+0", "GMT-0", "GMT0", "Greenwich", "MET", "UCT", "UTC", "Universal",
    "WET", "Zulu",
]
#: Fixed-offset ids such as Etc/GMT-1 and the custom ids Android reports, such as GMT+01:00.
UNCLEAR_TIME_ZONE_PATTERN = r"^(?:Etc/.*|(?:GMT|UTC)[+-][0-9]{1,2}(?::?[0-9]{2})?)$"
#: An unlisted id of this shape is a place outside the listed countries.
AREA_LOCATION_PATTERN = r"^(?:Africa|America|Antarctica|Arctic|Asia|Atlantic|Australia|Europe|Indian|Pacific)/[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+)?$"

_UNCLEAR_TZ_RE = re.compile(UNCLEAR_TIME_ZONE_PATTERN, re.ASCII)
_AREA_RE = re.compile(AREA_LOCATION_PATTERN, re.ASCII)
_ALPHA2_RE = re.compile(r"^[A-Z]{2}$", re.ASCII)


def classify_country(value: str | None) -> str:
    if value is None:
        return "absent"
    v = value.strip().upper()
    if v in ABSENT_COUNTRY_VALUES:
        return "absent"
    if v in IN_COUNTRIES:
        return "in"
    if _ALPHA2_RE.match(v):
        return "out"
    return "unclear"


def classify_time_zone(tz: str | None) -> str:
    if tz is None:
        return "absent"
    t = tz.strip()
    if not t:
        return "absent"
    if t in TIME_ZONES:
        return "in" if TIME_ZONES[t] in IN_COUNTRIES else "out"
    if t in MIXED_TIME_ZONES:
        return "unclear"
    if t in UNCLEAR_TIME_ZONES or _UNCLEAR_TZ_RE.match(t):
        return "unclear"
    if _AREA_RE.match(t):
        return "out"
    return "unclear"


SIGNALS = ("locale", "sim", "network", "time_zone")


def verdict(signals: dict) -> dict:
    """Classify every signal and give the verdict."""
    classes = {
        "locale": classify_country(signals.get("locale")),
        "sim": classify_country(signals.get("sim")),
        "network": classify_country(signals.get("network")),
        "time_zone": classify_time_zone(signals.get("time_zone")),
    }
    available = [c for c in classes.values() if c != "absent"]
    if "in" in available:
        result = "consent_required"
    elif len(available) >= 2 and all(c == "out" for c in available):
        result = "default_on"
    else:
        result = "ask"
    return {"classes": classes, "verdict": result}


def build_regions() -> dict:
    return {
        "schema": "flightrisk-diag-regions/1",
        "source": "IANA tz database 2026f (https://www.iana.org/time-zones): zone.tab, backward, zone1970.tab",
        "doc": __doc__.strip(),
        "countries": {
            "eu": EU,
            "eu_regions": EU_REGIONS,
            "eea": EEA,
            "uk": UK,
            "uk_related": UK_RELATED,
            "aliases": ALIASES,
        },
        "absent_country_values": ABSENT_COUNTRY_VALUES,
        "time_zones": dict(sorted(TIME_ZONES.items())),
        "mixed_time_zones": MIXED_TIME_ZONES,
        "unclear_time_zones": UNCLEAR_TIME_ZONES,
        "unclear_time_zone_pattern": UNCLEAR_TIME_ZONE_PATTERN,
        "area_location_pattern": AREA_LOCATION_PATTERN,
        "country_rule": "Trim and uppercase. Absent values: absent. Listed: in. Any other two letters: out. Anything else: unclear.",
        "time_zone_rule": (
            "Trim. Empty: absent. In time_zones: in when its country is listed. In mixed_time_zones, "
            "unclear_time_zones or matching unclear_time_zone_pattern: unclear. Matching "
            "area_location_pattern: out. Anything else: unclear."
        ),
    }


# Hand-authored inputs. The expected outputs come from verdict().
REGION_INPUTS: list[tuple[str, dict]] = [
    ("german phone at home", {"locale": "DE", "sim": "de", "network": "de", "time_zone": "Europe/Berlin"}),
    ("us phone at home", {"locale": "US", "sim": "us", "network": "us", "time_zone": "America/New_York"}),
    ("us iphone at home", {"locale": "US", "time_zone": "America/Chicago"}),
    ("us iphone in paris", {"locale": "US", "time_zone": "Europe/Paris"}),
    ("us android roaming in spain", {"locale": "US", "sim": "us", "network": "es", "time_zone": "America/New_York"}),
    ("uk sim only", {"sim": "gb"}),
    ("one outside signal is not enough", {"locale": "US"}),
    ("no signals", {}),
    ("all empty strings", {"locale": "", "sim": "", "network": "", "time_zone": ""}),
    ("unknown locale region and utc", {"locale": "ZZ", "time_zone": "UTC"}),
    ("signals disagree outside then unclear", {"locale": "US", "sim": "us", "time_zone": "Etc/GMT-1"}),
    ("android custom offset id", {"locale": "CA", "sim": "ca", "time_zone": "GMT+01:00"}),
    ("cet is unclear", {"locale": "CA", "time_zone": "CET"}),
    ("macro region locale", {"locale": "150", "time_zone": "America/Toronto"}),
    ("cldr eu locale", {"locale": "EU", "time_zone": "America/Toronto"}),
    ("lowercase and spaces", {"locale": " fr ", "time_zone": " Europe/Paris "}),
    ("reunion", {"locale": "FR", "time_zone": "Indian/Reunion"}),
    ("reunion time zone with english locale", {"locale": "US", "time_zone": "Indian/Reunion"}),
    ("guadeloupe sim", {"locale": "US", "sim": "gp", "network": "gp", "time_zone": "America/Guadeloupe"}),
    ("iceland", {"locale": "IS", "time_zone": "Atlantic/Reykjavik"}),
    ("liechtenstein time zone", {"locale": "CH", "time_zone": "Europe/Vaduz"}),
    ("swiss phone", {"locale": "CH", "sim": "ch", "network": "ch", "time_zone": "Europe/Zurich"}),
    ("swiss iphone", {"locale": "CH", "time_zone": "Europe/Zurich"}),
    ("norway", {"locale": "NO", "time_zone": "Europe/Oslo"}),
    ("svalbard", {"locale": "NO", "time_zone": "Arctic/Longyearbyen"}),
    ("jersey", {"locale": "GB", "time_zone": "Europe/Jersey"}),
    ("gibraltar", {"locale": "GI", "time_zone": "Europe/Gibraltar"}),
    ("legacy belfast id", {"locale": "US", "time_zone": "Europe/Belfast"}),
    ("legacy eire id", {"locale": "US", "time_zone": "Eire"}),
    ("cyprus", {"locale": "CY", "time_zone": "Asia/Nicosia"}),
    ("canaries", {"locale": "US", "time_zone": "Atlantic/Canary"}),
    ("serbia is unclear", {"locale": "RS", "sim": "rs", "time_zone": "Europe/Belgrade"}),
    ("dubai is unclear", {"locale": "AE", "sim": "ae", "network": "ae", "time_zone": "Asia/Dubai"}),
    ("kenya is unclear", {"locale": "KE", "time_zone": "Africa/Nairobi"}),
    ("monaco is outside", {"locale": "MC", "sim": "mc", "time_zone": "Europe/Monaco"}),
    ("switzerland locale with german sim", {"locale": "CH", "sim": "de", "time_zone": "Europe/Zurich"}),
    ("turkey", {"locale": "TR", "sim": "tr", "network": "tr", "time_zone": "Europe/Istanbul"}),
    ("russia europe zone", {"locale": "RU", "time_zone": "Europe/Moscow"}),
    ("japan", {"locale": "JP", "sim": "jp", "network": "jp", "time_zone": "Asia/Tokyo"}),
    ("brazil", {"locale": "BR", "time_zone": "America/Sao_Paulo"}),
    ("three letter code is unclear", {"locale": "DEU", "time_zone": "America/Chicago"}),
    ("legacy single word is unclear", {"locale": "JP", "time_zone": "Japan"}),
    ("nonsense time zone", {"locale": "US", "time_zone": "Mars/Olympus"}),
    ("network placeholder", {"locale": "US", "network": "--", "time_zone": "America/Denver"}),
    ("eu sim in us", {"locale": "US", "sim": "it", "network": "us", "time_zone": "America/Los_Angeles"}),
    ("greek el alias", {"locale": "EL", "time_zone": "Asia/Tokyo"}),
]


def build_region_cases() -> dict:
    cases = []
    for name, signals in REGION_INPUTS:
        out = verdict(signals)
        cases.append({"name": name, "signals": {k: signals[k] for k in SIGNALS if k in signals}, **out})
    return {"schema": "flightrisk-diag-region-cases/1", "doc": "Missing signal keys are absent (null).", "cases": cases}


OUTPUTS = {"regions.json": build_regions, "region_cases.json": build_region_cases}
