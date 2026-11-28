"""Tests for the E2E harness core: schema, fingerprint, redact, triage, filer and check_ids."""
import copy
import os
import sys

import pytest
import yaml

HARNESS = os.path.join(os.path.dirname(__file__), "..", "e2e", "harness")
sys.path.insert(0, HARNESS)

import check_ids  # noqa: E402
import file_issues  # noqa: E402
import fingerprint as fp  # noqa: E402
import redact  # noqa: E402
import schema  # noqa: E402
import triage  # noqa: E402

RULES = triage.load_rules()


def finding(**kw):
    f = {"fingerprint": "3f9a1c07b2d4", "kind": "assertion", "journey": "J06", "source": "journey",
         "attempts": 3, "failures": 3, "classification": "consistent", "timestamp": "2026-11-28T07:41:19Z",
         "error": {"message": "boom", "exception_class": None, "top_frames": []},
         "steps": [{"n": 1, "action": "tapOn", "target": "nav.ground", "result": "failed"}],
         "repro": {"command": "python e2e/harness/run_e2e.py --platform android --journey J06",
                   "flow": "e2e/maestro/flows/J06.yaml"},
         "evidence": {"log_tail": ["I x"]}}
    f.update(kw)
    return f


def report(*findings, platform="android"):
    return {"schema": schema.SCHEMA_ID,
            "run": {"run_id": "r1", "trigger": "schedule", "git_sha": "abc123", "started_at": "t", "seed": 1},
            "device": {"platform": platform, "os_version": "15", "model": "pixel"},
            "app": {"id": "com.flightrisk.app", "version_name": "0.1.0", "build": "1", "variant": "debug"},
            "summary": {"journeys": 1, "passed": 0, "failed": 1, "flaky": 0},
            "findings": list(findings)}


# schema
def test_schema_valid_and_invalid():
    assert schema.validate_report(report(finding())) == []
    bad = report(finding(kind="nope", fingerprint="xyz"))
    bad["schema"] = "other"
    errs = schema.validate_report(bad)
    assert any("schema" in e for e in errs) and any("kind" in e for e in errs)
    assert any("fingerprint" in e for e in errs)


# fingerprint
def test_fingerprint_stable_and_strips_volatile_parts():
    a = finding(kind="crash", error={"message": "m", "exception_class": "java.lang.NPE",
                                     "top_frames": ["com.flightrisk.A.run(A.kt:10)", "x.Y.z(Y.kt:3)",
                                                    "com.flightrisk.B$lambda$3.go(B.kt:99)"]})
    b = copy.deepcopy(a)
    b["error"]["top_frames"] = ["com.flightrisk.A.run(A.kt:55)", "com.flightrisk.B$lambda$7.go(B.kt:1)"]
    assert fp.fingerprint("android", a) == fp.fingerprint("android", b)
    assert len(fp.fingerprint("android", a)) == 12
    assert fp.fingerprint("android", a) != fp.fingerprint("ios", a)


def test_fingerprint_by_kind_and_extract():
    base = fp.fingerprint("ios", finding())
    assert fp.fingerprint("ios", finding(repro={"command": "c", "flow": "other.yaml"})) != base
    assert fp.fingerprint("android", finding(kind="safety", oracle="fleet.land_all")) != \
        fp.fingerprint("android", finding(kind="safety", oracle="other"))
    assert fp.fingerprint("android", finding(journey=None)) != fp.fingerprint("android", finding())
    assert fp.extract(f"t {fp.title_suffix('0123456789ab')}") == "0123456789ab"
    assert fp.extract("t", f"x\n{fp.body_marker('aaaaaaaaaaaa')}") == "aaaaaaaaaaaa"
    assert fp.extract("t", "b") is None


# redact
def test_redact_literals_and_patterns():
    text = "tok=SECRETVALUE Authorization: Bearer abc.def-123456 key sk-ant-abcdef123456 a.b@example.com"
    out = redact.redact(text, ["SECRETVALUE"])
    for leaked in ("SECRETVALUE", "abc.def-123456", "sk-ant-abcdef123456", "a.b@example.com"):
        assert leaked not in out
    assert redact.redact_obj({"k": ["x@y.io"]}) == {"k": [redact.REDACTED]}


