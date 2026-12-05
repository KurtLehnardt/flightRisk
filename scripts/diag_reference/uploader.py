"""The uploader as a deterministic simulation (plan section 8.2, "Uploader").

The real uploader runs on a background, low-priority executor and wakes on a timer. Its decisions
are made at ``tick(now)``; the vectors drive it with explicit times so both platforms can replay
them with a fake clock.

* Sharing is ``on``, ``off`` or ``pending``. Only ``on`` queues records for upload. Records
  submitted while pending or off are never uploaded later.
* Each sink has its own queue. A record's size is its canonical JSON bytes plus 1 for the line
  break. When a queue holds more than ``upload_queue_bytes``, the oldest records not in flight are
  evicted.
* At a tick, a sink with nothing in flight and ``now >= next_allowed`` takes the eligible records
  in queue order (while the mission is flying, error records only). It cuts a batch of at most
  ``batch_max_records`` records and ``batch_max_bytes`` bytes (always at least one record). It
  sends when the batch is full (it hit a limit, or more eligible records remain) or when the
  oldest eligible record is at least ``batch_max_age_ms`` old. Nothing is sent while today's
  uploaded bytes (UTC day of the wall clock) are at or over ``daily_upload_cap_bytes``.
* A response: 2xx accepts the batch (its bytes count towards today), 429 and 503 retry after
  ``Retry-After`` when it parses (delta seconds, or an IMF-fixdate minus now, at least 0, at most
  ``retry_after_max_ms``) and otherwise after the backoff, 408 and other 5xx and network errors
  retry after the backoff, and anything else rejects and drops the batch. After a success or a
  rejection, ``next_allowed = max(sent_at + sink_min_interval_ms, now)`` and the attempt count
  resets. After a failure the attempt count grows and
  ``next_allowed = max(now + delay, sent_at + sink_min_interval_ms)``.
* Backoff for attempt n: ``d = min(backoff_max_ms, backoff_base_ms * 2^min(n - 1, 20))``, then
  ``delay = d / 2 + floor(r * (d - d / 2))`` in integer milliseconds, with ``r`` in [0, 1) from the
  case's ``rand`` list, consumed in order (not consumed when Retry-After is used).
* Opt-out cancels in-flight requests, purges every queue and calls ``disable(purge = true)`` on
  every sink. Opt-in enables the sinks; only later records upload.
"""

from __future__ import annotations

import calendar
import re

from .constants import CONSTANTS

_IMF_RE = re.compile(
    r"^(Mon|Tue|Wed|Thu|Fri|Sat|Sun), ([0-9]{2}) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) "
    r"([0-9]{4}) ([0-9]{2}):([0-9]{2}):([0-9]{2}) GMT$",
    re.ASCII,
)
_MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
_DAYS_IN_MONTH = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
DAY_MS = 86_400_000


def parse_retry_after(value: str | None, now: int, cap: int = CONSTANTS["retry_after_max_ms"]) -> int | None:
    """Milliseconds to wait, or None when the header is missing or unreadable."""
    if value is None:
        return None
    v = value.strip()
    if re.fullmatch(r"[0-9]+", v, re.ASCII):
        if len(v) > 7:
            return cap
        return min(int(v) * 1000, cap)
    m = _IMF_RE.match(v)
    if not m:
        return None
    day, mon, year, hh, mm, ss = int(m.group(2)), _MONTHS.index(m.group(3)), int(m.group(4)), int(m.group(5)), int(m.group(6)), int(m.group(7))
    if not (1 <= day <= _DAYS_IN_MONTH[mon] and hh <= 23 and mm <= 59 and ss <= 59):
        return None
    if mon == 1 and day == 29 and not calendar.isleap(year):
        return None
    at = calendar.timegm((year, mon + 1, day, hh, mm, ss, 0, 0, 0)) * 1000
    return min(max(at - now, 0), cap)


def backoff(attempt: int, r: float, c: dict = CONSTANTS) -> int:
    d = min(c["backoff_max_ms"], c["backoff_base_ms"] * (2 ** min(attempt - 1, 20)))
    half = d // 2
    return half + int(r * (d - half))


def classify(status: int | None) -> str:
    if status is None:
        return "retry"
    if 200 <= status <= 299:
        return "ok"
    if status in (429, 503):
        return "retry_after"
    if status == 408 or 500 <= status <= 599:
        return "retry"
    return "reject"


class _Sink:
    def __init__(self, name: str):
        self.name = name
        self.queue: list[dict] = []
        self.inflight: dict | None = None
        self.next_allowed = 0
        self.attempt = 0


