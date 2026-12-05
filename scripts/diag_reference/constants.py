"""The one constants file of the diagnostics pipeline (plan section 8.2, "Volume").

Every number here is a default. They are ASSUMPTIONs until field data exists; change them here,
regenerate with ``python scripts/make_diag_vectors.py --write`` and both apps follow through
``tests/fixtures/diag/constants.json``.
"""

from __future__ import annotations

#: Level codes in increasing severity. A threshold lets a record through when its rank is at
#: least the threshold's rank.
LEVELS = ("d", "i", "e")
LEVEL_RANK = {"d": 0, "i": 1, "e": 2}

#: The user-facing detail setting and the threshold level each one means.
DETAIL_LEVELS = {"errors": "e", "normal": "i", "detailed": "d"}

CONSTANTS = {
    "schema": "flightrisk-diag-constants/1",
    "record_version": 1,
    "levels": list(LEVELS),
    "detail_levels": DETAIL_LEVELS,
    "default_detail": {"release": "normal", "debug": "detailed"},
    "detailed_revert_ms": 24 * 60 * 60 * 1000,
    # Record shape and the scrubber's caps.
    "record_cap_bytes": 4096,
    "field_max_chars": 500,
    "scrub_input_max_chars": 4096,
    "list_max_items": 32,
    "map_max_keys": 32,
    "max_depth": 4,
    "key_max_chars": 64,
    "stack_max_frames": 30,
    "correlation_id_hex_chars": 16,
    "session_id_hex_chars": 16,
    # Rate limits: one token bucket per level, refilled continuously.
    "rate": {
        "d": {"per_s": 100, "burst": 500},
        "i": {"per_s": 20, "burst": 100},
        "e": {"per_s": 10, "burst": 50},
    },
    "dropped_report_interval_ms": 60_000,
    # Disk rings and the daily upload cap.
    "local_ring_bytes": 8 * 1024 * 1024,
    "local_ring_files": 4,
    "upload_queue_bytes": 4 * 1024 * 1024,
    "daily_upload_cap_bytes": 10 * 1024 * 1024,
    # Uploader.
    "batch_max_records": 200,
    "batch_max_bytes": 256 * 1024,
    "batch_max_age_ms": 30_000,
    "sink_min_interval_ms": 10_000,
    "backoff_base_ms": 5_000,
    "backoff_max_ms": 15 * 60 * 1000,
    "retry_after_max_ms": 60 * 60 * 1000,
    # Location precision: decimals kept per setting; "none" removes the field.
    "location_decimals": {"full": 6, "coarse": 2},
}


def build_constants() -> dict:
    return CONSTANTS


OUTPUTS = {"constants.json": build_constants}
