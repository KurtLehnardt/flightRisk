"""Per-level token buckets and the once-a-minute drop report (plan section 8.2, "Volume").

Buckets count milli-tokens in integers so every platform gets the same answer: a bucket holds
``burst * 1000``, gains ``per_s`` milli-tokens per elapsed millisecond, and a record costs 1000.
Buckets start full. A clock that goes backwards adds nothing.

Drops are counted per level, and unknown fields dropped by the allowlist are counted as
``fields``. Before each operation the limiter checks the report window: when at least
``dropped_report_interval_ms`` passed since the window started, it emits a ``diag.dropped``
report if any count is non-zero, resets the counts and starts a new window at that time. The
report itself bypasses the buckets.
"""

from __future__ import annotations

from .constants import CONSTANTS, LEVELS

RATE = CONSTANTS["rate"]
INTERVAL = CONSTANTS["dropped_report_interval_ms"]


class RateLimiter:
    def __init__(self, t0: int):
        self.tokens = {lvl: RATE[lvl]["burst"] * 1000 for lvl in LEVELS}
        self.last = {lvl: t0 for lvl in LEVELS}
        self.counts = {"d": 0, "i": 0, "e": 0, "fields": 0}
        self.window_start = t0

    def _report(self, t: int):
        if t - self.window_start < INTERVAL:
            return None
        report = dict(self.counts) if any(self.counts.values()) else None
        self.counts = {"d": 0, "i": 0, "e": 0, "fields": 0}
        self.window_start = t
        return report

    def _refill(self, lvl: str, t: int) -> None:
        elapsed = t - self.last[lvl]
        if elapsed > 0:
            cap = RATE[lvl]["burst"] * 1000
            self.tokens[lvl] = min(cap, self.tokens[lvl] + elapsed * RATE[lvl]["per_s"])
            self.last[lvl] = t

    def submit(self, t: int, lvl: str, n: int) -> dict:
        report = self._report(t)
        self._refill(lvl, t)
        accepted = 0
        for _ in range(n):
            if self.tokens[lvl] >= 1000:
                self.tokens[lvl] -= 1000
                accepted += 1
            else:
                self.counts[lvl] += 1
        return {"accepted": accepted, "dropped": n - accepted, "report": report}

    def field_drops(self, t: int, n: int) -> dict:
        report = self._report(t)
        self.counts["fields"] += n
        return {"report": report}

    def tick(self, t: int) -> dict:
        return {"report": self._report(t)}


SCRIPTS = [
    ("debug burst then drops", [{"t": 0, "op": "submit", "lvl": "d", "n": 600}]),
    ("refill after 10 ms", [{"t": 0, "op": "submit", "lvl": "d", "n": 500}, {"t": 10, "op": "submit", "lvl": "d", "n": 2}]),
    ("info rate per second", [{"t": 0, "op": "submit", "lvl": "i", "n": 100}, {"t": 1000, "op": "submit", "lvl": "i", "n": 25}]),
    ("levels are independent", [{"t": 0, "op": "submit", "lvl": "e", "n": 60}, {"t": 0, "op": "submit", "lvl": "d", "n": 10}]),
    (
        "error accrues fractions",
        [
            {"t": 0, "op": "submit", "lvl": "e", "n": 50},
            {"t": 50, "op": "submit", "lvl": "e", "n": 1},
            {"t": 100, "op": "submit", "lvl": "e", "n": 1},
            {"t": 150, "op": "submit", "lvl": "e", "n": 1},
        ],
    ),
    ("refill stops at the burst", [{"t": 0, "op": "submit", "lvl": "e", "n": 50}, {"t": 100_000, "op": "submit", "lvl": "e", "n": 60}]),
    ("clock going backwards adds nothing", [{"t": 1000, "op": "submit", "lvl": "d", "n": 500}, {"t": 500, "op": "submit", "lvl": "d", "n": 1}]),
    (
        "report once a minute",
        [
            {"t": 0, "op": "submit", "lvl": "i", "n": 110},
            {"t": 30_000, "op": "tick"},
            {"t": 60_000, "op": "tick"},
            {"t": 120_000, "op": "tick"},
        ],
    ),
    (
        "unknown fields are reported",
        [{"t": 5, "op": "fields", "n": 3}, {"t": 60_000, "op": "submit", "lvl": "i", "n": 1}],
    ),
    (
        "quiet minute starts a new window",
        [
            {"t": 0, "op": "tick"},
            {"t": 60_000, "op": "tick"},
            {"t": 70_000, "op": "submit", "lvl": "d", "n": 501},
            {"t": 110_000, "op": "tick"},
            {"t": 120_000, "op": "tick"},
        ],
    ),
]


def run_script(steps: list[dict]) -> list[dict]:
    rl = RateLimiter(0)
    out = []
    for step in steps:
        if step["op"] == "submit":
            res = rl.submit(step["t"], step["lvl"], step["n"])
        elif step["op"] == "fields":
            res = rl.field_drops(step["t"], step["n"])
        else:
            res = rl.tick(step["t"])
        out.append(res)
    return out


def build_rate_cases() -> dict:
    return {
        "schema": "flightrisk-diag-rate-cases/1",
        "doc": __doc__.strip() + " Every case starts at t0 = 0 with full buckets; expect[i] answers steps[i].",
        "cases": [{"name": n, "steps": s, "expect": run_script(s)} for n, s in SCRIPTS],
    }


OUTPUTS = {"rate_cases.json": build_rate_cases}