class Uploader:
    def __init__(self, sinks: list[str], sharing: str, rand: list[float], overrides: dict | None = None):
        self.c = dict(CONSTANTS)
        self.c.update(overrides or {})
        self.sinks = [_Sink(n) for n in sinks]
        self.sharing = sharing
        self.flying = False
        self.next_id = 1
        self.rand = list(rand)
        self.day = 0
        self.bytes_today = 0
        self.out: list[dict] = []

    def _sink(self, name: str) -> _Sink:
        return next(s for s in self.sinks if s.name == name)

    def _roll(self, t: int) -> None:
        if t // DAY_MS != self.day:
            self.day = t // DAY_MS
            self.bytes_today = 0

    def submit(self, t: int, lvl: str, size: int, n: int) -> None:
        for _ in range(n):
            rid = self.next_id
            self.next_id += 1
            if self.sharing != "on":
                continue
            for s in self.sinks:
                s.queue.append({"id": rid, "lvl": lvl, "line": size + 1, "t": t})
        if self.sharing != "on":
            return
        for s in self.sinks:
            inflight = {r["id"] for r in s.inflight["records"]} if s.inflight else set()
            total = sum(r["line"] for r in s.queue)
            evicted = 0
            i = 0
            while total > self.c["upload_queue_bytes"] and i < len(s.queue):
                if s.queue[i]["id"] in inflight:
                    i += 1
                    continue
                total -= s.queue[i]["line"]
                del s.queue[i]
                evicted += 1
            if evicted:
                self.out.append({"t": t, "out": "drop", "sink": s.name, "reason": "evicted", "count": evicted})

    def tick(self, t: int) -> None:
        self._roll(t)
        for s in self.sinks:
            if s.inflight is not None or t < s.next_allowed:
                continue
            if self.bytes_today >= self.c["daily_upload_cap_bytes"]:
                continue
            eligible = [r for r in s.queue if not self.flying or r["lvl"] == "e"]
            if not eligible:
                continue
            batch, total = [], 0
            for r in eligible:
                if batch and (len(batch) >= self.c["batch_max_records"] or total + r["line"] > self.c["batch_max_bytes"]):
                    break
                batch.append(r)
                total += r["line"]
            full = len(batch) < len(eligible) or len(batch) >= self.c["batch_max_records"]
            if not full and t - eligible[0]["t"] < self.c["batch_max_age_ms"]:
                continue
            s.inflight = {"records": batch, "bytes": total, "sent_at": t}
            self.out.append({"t": t, "out": "send", "sink": s.name, "first": batch[0]["id"], "count": len(batch), "bytes": total})

    def _settle(self, t: int, s: _Sink, status: int | None, retry_after: str | None) -> None:
        self._roll(t)
        b = s.inflight
        if b is None:
            raise ValueError("no request in flight for " + s.name)
        s.inflight = None
        kind = classify(status)
        paced = b["sent_at"] + self.c["sink_min_interval_ms"]
        if kind in ("ok", "reject"):
            ids = {r["id"] for r in b["records"]}
            s.queue = [r for r in s.queue if r["id"] not in ids]
            s.attempt = 0
            s.next_allowed = max(paced, t)
            if kind == "ok":
                self.bytes_today += b["bytes"]
                self.out.append({"t": t, "out": "ok", "sink": s.name, "count": len(ids)})
            else:
                self.out.append({"t": t, "out": "drop", "sink": s.name, "reason": "rejected", "count": len(ids)})
            return
        s.attempt += 1
        delay = parse_retry_after(retry_after, t, self.c["retry_after_max_ms"]) if kind == "retry_after" else None
        if delay is None:
            delay = backoff(s.attempt, self.rand.pop(0), self.c)
        s.next_allowed = max(t + delay, paced)
        self.out.append({"t": t, "out": "retry_at", "sink": s.name, "attempt": s.attempt, "at": s.next_allowed})

    def response(self, t: int, sink: str, status: int, retry_after: str | None = None) -> None:
        self._settle(t, self._sink(sink), status, retry_after)

    def network_error(self, t: int, sink: str) -> None:
        self._settle(t, self._sink(sink), None, None)

    def share(self, t: int, on: bool) -> None:
        if on:
            if self.sharing != "on":
                self.sharing = "on"
                for s in self.sinks:
                    self.out.append({"t": t, "out": "enable", "sink": s.name})
            return
        self.sharing = "off"
        for s in self.sinks:
            if s.inflight is not None:
                self.out.append({"t": t, "out": "cancel", "sink": s.name})
                s.inflight = None
            self.out.append({"t": t, "out": "purge", "sink": s.name, "records": len(s.queue)})
            s.queue = []
            s.attempt = 0
            s.next_allowed = 0
            self.out.append({"t": t, "out": "disable", "sink": s.name, "purge": True})

    def set_flying(self, t: int, on: bool) -> None:
        self.flying = on