# triage
@pytest.mark.parametrize("kw,prio", [
    (dict(kind="safety"), "critical"),
    (dict(kind="assertion", journey="J19"), "critical"),
    (dict(kind="assertion", journey="J35"), "critical"),
    (dict(kind="crash", journey="J06"), "high"),
    (dict(kind="assertion", journey="J01"), "high"),
    (dict(kind="assertion", journey="J24"), "medium"),
    (dict(kind="error_ui", journey="J24"), "medium"),
    (dict(kind="cosmetic", journey="J24"), "low"),
    (dict(kind="assertion", journey="J01", classification="flaky"), "low"),
])
def test_triage_priority(kw, prio):
    t = triage.triage(finding(**kw), "android", RULES)
    assert t["priority"] == prio
    assert {"bug", "source: e2e", "platform: android", f"priority: {prio}"} <= set(t["labels"])


def test_triage_labels_overlays():
    t = triage.triage(finding(kind="crash", release_smoke_only=True), "ios", RULES)
    assert t["priority"] == "high" and "area: release" in t["labels"]
    t = triage.triage(finding(kind="assertion", journey="J01", classification="flaky"), "ios", RULES)
    assert "e2e: flaky" in t["labels"]
    t = triage.triage(finding(kind="cosmetic", crawler_lost=True), "ios", RULES)
    assert "needs decision" in t["labels"]


# filer
def issue(n, f, state="OPEN", reason=None, comments=()):
    return {"number": n, "state": state, "stateReason": reason, "title": f"t {fp.title_suffix(f)}",
            "body": fp.body_marker(f), "comments": list(comments)}


def test_filer_create_comment_reopen_skip():
    new = finding(fingerprint="aaaaaaaaaaaa")
    openf = finding(fingerprint="bbbbbbbbbbbb")
    fixed = finding(fingerprint="cccccccccccc")
    np_ = finding(fingerprint="dddddddddddd")
    issues = [issue(1, "bbbbbbbbbbbb"), issue(2, "cccccccccccc", "CLOSED", "COMPLETED"),
              issue(3, "dddddddddddd", "CLOSED", "NOT_PLANNED")]
    plan = file_issues.plan_actions(report(new, openf, fixed, np_), issues, "2026-11-28", rules=RULES)
    kinds = sorted((a["kind"], a.get("number")) for a in plan["actions"])
    assert kinds == [("comment", 1), ("create", None), ("reopen", 2)]
    assert any("not planned" in s for s in plan["summary"])


def test_filer_once_per_day_and_sha():
    marker = file_issues.RUN_MARKER.format(sha="old", date="2026-11-28")
    same_day = issue(1, "bbbbbbbbbbbb", comments=[{"body": marker}])
    marker2 = file_issues.RUN_MARKER.format(sha="abc123", date="2026-11-01")
    same_sha = issue(2, "cccccccccccc", comments=[{"body": marker2}])
    r = report(finding(fingerprint="bbbbbbbbbbbb"), finding(fingerprint="cccccccccccc"))
    plan = file_issues.plan_actions(r, [same_day, same_sha], "2026-11-28", rules=RULES)
    assert plan["actions"] == [] and len(plan["summary"]) == 2


def test_filer_rate_limits_and_priority_order():
    fs = [finding(fingerprint=f"{i:012x}", kind="cosmetic", journey="J24") for i in range(7)]
    fs.append(finding(fingerprint="f" * 12, kind="safety"))
    plan = file_issues.plan_actions(report(*fs), [], "2026-11-28", rules=RULES)
    creates = [a for a in plan["actions"] if a["kind"] == "create"]
    assert len(creates) == 5 and creates[0]["fingerprint"] == "f" * 12
    assert len(plan["summary"]) == 3
    many = [issue(i, f"{i:012x}") for i in range(12)]
    fs = [finding(fingerprint=f"{i:012x}") for i in range(12)]
    plan = file_issues.plan_actions(report(*fs), many, "2026-11-28", rules=RULES)
    assert len(plan["actions"]) == 10


def test_filer_quarantine_and_flaky():
    q = [{"journey": "J06", "github_issue": 77, "expiry_date": "2027-01-01"}]
    plan = file_issues.plan_actions(report(finding()), [], "2026-11-28", quarantine=q, rules=RULES)
    assert [(a["kind"], a["number"]) for a in plan["actions"]] == [("comment", 77)]
    plan = file_issues.plan_actions(report(finding(classification="flaky")), [], "2026-11-28", rules=RULES)
    assert plan["actions"] == []


