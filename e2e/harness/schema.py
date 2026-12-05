"""Validator for the flightrisk-e2e-report/1 report (E2E plan section 5).

Hand-written so the harness needs no extra dependency. validate_report returns a list of
error strings; an empty list means the report is valid.
"""
from __future__ import annotations

SCHEMA_ID = "flightrisk-e2e-report/1"

KINDS = (
    "crash", "anr_or_hang", "uncaught_exception", "error_ui",
    "assertion", "timeout_or_stuck", "safety", "cosmetic",
)
SOURCES = ("journey", "crawler", "monkey")
CLASSIFICATIONS = ("consistent", "flaky", "unknown")
PLATFORMS = ("android", "ios")

_RUN_REQUIRED = ("run_id", "trigger", "git_sha", "started_at")
_DEVICE_REQUIRED = ("platform", "os_version", "model")
_APP_REQUIRED = ("id", "version_name", "build", "variant")
_SUMMARY_REQUIRED = ("journeys", "passed", "failed", "flaky")
_FINDING_REQUIRED = (
    "fingerprint", "kind", "journey", "source", "attempts", "failures",
    "classification", "timestamp", "error", "steps", "repro", "evidence",
)


def _need(obj, keys, where, errors):
    if not isinstance(obj, dict):
        errors.append(f"{where}: expected an object")
        return False
    for key in keys:
        if key not in obj:
            errors.append(f"{where}: missing '{key}'")
    return True


def validate_finding(f, where="finding"):
    errors = []
    if not _need(f, _FINDING_REQUIRED, where, errors):
        return errors
    fp = f.get("fingerprint")
    if "fingerprint" in f and not (
        isinstance(fp, str) and len(fp) == 12 and all(c in "0123456789abcdef" for c in fp)
    ):
        errors.append(f"{where}: fingerprint must be 12 lowercase hex digits")
    if "kind" in f and f["kind"] not in KINDS:
        errors.append(f"{where}: unknown kind {f['kind']!r}")
    if "source" in f and f["source"] not in SOURCES:
        errors.append(f"{where}: unknown source {f['source']!r}")
    if "classification" in f and f["classification"] not in CLASSIFICATIONS:
        errors.append(f"{where}: unknown classification {f['classification']!r}")
    for key in ("attempts", "failures"):
        if key in f and (not isinstance(f[key], int) or isinstance(f[key], bool) or f[key] < 0):
            errors.append(f"{where}: '{key}' must be a non-negative integer")
    if isinstance(f.get("attempts"), int) and isinstance(f.get("failures"), int):
        if f["failures"] > f["attempts"]:
            errors.append(f"{where}: failures exceed attempts")
    if "error" in f and _need(f["error"], ("message",), f"{where}.error", errors):
        if not isinstance(f["error"].get("message"), str):
            errors.append(f"{where}.error: 'message' must be a string")
    if "steps" in f:
        if not isinstance(f["steps"], list):
            errors.append(f"{where}: 'steps' must be a list")
        else:
            for i, step in enumerate(f["steps"]):
                if not isinstance(step, dict) or "n" not in step or "action" not in step:
                    errors.append(f"{where}.steps[{i}]: needs 'n' and 'action'")
    if "repro" in f:
        _need(f["repro"], ("command",), f"{where}.repro", errors)
    if "evidence" in f and not isinstance(f["evidence"], dict):
        errors.append(f"{where}: 'evidence' must be an object")
    return errors


def validate_report(report):
    errors = []
    if not isinstance(report, dict):
        return ["report: expected an object"]
    if report.get("schema") != SCHEMA_ID:
        errors.append(f"report: schema must be {SCHEMA_ID!r}")
    _need(report.get("run"), _RUN_REQUIRED, "run", errors)
    if _need(report.get("device"), _DEVICE_REQUIRED, "device", errors):
        if report["device"].get("platform") not in PLATFORMS:
            errors.append("device: platform must be 'android' or 'ios'")
    _need(report.get("app"), _APP_REQUIRED, "app", errors)
    _need(report.get("summary"), _SUMMARY_REQUIRED, "summary", errors)
    findings = report.get("findings")
    if not isinstance(findings, list):
        errors.append("report: 'findings' must be a list")
    else:
        for i, f in enumerate(findings):
            errors.extend(validate_finding(f, f"findings[{i}]"))
    return errors