def run_step(up: Uploader, st: dict) -> None:
    op, t = st["op"], st["t"]
    if op == "submit":
        up.submit(t, st["lvl"], st["bytes"], st.get("n", 1))
    elif op == "tick":
        up.tick(t)
    elif op == "response":
        up.response(t, st["sink"], st["status"], st.get("retry_after"))
    elif op == "network_error":
        up.network_error(t, st["sink"])
    elif op == "share":
        up.share(t, st["on"])
    elif op == "flying":
        up.set_flying(t, st["on"])
    else:
        raise ValueError(op)


def run_case(case: dict) -> list[dict]:
    up = Uploader(case["sinks"], case["sharing"], case.get("rand", []), case.get("constants"))
    for st in case["steps"]:
        run_step(up, st)
    return up.out


S = "sentry"
G = "grafana"


def _sub(t, n=1, lvl="i", size=99):
    return {"t": t, "op": "submit", "lvl": lvl, "bytes": size, "n": n}


def _tick(t):
    return {"t": t, "op": "tick"}


def _resp(t, status, sink=S, retry_after=None):
    st = {"t": t, "op": "response", "sink": sink, "status": status}
    if retry_after is not None:
        st["retry_after"] = retry_after
    return st


def _backoff_case() -> dict:
    """Ten network errors in a row, each retried as soon as allowed, then a success."""
    rand = [0.5, 0.0, 0.75, 0.5, 0.25, 0.5, 0.5, 0.5, 0.5, 0.999]
    steps = [_sub(0), _tick(30_000)]
    sim = Uploader([S], "on", rand)
    for st in steps:
        run_step(sim, st)
    t = 30_010
    for _ in range(len(rand)):
        err = {"t": t, "op": "network_error", "sink": S}
        steps.append(err)
        run_step(sim, err)
        at = sim.out[-1]["at"]
        steps.append(_tick(at))
        run_step(sim, steps[-1])
        t = at + 10
    steps.append(_resp(t, 200))
    return {"name": "backoff with jitter grows to the cap", "sinks": [S], "sharing": "on", "rand": rand, "steps": steps}


