"""Consent records, the first-launch screen choice, and the log detail level (plan sections 8.2, 8.4).

A consent record is ``{choice: on|off, source: default|prompt|settings, text_version, at}`` or
null before the first answer. ``screen()`` says what the app shows at launch and whether logs may
be queued for upload; ``apply()`` turns a user action into the new record and its effects.

Rules, in order:

1. No record: ``default_on`` shows the notice, the other verdicts show the prompt. Sharing is
   ``pending`` (nothing is queued for upload) until the user acknowledges or answers.
2. A record with choice ``off``: nothing is shown and sharing stays off. An opt-out is never
   re-asked; only Settings turns sharing back on. (ASSUMPTION: re-asking someone who said no
   would be nagging.)
3. A record with choice ``on`` and source ``default`` while the verdict is ``consent_required``
   or ``ask``: the prompt, sharing pending. A default never counts as consent once the region
   needs consent.
4. A record with choice ``on`` older than a material text version: ``consent_required`` and
   ``ask`` re-ask with the prompt; ``default_on`` re-shows the notice. Sharing is pending until
   the user answers or acknowledges.
5. Otherwise nothing is shown and sharing is on.

Any change to off has the opt-out effects: cancel in-flight uploads, purge the upload queue,
``disable(purge = true)`` on every sink, and a new diagnostics id. "Delete local data" also clears
the local ring and makes a new diagnostics id; it keeps the consent record (ASSUMPTION: the choice
is a setting, not data).
"""

from __future__ import annotations

from .constants import CONSTANTS, DETAIL_LEVELS, LEVEL_RANK

OFF_EFFECTS = ["cancel_uploads", "purge_queue", "disable_sinks", "rotate_id"]
ON_EFFECTS = ["enable_sinks"]
DELETE_EFFECTS = ["cancel_uploads", "purge_queue", "clear_local_ring", "rotate_id"]


def _material_since(record_version: int, text: dict) -> bool:
    return any(record_version < m <= text["current"] for m in text["material"])


def screen(record: dict | None, verdict: str, text: dict) -> dict:
    if record is None:
        return {"show": "notice" if verdict == "default_on" else "prompt", "sharing": "pending"}
    if record["choice"] == "off":
        return {"show": "none", "sharing": "off"}
    needs_consent = verdict in ("consent_required", "ask")
    if needs_consent and record["source"] == "default":
        return {"show": "prompt", "sharing": "pending"}
    if _material_since(record["text_version"], text):
        return {"show": "prompt" if needs_consent else "notice", "sharing": "pending"}
    return {"show": "none", "sharing": "on"}


ACTIONS = ("acknowledge", "share", "decline", "settings_on", "settings_off", "delete_local_data")


def apply(record: dict | None, action: str, now: int, text: dict) -> dict:
    """The record after ``action`` and the effects the app must carry out."""
    tv = text["current"]
    if action == "acknowledge":
        new = {"choice": "on", "source": "default", "text_version": tv, "at": now}
    elif action == "share":
        new = {"choice": "on", "source": "prompt", "text_version": tv, "at": now}
    elif action == "decline":
        new = {"choice": "off", "source": "prompt", "text_version": tv, "at": now}
    elif action == "settings_on":
        new = {"choice": "on", "source": "settings", "text_version": tv, "at": now}
    elif action == "settings_off":
        new = {"choice": "off", "source": "settings", "text_version": tv, "at": now}
    elif action == "delete_local_data":
        return {"record": record, "effects": DELETE_EFFECTS}
    else:
        raise ValueError(action)
    was_on = record is not None and record["choice"] == "on"
    if new["choice"] == "off":
        effects = OFF_EFFECTS
    elif not was_on:
        effects = ON_EFFECTS
    else:
        effects = []
    return {"record": new, "effects": effects}


def _rec(choice, source, tv, at=1_000):
    return {"choice": choice, "source": source, "text_version": tv, "at": at}


TEXT_V1 = {"current": 1, "material": [1]}
TEXT_V2_MATERIAL = {"current": 2, "material": [1, 2]}
TEXT_V2_MINOR = {"current": 2, "material": [1]}
TEXT_V3_MATERIAL_AT_2 = {"current": 3, "material": [1, 2]}

