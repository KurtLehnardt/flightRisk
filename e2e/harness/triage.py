"""Triage engine (E2E plan section 6): maps a finding to a priority and labels.

Rules come from e2e/triage.yml. A rule combines its conditions with AND, or with OR when it sets
"match: any". A condition is a one-key mapping; the key is a finding field and the value is a
scalar or a list of accepted values. First match wins, except rules with priority "inherit":
those only add their labels, and the priority comes from the first other matching rule.
"""
from __future__ import annotations

import os

import yaml

DEFAULT_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "triage.yml")

BASE_LABELS = ("bug", "source: e2e")


def load_rules(path=DEFAULT_PATH):
    with open(path) as fh:
        data = yaml.safe_load(fh) or {}
    return data.get("rules") or []


def _cond_match(cond: dict, finding: dict) -> bool:
    for key, want in cond.items():
        have = finding.get(key)
        if isinstance(want, list):
            if have not in want:
                return False
        elif have != want:
            return False
    return True


def rule_matches(rule: dict, finding: dict) -> bool:
    conds = rule.get("conditions") or []
    if not conds:
        return False
    results = [_cond_match(c, finding) for c in conds]
    return any(results) if rule.get("match") == "any" else all(results)


def triage(finding: dict, platform: str, rules=None):
    """Return {"priority", "labels", "rule"} for one finding.

    `finding` is the report finding plus any context flags the rules test, for example
    release_smoke_only, crawler_lost and unclassified_dialog.
    """
    rules = load_rules() if rules is None else rules
    priority = None
    rule_name = None
    labels = list(BASE_LABELS) + [f"platform: {platform}"]
    for rule in rules:
        if not rule_matches(rule, finding):
            continue
        extras = rule.get("extra_labels") or []
        if rule.get("priority") == "inherit":
            for label in extras:
                if label not in labels:
                    labels.append(label)
            continue
        if priority is None:
            priority = rule["priority"]
            rule_name = rule.get("name")
            for label in extras:
                if label not in labels:
                    labels.append(label)
    if priority is None:
        priority = "medium"
        rule_name = "default"
    labels.insert(2, f"priority: {priority}")
    return {"priority": priority, "labels": labels, "rule": rule_name}


PRIORITY_ORDER = {"critical": 0, "high": 1, "medium": 2, "low": 3}


def priority_rank(priority: str) -> int:
    return PRIORITY_ORDER.get(priority, 9)
