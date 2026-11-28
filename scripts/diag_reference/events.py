"""The diagnostics event catalogue: every event name, its level and its allowed field names.

This is layer 1 of the scrubber (the allowlist): a field whose name is not listed for its event is
dropped and counted. Location fields carry ``"location": "lat"`` or ``"lon"`` so the precision
setting finds them by schema, never by guessing. No field name may match the deny list; the
vector tests enforce that.
"""

from __future__ import annotations

S, I, N, B, SL = "string", "int", "number", "bool", "string[]"


def _f(type_: str, doc: str, **extra) -> dict:
    out = {"type": type_, "doc": doc}
    out.update(extra)
    return out


#: Field names that the pipeline itself may add to any event.
META_FIELDS = {
    "_truncated": _f(B, "Set by the record cap when one or more field values were replaced."),
}

EVENTS: dict[str, dict] = {
    # User actions and code paths.
    "ui.action": {
        "level": "i",
        "doc": "Start and end of a user action opened by Diag.action; the record's cid is the action's id.",
        "fields": {
            "name": _f(S, "Action name, a code identifier such as mission.start."),
            "phase": _f(S, "start or end.", values=["start", "end"]),
            "dur_ms": _f(I, "Duration, on the end record."),
            "outcome": _f(S, "ok, error or cancelled, on the end record.", values=["ok", "error", "cancelled"]),
            "parent_cid": _f(S, "The enclosing action's id when actions nest."),
            "error_type": _f(S, "Exception or error type name when the outcome is error."),
        },
    },
    "fn.enter": {
        "level": "d",
        "doc": "Handler entry, logged by Diag.trace.",
        "fields": {"fn": _f(S, "Function or handler name.")},
    },
    "fn.exit": {
        "level": "d",
        "doc": "Handler exit, logged by Diag.trace.",
        "fields": {
            "fn": _f(S, "Function or handler name."),
            "dur_ms": _f(I, "Duration."),
            "outcome": _f(S, "ok, error or cancelled.", values=["ok", "error", "cancelled"]),
            "error_type": _f(S, "Error type name when the outcome is error."),
        },
    },
    # Mission core.
    "machine.transition": {
        "level": "d",
        "doc": "One reducer step, logged by the runner so the reducer stays pure.",
        "fields": {
            "event": _f(S, "Event kind fed to the reducer."),
            "from": _f(S, "State before."),
            "to": _f(S, "State after."),
            "commands": _f(I, "Number of commands the step produced."),
        },
    },
    "mission.state": {
        "level": "i",
        "doc": "A mission state change.",
        "fields": {
            "from": _f(S, "State before."),
            "to": _f(S, "State after."),
            "drones": _f(I, "Drones in the mission."),
            "reason": _f(S, "Short reason code."),
        },
    },
    "mission.start": {
        "level": "i",
        "doc": "A mission starts flying.",
        "fields": {
            "drones": _f(I, "Drones in the mission."),
            "lanes": _f(I, "Planned lanes."),
            "area_m2": _f(N, "Search area."),
            "alt_m": _f(N, "Search altitude."),
            "home_lat": _f(N, "Home latitude.", location="lat"),
            "home_lon": _f(N, "Home longitude.", location="lon"),
        },
    },
    "mission.end": {
        "level": "i",
        "doc": "A mission ends.",
        "fields": {
            "outcome": _f(S, "Outcome code."),
            "dur_ms": _f(I, "Mission duration."),
            "alerts": _f(I, "Alerts raised."),
        },
    },
    "mission.land_all": {
        "level": "i",
        "doc": "Land all was pressed or triggered.",
        "fields": {"reason": _f(S, "user, failsafe or a short code."), "drones": _f(I, "Drones told to land.")},
    },
    "preflight.result": {
        "level": "i",
        "doc": "Preflight result for one drone.",
        "fields": {
            "drone": _f(S, "Drone id."),
            "ok": _f(B, "True when every check passed."),
            "problems": _f(SL, "Failed rule ids, never free text."),
        },
    },
    "alert": {
        "level": "i",
        "doc": "A detection alert: score and place only.",
        "fields": {
            "score": _f(N, "Detection score."),
            "lat": _f(N, "Latitude.", location="lat"),
            "lon": _f(N, "Longitude.", location="lon"),
        },
    },
    # Drone links.
    "drone.tx": {
        "level": "d",
        "doc": "A command sent to a drone. Never payload bytes.",
        "fields": {
            "drone": _f(S, "Drone id."),
            "proto": _f(S, "Protocol id of the drone adapter, as the adapter names it (for example mavlink)."),
            "cmd": _f(S, "Command or message name."),
            "seq": _f(I, "Sequence number."),
        },
    },
    "drone.rx": {
        "level": "d",
        "doc": "A reply or message from a drone. Never payload bytes.",
        "fields": {
            "drone": _f(S, "Drone id."),
            "proto": _f(S, "Protocol id of the drone adapter, as the adapter names it (for example mavlink)."),
            "msg": _f(S, "Message or reply name."),
            "seq": _f(I, "Sequence number of the command it answers."),
            "latency_ms": _f(I, "Time since the command."),
            "result": _f(S, "Result code."),
        },
    },
    "link.lost": {
        "level": "i",
        "doc": "A drone link went silent.",
        "fields": {
            "drone": _f(S, "Drone id."),
            "proto": _f(S, "Protocol id of the drone adapter, as the adapter names it (for example mavlink)."),
            "silent_ms": _f(I, "Silence before the loss was declared."),
            "last_lat": _f(N, "Last known latitude.", location="lat"),
            "last_lon": _f(N, "Last known longitude.", location="lon"),
        },
    },
    "link.restored": {
        "level": "i",
        "doc": "A lost drone link came back.",
        "fields": {"drone": _f(S, "Drone id."), "after_ms": _f(I, "Time the link was lost.")},
    },
    # Timers, retries and the network.
    "timer.start": {
        "level": "d",
        "doc": "A timer was started.",
        "fields": {"timer": _f(S, "Timer name."), "delay_ms": _f(I, "Delay.")},
    },
    "timer.fire": {
        "level": "d",
        "doc": "A timer fired.",
        "fields": {"timer": _f(S, "Timer name."), "late_ms": _f(I, "How late it fired.")},
    },
    "timer.cancel": {
        "level": "d",
        "doc": "A timer was cancelled.",
        "fields": {"timer": _f(S, "Timer name.")},
    },
    "retry": {
        "level": "d",
        "doc": "An operation is retried.",
        "fields": {
            "what": _f(S, "Operation name."),
            "attempt": _f(I, "Attempt number, from 1."),
            "delay_ms": _f(I, "Delay before the retry."),
            "reason": _f(S, "Short reason code."),
        },
    },
    "net.change": {
        "level": "d",
        "doc": "The network changed.",
        "fields": {
            "ifaces": _f(SL, "Interface kinds, such as wifi and cellular. Never names or addresses."),
            "validated": _f(B, "The default network has validated internet."),
            "bound": _f(S, "What drone sockets are bound to: wifi, none."),
            "wifi": _f(B, "A Wi-Fi network is up."),
            "cellular": _f(B, "A cellular network is up."),
            "internet": _f(B, "Uploads have a route."),
        },
    },
    # Errors.
    "error": {
        "level": "e",
        "doc": "An error with its scrubbed message and up to stack_max_frames app frames.",
        "fields": {
            "type": _f(S, "Error type name."),
            "msg": _f(S, "Scrubbed message."),
            "stack": _f(SL, "App frames, innermost first."),
            "where": _f(S, "Code location or handler name."),
        },
    },
    "refusal": {
        "level": "e",
        "doc": "A drone or the core refused a command.",
        "fields": {"drone": _f(S, "Drone id."), "cmd": _f(S, "Command name."), "reason": _f(S, "Reason code.")},
    },
    "failsafe": {
        "level": "e",
        "doc": "A failsafe triggered.",
        "fields": {
            "kind": _f(S, "Failsafe kind."),
            "drone": _f(S, "Drone id."),
            "action": _f(S, "What the drone was told to do."),
            "lat": _f(N, "Latitude.", location="lat"),
            "lon": _f(N, "Longitude.", location="lon"),
        },
    },
    # The diagnostics pipeline itself.
    "diag.dropped": {
        "level": "i",
        "doc": "Records dropped by the rate limiter and unknown fields dropped by the allowlist, once a minute.",
        "fields": {
            "d": _f(I, "Debug records dropped."),
            "i": _f(I, "Info records dropped."),
            "e": _f(I, "Error records dropped."),
            "fields": _f(I, "Unknown fields dropped."),
        },
    },
    "diag.upload": {
        "level": "i",
        "doc": "Upload summary for one sink.",
        "fields": {
            "sink": _f(S, "sentry, firebase or grafana."),
            "batches": _f(I, "Batches sent."),
            "records": _f(I, "Records sent."),
            "bytes": _f(I, "Uncompressed bytes sent."),
            "failures": _f(I, "Failed attempts."),
            "dropped": _f(I, "Records dropped (rejected or evicted)."),
        },
    },
    "diag.consent": {
        "level": "i",
        "doc": "The sharing choice changed.",
        "fields": {
            "choice": _f(S, "on, off or pending.", values=["on", "off", "pending"]),
            "source": _f(S, "default, prompt or settings.", values=["default", "prompt", "settings"]),
            "text_version": _f(I, "Consent text version."),
            "verdict": _f(S, "Region verdict.", values=["default_on", "consent_required", "ask"]),
        },
    },
    "diag.level": {
        "level": "i",
        "doc": "The log detail setting changed.",
        "fields": {"detail": _f(S, "errors, normal or detailed.", values=["errors", "normal", "detailed"])},
    },
}


def location_fields(event: str) -> dict[str, str]:
    """Field name to ``lat`` or ``lon`` for every location field of ``event``."""
    spec = EVENTS.get(event)
    if not spec:
        return {}
    return {k: v["location"] for k, v in spec["fields"].items() if "location" in v}


def build_events() -> dict:
    return {
        "schema": "flightrisk-diag-events/1",
        "record": {
            "doc": "One JSON object per record. f holds only the event's allowed fields after scrubbing.",
            "keys": {
                "v": "Record format version, 1.",
                "ts": "Wall clock, milliseconds since the Unix epoch.",
                "lvl": "d, i or e.",
                "ev": "Event name from this file.",
                "cid": "Correlation id of the enclosing action (16 lowercase hex characters) or null.",
                "seq": "Per-session sequence number, from 1.",
                "sess": "Session id, random per launch (16 lowercase hex characters).",
                "app": "App version name.",
                "plat": "android or ios.",
                "f": "Fields.",
            },
        },
        "event_name_pattern": "^[a-z][a-z0-9_]*(\\.[a-z][a-z0-9_]*)*$",
        "meta_fields": META_FIELDS,
        "events": EVENTS,
    }


OUTPUTS = {"events.json": build_events}