SCREEN_INPUTS = [
    ("first launch default on", None, "default_on", TEXT_V1),
    ("first launch consent required", None, "consent_required", TEXT_V1),
    ("first launch ask", None, "ask", TEXT_V1),
    ("acknowledged default", _rec("on", "default", 1), "default_on", TEXT_V1),
    ("shared after prompt", _rec("on", "prompt", 1), "consent_required", TEXT_V1),
    ("declined after prompt", _rec("off", "prompt", 1), "consent_required", TEXT_V1),
    ("opted out in settings, default region", _rec("off", "settings", 1), "default_on", TEXT_V1),
    ("default record, user moved into the eu", _rec("on", "default", 1), "consent_required", TEXT_V1),
    ("default record, region now unclear", _rec("on", "default", 1), "ask", TEXT_V1),
    ("settings opt in counts as consent in the eu", _rec("on", "settings", 1), "consent_required", TEXT_V1),
    ("material bump re-asks the eu", _rec("on", "prompt", 1), "consent_required", TEXT_V2_MATERIAL),
    ("material bump re-asks ask", _rec("on", "prompt", 1), "ask", TEXT_V2_MATERIAL),
    ("material bump re-shows the notice", _rec("on", "default", 1), "default_on", TEXT_V2_MATERIAL),
    ("material bump, settings opt in, default region", _rec("on", "settings", 1), "default_on", TEXT_V2_MATERIAL),
    ("minor bump shows nothing", _rec("on", "prompt", 1), "consent_required", TEXT_V2_MINOR),
    ("minor bump shows nothing, default region", _rec("on", "default", 1), "default_on", TEXT_V2_MINOR),
    ("material bump never re-asks an opt out", _rec("off", "prompt", 1), "consent_required", TEXT_V2_MATERIAL),
    ("material bump never notices an opt out", _rec("off", "settings", 1), "default_on", TEXT_V2_MATERIAL),
    ("record already at the material version", _rec("on", "prompt", 2), "consent_required", TEXT_V3_MATERIAL_AT_2),
    ("skipped a material version", _rec("on", "prompt", 1), "consent_required", TEXT_V3_MATERIAL_AT_2),
]

ACTION_INPUTS = [
    ("acknowledge the notice", None, "acknowledge", TEXT_V1),
    ("share at the prompt", None, "share", TEXT_V1),
    ("decline at the prompt", None, "decline", TEXT_V1),
    ("opt out in settings", _rec("on", "default", 1), "settings_off", TEXT_V1),
    ("opt back in from settings", _rec("off", "prompt", 1), "settings_on", TEXT_V1),
    ("re-ask answered share", _rec("on", "prompt", 1), "share", TEXT_V2_MATERIAL),
    ("re-ask answered decline", _rec("on", "prompt", 1), "decline", TEXT_V2_MATERIAL),
    ("re-shown notice acknowledged", _rec("on", "settings", 1), "acknowledge", TEXT_V2_MATERIAL),
    ("settings on while on", _rec("on", "prompt", 1), "settings_on", TEXT_V1),
    ("settings off while off", _rec("off", "prompt", 1), "settings_off", TEXT_V1),
    ("delete local data keeps the choice", _rec("on", "prompt", 1), "delete_local_data", TEXT_V1),
    ("delete local data before any choice", None, "delete_local_data", TEXT_V1),
]


def _level_rank_ok(threshold: str, lvl: str) -> bool:
    return LEVEL_RANK[lvl] >= LEVEL_RANK[threshold]


def effective_detail(build: str, chosen: str | None, chosen_at: int | None, now: int) -> str:
    """The detail in force: the user's choice, except Detailed reverts to the build default after 24 h."""
    default = CONSTANTS["default_detail"][build]
    if chosen is None:
        return default
    if chosen == "detailed" and chosen_at is not None and now - chosen_at >= CONSTANTS["detailed_revert_ms"]:
        return default
    return chosen


DAY = CONSTANTS["detailed_revert_ms"]
LEVEL_INPUTS = [
    ("release default", "release", None, None, 0),
    ("debug default", "debug", None, None, 0),
    ("release errors", "release", "errors", 0, 10 * DAY),
    ("release detailed fresh", "release", "detailed", 0, DAY - 1),
    ("release detailed reverts at 24 h", "release", "detailed", 0, DAY),
    ("debug detailed stays", "debug", "detailed", 0, 2 * DAY),
    ("debug normal stays", "debug", "normal", 0, 2 * DAY),
    ("debug errors stays", "debug", "errors", 0, 2 * DAY),
]


def build_consent_cases() -> dict:
    screens = [
        {"name": n, "record": r, "verdict": v, "text": t, "expect": screen(r, v, t)}
        for n, r, v, t in SCREEN_INPUTS
    ]
    actions = []
    for n, r, a, t in ACTION_INPUTS:
        out = apply(r, a, 5_000, t)
        actions.append({"name": n, "record": r, "action": a, "now": 5_000, "text": t, "expect": out})
    return {
        "schema": "flightrisk-diag-consent-cases/1",
        "doc": (
            "text.current is the shipped consent text version; text.material lists the versions that "
            "were material changes. A record is older than a material change when some m in material "
            "has record.text_version < m <= current."
        ),
        "screen_cases": screens,
        "action_cases": actions,
    }


def build_level_cases() -> dict:
    cases = []
    for n, build, chosen, at, now in LEVEL_INPUTS:
        detail = effective_detail(build, chosen, at, now)
        cases.append(
            {"name": n, "build": build, "chosen": chosen, "chosen_at": at, "now": now,
             "expect": {"detail": detail, "threshold": DETAIL_LEVELS[detail]}}
        )
    gates = []
    for threshold in ("d", "i", "e"):
        for lvl in ("d", "i", "e"):
            gates.append({"threshold": threshold, "lvl": lvl, "on": _level_rank_ok(threshold, lvl)})
    return {"schema": "flightrisk-diag-level-cases/1", "detail_cases": cases, "gate_cases": gates}


OUTPUTS = {"consent_cases.json": build_consent_cases, "level_cases.json": build_level_cases}