def test_filer_execute_uses_mock_gh_and_redacts():
    calls = []
    r = report(finding(error={"message": "bad TOPSECRET", "exception_class": None, "top_frames": []}))
    plan = file_issues.plan_actions(r, [], "2026-11-28", rules=RULES)
    file_issues.execute(plan, r, "2026-11-28", gh=lambda a, s=None: calls.append((a, s)), secrets=["TOPSECRET"])
    args, body = calls[0]
    assert args[:2] == ["issue", "create"] and "priority: high" not in args
    assert "TOPSECRET" not in " ".join(args) and "TOPSECRET" not in body
    assert "e2e-fingerprint: 3f9a1c07b2d4" in body


def test_filer_cli_dry_run(tmp_path, capsys):
    import json
    p = tmp_path / "r.json"
    p.write_text(json.dumps(report(finding())))
    assert file_issues.main(["--report", str(p)]) == 0
    assert "dry run" in capsys.readouterr().out


def test_file_guard():
    with pytest.raises(SystemExit):
        file_issues.guard_file_allowed({"device": {"physical": True}})
    with pytest.raises(SystemExit):
        file_issues.guard_file_allowed(report(), "hw.camera.back = webcam0\n")
    file_issues.guard_file_allowed(report(), "hw.camera.back = emulated\n")


# check_ids
def make_tree(tmp_path, ids, flows=None, files=()):
    (tmp_path / "e2e" / "ids").mkdir(parents=True)
    (tmp_path / "e2e" / "ids" / "a.yaml").write_text(yaml.safe_dump(ids))
    for rel, text in (flows or {}).items():
        p = tmp_path / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
    for rel, text in files:
        p = tmp_path / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
    return str(tmp_path)


def entry(**kw):
    e = {"android": True, "ios": True, "source": "src/A.kt"}
    e.update(kw)
    return e


def test_check_ids_repo_passes():
    assert check_ids.run() == []


def test_check_ids_merge_duplicates_and_both_apps(tmp_path):
    root = make_tree(tmp_path, {"ids": {"mission.fly": entry(ios=False), "nav.search": entry()}},
                     files=[("src/A.kt", "mission.fly nav.search")])
    (tmp_path / "e2e" / "ids" / "b.yaml").write_text(yaml.safe_dump({"ids": {"nav.search": entry()}}))
    errs = check_ids.run(root)
    assert any("mission.fly must be carried by both" in e for e in errs)
    assert any("already declared" in e for e in errs)
    assert check_ids.run(root, only="nav.") != [] and not any("mission" in e for e in check_ids.run(root, only="nav."))


def test_check_ids_diag_and_missing_source(tmp_path):
    root = make_tree(tmp_path, {"ids": {"diag.consent": entry(source="nope.kt", android=False)}})
    errs = check_ids.run(root)
    assert any("diag.consent" in e and "both" in e for e in errs)
    assert any("does not exist" in e for e in errs)


def test_check_ids_platform_grep(tmp_path):
    root = make_tree(tmp_path, {"ids": {"mission.tile.<n>": entry(), "nav.x": entry(source="src/B.kt")}},
                     files=[("src/A.kt", 'tag("mission.tile.$n")'), ("src/B.kt", "nothing")])
    errs = check_ids.run(root, platform="android")
    assert errs == ["e2e/ids/a.yaml: nav.x not found in its android sources"]
    assert check_ids.run(root, platform="android", only="mission.") == []


def test_check_ids_flow_lint(tmp_path):
    flow = "appId: x\n---\n- tapOn: \"Save\"\n- tapOn:\n    text: Go\n- tapOn:\n    id: mission.tile.3\n" \
           "- assertVisible:\n    id: unknown.thing\n"
    root = make_tree(tmp_path, {"ids": {"mission.tile.<n>": entry()},
                                "system_ui_subflows": ["e2e/maestro/subflows/picker.yaml"]},
                     flows={"e2e/maestro/flows/J1.yaml": flow,
                            "e2e/maestro/subflows/picker.yaml": "- tapOn: \"Allow\"\n"},
                     files=[("src/A.kt", "x")])
    errs = check_ids.run(root)
    assert any("bare-string tapOn ('Save')" in e for e in errs)
    assert any("text: selector" in e for e in errs)
    assert any("unknown.thing is not declared" in e for e in errs)
    assert not any("mission.tile.3" in e for e in errs)
    assert not any("picker" in e for e in errs)


def test_check_ids_cli(tmp_path, capsys):
    root = make_tree(tmp_path, {"ids": {}})
    assert check_ids.main(["--root", root]) == 0
    assert "ok" in capsys.readouterr().out