CASES = [
    {"name": "batch sent when the oldest record is 30 s old", "sinks": [S], "sharing": "on",
     "steps": [_sub(0, 5, size=299), _tick(10_000), _tick(29_999), _tick(30_000), _resp(30_100, 200), _tick(60_000)]},
    {"name": "full batch by count, then pacing", "sinks": [S], "sharing": "on",
     "steps": [_sub(0, 250), _tick(1), _resp(2, 200), _tick(5_000), _tick(10_001), _tick(30_000)]},
    {"name": "full batch by bytes", "sinks": [S], "sharing": "on",
     "steps": [_sub(0, 70, size=4000), _tick(1), _resp(50, 204), _tick(10_001), _tick(30_000)]},
    _backoff_case(),
    {"name": "retry-after seconds on 429", "sinks": [S], "sharing": "on",
     "steps": [_sub(0), _tick(30_000), _resp(30_100, 429, retry_after="120"), _tick(150_099), _tick(150_100)]},
    {"name": "retry-after http date on 503", "sinks": [S], "sharing": "on",
     "steps": [_sub(1_700_000_000_000), _tick(1_700_000_030_000),
               _resp(1_700_000_030_000, 503, retry_after="Tue, 14 Nov 2023 22:14:20 GMT"), _tick(1_700_000_060_000)]},
    {"name": "retry-after date in the past waits for pacing only", "sinks": [S], "sharing": "on",
     "steps": [_sub(1_700_000_000_000), _tick(1_700_000_030_000),
               _resp(1_700_000_031_000, 503, retry_after="Tue, 14 Nov 2023 22:00:00 GMT")]},
    {"name": "retry-after is ignored on 500", "sinks": [S], "sharing": "on", "rand": [0.5],
     "steps": [_sub(0), _tick(30_000), _resp(30_100, 500, retry_after="1")]},
    {"name": "unreadable retry-after falls back to the backoff", "sinks": [S], "sharing": "on", "rand": [0.0, 0.0, 0.0, 0.0],
     "steps": [_sub(0), _tick(30_000), _resp(30_100, 429, retry_after="soon"), _tick(40_000),
               _resp(40_001, 503, retry_after="-5"), _tick(50_000), _resp(50_001, 503, retry_after="Tuesday, 14-Nov-23 22:14:20 GMT"),
               _tick(70_001), _resp(70_002, 503, retry_after="Mon, 31 Feb 2026 00:00:00 GMT")]},
    {"name": "retry-after is capped at one hour", "sinks": [S], "sharing": "on",
     "steps": [_sub(0), _tick(30_000), _resp(30_000, 429, retry_after="99999"), _tick(40_000)]},
    {"name": "4xx rejects and drops the batch", "sinks": [S], "sharing": "on",
     "steps": [_sub(0, 3), _tick(30_000), _resp(30_100, 400), _tick(70_000), _sub(70_000), _tick(100_000), _resp(100_001, 413)]},
    {"name": "408 retries", "sinks": [S], "sharing": "on", "rand": [0.5],
     "steps": [_sub(0), _tick(30_000), _resp(30_100, 408), _tick(40_000), _resp(40_001, 201)]},
    {"name": "flying uploads errors only", "sinks": [S], "sharing": "on",
     "steps": [{"t": 0, "op": "flying", "on": True}, _sub(0, 3, "i"), _sub(0, 2, "e"), _sub(0, 1, "d"),
               _tick(30_000), _resp(30_001, 200), _tick(60_000), {"t": 70_000, "op": "flying", "on": False},
               _tick(70_000), _resp(70_001, 200)]},
    {"name": "opt-out cancels, purges and disables", "sinks": [S, G], "sharing": "on",
     "steps": [_sub(0, 10), _tick(30_000), _resp(30_001, 200, sink=G), _sub(30_002, 2), {"t": 30_005, "op": "share", "on": False},
               _sub(31_000, 5), _tick(70_000), _tick(100_000)]},
    {"name": "nothing queued before the answer", "sinks": [S], "sharing": "pending",
     "steps": [_sub(0, 5), {"t": 1_000, "op": "share", "on": True}, _sub(1_000, 2), _tick(30_000), _tick(31_000)]},
    {"name": "declining at the prompt sends nothing", "sinks": [S], "sharing": "pending",
     "steps": [_sub(0, 5), {"t": 1_000, "op": "share", "on": False}, _sub(2_000, 5), _tick(40_000)]},
    {"name": "opting back in uploads only new records", "sinks": [S], "sharing": "off",
     "steps": [_sub(0, 4), {"t": 1_000, "op": "share", "on": True}, _sub(1_000, 1), _tick(31_000)]},
    {"name": "sinks are independent", "sinks": [S, G], "sharing": "on",
     "steps": [_sub(0, 3), _tick(30_000), _resp(30_010, 200), _resp(30_020, 503, sink=G, retry_after="30"),
               _sub(40_000, 1), _tick(59_000), _tick(60_020), _tick(70_000)]},
    {"name": "daily cap holds until the next utc day", "sinks": [S], "sharing": "on", "constants": {"daily_upload_cap_bytes": 1000},
     "steps": [_sub(0, 10), _tick(30_000), _resp(30_001, 200), _sub(40_000, 5), _tick(70_001), _tick(86_399_999), _tick(86_400_000)]},
    {"name": "queue ring evicts the oldest records not in flight", "sinks": [S], "sharing": "on", "constants": {"upload_queue_bytes": 1000},
     "steps": [_sub(0, 12), _tick(30_000), _sub(30_001, 3), _resp(30_002, 200), _tick(60_001)]},
]


def build_uploader_cases() -> dict:
    retry_after = []
    now = 1_700_000_000_000
    for v in ["0", "1", "120", "3600", "3601", "99999999", " 30 ", "1.5", "-5", "", "soon",
              "Tue, 14 Nov 2023 22:14:20 GMT", "Tue, 14 Nov 2023 22:13:20 GMT", "Tue, 14 Nov 2023 23:13:21 GMT",
              "Tuesday, 14-Nov-23 22:14:20 GMT", "Tue Nov 14 22:14:20 2023", "Mon, 31 Feb 2026 00:00:00 GMT",
              "Thu, 29 Feb 2024 00:00:00 GMT", "Wed, 29 Feb 2023 00:00:00 GMT", "Tue, 14 Nov 2023 22:14:20 UTC"]:
        retry_after.append({"value": v, "now": now, "expect_ms": parse_retry_after(v, now)})
    backoffs = [{"attempt": a, "r": r, "expect_ms": backoff(a, r)} for a, r in
                [(1, 0.0), (1, 0.5), (1, 0.999), (2, 0.25), (3, 0.75), (8, 0.5), (9, 0.0), (9, 0.5), (40, 0.5), (1000, 0.125)]]
    statuses = [{"status": s, "expect": classify(s)} for s in [200, 201, 204, 299, 301, 400, 401, 403, 404, 408, 413, 429, 500, 502, 503, 504, 599, None]]
    cases = [{**c, "expect": run_case(c)} for c in CASES]
    return {
        "schema": "flightrisk-diag-uploader-cases/1",
        "doc": __doc__.strip(),
        "retry_after_cases": retry_after,
        "backoff_cases": backoffs,
        "status_cases": statuses,
        "cases": cases,
    }


OUTPUTS = {"uploader_cases.json": build_uploader_cases}
