"""Parity of the phone parameter export with the registry, and the boundary checker."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

import pytest

from flightrisk.params.defaults import model_default
from flightrisk.params.spec import Edit
from flightrisk.params import table

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import check_phone_boundaries as boundaries  # noqa: E402
import export_phone_params as export  # noqa: E402

DOC = json.loads((ROOT / "tests/fixtures/mission_core/params.json").read_text(encoding="utf-8"))
BY_ID = {s.id: s for s in table.TABLE}


def test_check_passes_on_committed_files():
    result = subprocess.run([sys.executable, str(ROOT / "scripts/export_phone_params.py"), "--check"],
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stderr


def test_check_fails_on_a_byte_difference(tmp_path, monkeypatch):
    stale = tmp_path / "params.json"
    stale.write_text("{}\n", encoding="utf-8")
    monkeypatch.setattr(export, "PARAMS_JSON", stale)
    assert export.main(["--check"]) == 1


def test_missing_registry_row_fails_the_export(monkeypatch):
    monkeypatch.setattr(export, "PHONE_ROWS", export.PHONE_ROWS + ("no.such_row",))
    with pytest.raises(SystemExit):
        export.build_document()


def test_rows_are_the_explicit_list():
    assert [r["id"] for r in DOC["rows"]] == list(export.PHONE_ROWS)


@pytest.mark.parametrize("row", DOC["rows"], ids=lambda r: r["id"])
def test_exported_default_matches_registry(row):
    for profile in DOC["profiles"]:
        value = row["defaults"][profile]
        raw = BY_ID[row["id"]].defaults[profile]
        if isinstance(raw, (int, float)) and not isinstance(raw, bool):
            assert value == model_default(row["id"], profile)
        else:
            assert value == (list(raw) if isinstance(raw, tuple) else raw)
        assert row["edit"][profile] == BY_ID[row["id"]].edit[profile].value


def test_every_phone_only_constant_has_a_source():
    assert all(item["source"] for item in DOC["phone_only"])
    ids = {i["id"]: i["value"] for i in DOC["phone_only"]}
    assert ids["gcs.system_id"] == 255
    assert ids["fleet.max_tello_drones"] == 1
    assert ids["fleet.max_mavlink_drones"] == 4


def test_fact_rows_are_marked_fact():
    facts = [r for r in DOC["rows"] if r["id"].startswith("tello.temp")]
    assert facts and all(r["edit"]["tello"] == Edit.FACT.value for r in facts)


def test_boundary_checker_clean_on_repo():
    assert boundaries.scan() == []


def _write(root: Path, rel: str, text: str) -> None:
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def test_boundary_checker_flags_fact_id_in_ui(tmp_path):
    _write(tmp_path, "ios/FlightRiskGround/Sources/MissionUI/Strings.swift", 'let a = "tello.temp_warn_c"\n')
    hits = boundaries.scan(tmp_path)
    assert len(hits) == 1 and "tello.temp_warn_c" in hits[0]


def test_boundary_checker_flags_drone_branch_but_not_drone_dir(tmp_path):
    kt = "mobile/mission/src/main/kotlin/com/flightrisk/mission"
    _write(tmp_path, f"{kt}/machine/Reducer.kt", 'if (profile == "tello") { }\n')
    _write(tmp_path, f"{kt}/drone/tello/Adapter.kt", 'if (profile == "tello") { }\n')
    _write(tmp_path, f"{kt}/machine/Note.kt", '// profile == "tello" is only in a comment\n')
    hits = boundaries.scan(tmp_path)
    assert len(hits) == 1 and "machine/Reducer.kt:1" in hits[0]
