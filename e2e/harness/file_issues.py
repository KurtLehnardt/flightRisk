"""Issue filer (E2E plan section 6). Dry run by default; gh is injected so tests mock it.

plan_actions() is pure: findings plus the existing issue list in, an ordered action list out.
Limits per run: 5 new issues and 10 comments, critical first. The rest go in the summary.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fingerprint as fpmod  # noqa: E402
import redact as redactmod  # noqa: E402
import schema  # noqa: E402
import triage as triagemod  # noqa: E402

MAX_NEW = 5
MAX_COMMENTS = 10
RUN_MARKER = "<!-- e2e-run: sha={sha} date={date} -->"


def _runs_in(issue):
    """(sha, date) pairs of earlier run comments on an issue."""
    out = []
    for c in issue.get("comments") or []:
        body = c.get("body", "") if isinstance(c, dict) else str(c)
        i = body.find("<!-- e2e-run:")
        if i < 0:
            continue
        part = body[i:].split("-->")[0]
        sha = part.split("sha=")[1].split()[0] if "sha=" in part else ""
        date = part.split("date=")[1].split()[0] if "date=" in part else ""
        out.append((sha, date))
    return out


def index_issues(issues):
    by_fp = {}
    for issue in issues:
        fp = fpmod.extract(issue.get("title", ""), issue.get("body", ""))
        if fp:
            by_fp.setdefault(fp, issue)
    return by_fp


def quarantine_issue(journey, quarantine, today):
    for q in quarantine or []:
        if q.get("journey") == journey and str(q.get("expiry_date", "9999")) >= today:
            return q.get("github_issue")
    return None


def plan_actions(report, issues, today, quarantine=(), rules=None, max_new=MAX_NEW,
                 max_comments=MAX_COMMENTS):
    """Return {"actions": [...], "summary": [...]}. Action kinds: create, comment, reopen."""
    platform = report["device"]["platform"]
    sha = report["run"]["git_sha"]
    by_fp = index_issues(issues)
    items = []
    for f in report.get("findings", []):
        t = triagemod.triage(f, platform, rules)
        items.append((triagemod.priority_rank(t["priority"]), f, t))
    items.sort(key=lambda x: x[0])
    actions, summary = [], []
    new = comments = 0
    for _, f, t in items:
        fp = f["fingerprint"]
        issue = by_fp.get(fp)
        q = quarantine_issue(f.get("journey"), quarantine, today)
        if issue is None and q is not None:
            issue = {"number": q, "state": "OPEN", "comments": [], "quarantine": True}
        if issue is None:
            if f.get("classification") == "flaky":
                summary.append(f"{fp}: flaky, not filed until it has an issue")
                continue
            if new >= max_new:
                summary.append(f"{fp}: over the new-issue limit, left for the next run")
                continue
            new += 1
            actions.append({"kind": "create", "fingerprint": fp,
                            "title": f"{f['error']['message'][:80]} {fpmod.title_suffix(fp)}",
                            "labels": t["labels"], "finding": f})
            continue
        state = (issue.get("state") or "").upper()
        reason = (issue.get("stateReason") or "").upper().replace(" ", "_")
        if state == "CLOSED" and reason == "NOT_PLANNED":
            summary.append(f"{fp}: matches issue #{issue['number']} closed as not planned, counted only")
            continue
        runs = _runs_in(issue)
        if state != "CLOSED":
            if any(s == sha for s, _ in runs) or any(d == today for _, d in runs):
                summary.append(f"{fp}: #{issue['number']} already commented for this sha or day")
                continue
        if comments >= max_comments:
            summary.append(f"{fp}: over the comment limit, left for the next run")
            continue
        comments += 1
        kind = "reopen" if state == "CLOSED" else "comment"
        actions.append({"kind": kind, "number": issue["number"], "fingerprint": fp,
                        "finding": f, "labels": t["labels"]})
    return {"actions": actions, "summary": summary}


def render_body(report, finding, secrets=()):
    run, dev, app = report["run"], report["device"], report["app"]
    fp = finding["fingerprint"]
    err = finding["error"]
    lines = [f"Summary: {finding['kind']} in {finding.get('journey') or 'explore'}: {err['message']}", ""]
    for s in finding.get("steps", []):
        lines.append(f"{s['n']}. {s['action']} {s.get('target', '')}".rstrip())
    lines += ["", f"Repro: `{finding['repro']['command']}`", ""]
    lines += ["| Field | Value |", "|---|---|",
              f"| App | {app['version_name']} ({app['build']}) |", f"| SHA | {run['git_sha']} |",
              f"| Platform | {dev['platform']} {dev['os_version']} |", f"| Device | {dev['model']} |",
              f"| Time | {finding['timestamp']} |", f"| Seed | {run.get('seed')} |", ""]
    if err.get("top_frames"):
        lines += ["```", *err["top_frames"], "```", ""]
    tail = (finding.get("evidence") or {}).get("log_tail") or []
    if tail:
        lines += ["```", *tail[:60], "```", ""]
    lines += [f"Repro rate: {finding['failures']}/{finding['attempts']}", "", fpmod.body_marker(fp)]
    return redactmod.redact("\n".join(lines), secrets)


def render_comment(report, finding, today, secrets=()):
    run = report["run"]
    text = (f"Reproduced on {run['git_sha']} ({run.get('workflow_run_url', 'local run')}), "
            f"repro rate {finding['failures']}/{finding['attempts']}.\n"
            + RUN_MARKER.format(sha=run["git_sha"], date=today))
    return redactmod.redact(text, secrets)


def _gh(args, stdin=None):
    return subprocess.run(["gh", *args], input=stdin, text=True, capture_output=True, check=True).stdout


def execute(plan, report, today, gh=_gh, secrets=()):
    """Apply the plan through `gh` (a callable taking an argument list and optional stdin)."""
    for a in plan["actions"]:
        f = a["finding"]
        if a["kind"] == "create":
            body = render_body(report, f, secrets)
            args = ["issue", "create", "--title", redactmod.redact(a["title"], secrets), "--body-file", "-"]
            for label in a["labels"]:
                args += ["--label", label]
            gh(args, body)
        else:
            if a["kind"] == "reopen":
                gh(["issue", "reopen", str(a["number"])])
            gh(["issue", "comment", str(a["number"]), "--body-file", "-"],
               render_comment(report, f, today, secrets))


def guard_file_allowed(report, avd_config_text=""):
    """--file refuses physical devices and an AVD whose back camera is a webcam."""
    if report.get("device", {}).get("physical"):
        raise SystemExit("refusing to file: report came from a physical device")
    for line in avd_config_text.splitlines():
        k, _, v = line.partition("=")
        if k.strip() == "hw.camera.back" and v.strip().startswith("webcam"):
            raise SystemExit("refusing to file: AVD back camera is a webcam")


def main(argv=None):
    import datetime
    import yaml
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--report", required=True)
    p.add_argument("--issues-json", help="saved `gh issue list` output; omit to call gh")
    p.add_argument("--quarantine", default=os.path.join(os.path.dirname(__file__), "..", "quarantine.yml"))
    p.add_argument("--avd-config", default="")
    p.add_argument("--file", action="store_true", help="really file; the default is a dry run")
    a = p.parse_args(argv)
    report = json.load(open(a.report))
    errs = schema.validate_report(report)
    if errs:
        print("\n".join(errs), file=sys.stderr)
        return 2
    if a.issues_json:
        issues = json.load(open(a.issues_json))
    elif a.file:
        issues = json.loads(_gh(["issue", "list", "--label", "source: e2e", "--state", "all", "--limit", "1000",
                                 "--json", "number,state,stateReason,title,body,comments"]))
    else:
        issues = []
    quarantine = (yaml.safe_load(open(a.quarantine)) or {}).get("quarantined") or []
    today = datetime.date.today().isoformat()
    plan = plan_actions(report, issues, today, quarantine)
    for act in plan["actions"]:
        print(act["kind"], act.get("number") or act.get("title"))
    for line in plan["summary"]:
        print("summary:", line)
    if a.file:
        guard_file_allowed(report, open(a.avd_config).read() if a.avd_config else "")
        execute(plan, report, today)
    else:
        print("dry run: nothing filed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
