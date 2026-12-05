"""Tests for the E2E fixtures, fake Tello, fleet wrapper and oracles (e2e/fixtures, e2e/harness)."""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
HARNESS = ROOT / "e2e" / "harness"
FIX = ROOT / "e2e" / "fixtures"


def _load(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


mk = _load(FIX / "make_fixtures.py", "e2e_make_fixtures")
tello = _load(HARNESS / "fake_tello.py", "e2e_fake_tello")
fleet = _load(HARNESS / "fleet.py", "e2e_fleet")
oracles = _load(HARNESS / "oracles.py", "e2e_oracles")


def test_manifest_matches_generator_and_files():
    assert mk.check() == []


def test_only_manifest_files_are_fixtures():
    listed = set(mk.load_manifest()["files"])
    present = {p.name for p in FIX.iterdir() if p.suffix in (".png", ".h264", ".jpg", ".jpeg", ".mp4")}
    assert present == listed
    assert all(m["synthetic"] for m in mk.load_manifest()["files"].values())


def test_png_fixtures_have_expected_shape():
    from PIL import Image
    for name in ("mannequin.png", "landscape.png", "mannequin_blurred.png"):
        with Image.open(FIX / name) as im:
            assert im.size == mk.IMAGE_SIZE
    assert mk.sha256((FIX / "mannequin.png").read_bytes()) != mk.sha256((FIX / "mannequin_blurred.png").read_bytes())


def test_clip_is_annexb_with_idr_and_parameter_sets():
    nals = tello.split_nals((FIX / mk.CLIP).read_bytes())
    types = [tello.nal_type(n) for n in nals]
    assert {5, 7, 8} <= set(types)
    assert sum(1 for t in types if t in (1, 5)) == mk.CLIP_FPS * mk.CLIP_SECONDS


@pytest.mark.parametrize("host", ["192.168.10.1", "0.0.0.0", "example.com"])
def test_loopback_guard_refuses(host):
    with pytest.raises(ValueError):
        tello.assert_loopback(host)
    with pytest.raises(ValueError):
        tello.FakeTello(host=host, command_port=0)


@pytest.mark.parametrize("host", ["127.0.0.1", "::1", "10.0.2.2"])
def test_loopback_guard_allows(host):
    assert tello.assert_loopback(host) == host


def test_unknown_fault_rejected(tmp_path):
    with pytest.raises(ValueError):
        tello.FakeTello(command_port=0, log_dir=tmp_path, faults=("nope",))


def test_fake_tello_self_test_with_all_faults():
    r = subprocess.run([sys.executable, str(HARNESS / "fake_tello.py"), "--self-test", "--faults",
                        "late_takeoff,imu_refusal,silence,drain"], capture_output=True, text=True, timeout=60)
    assert r.returncode == 0, r.stderr
    assert r.stdout.count(": ok") == 5


def test_fleet_command_is_loopback_and_logs(tmp_path):
    argv = fleet.build_command(3, tmp_path)
    assert argv[argv.index("--n") + 1] == "3" and str(tmp_path) in argv
    with pytest.raises(ValueError):
        fleet.build_command(0, tmp_path)
    assert set(fleet.Fleet(2, tmp_path).edge_logs()) == {"drone-1", "drone-2"}
    r = subprocess.run([*argv, "--dry-run"], capture_output=True, text=True, timeout=30, cwd=ROOT)
    assert r.returncode == 0 and "0.0.0.0" not in r.stdout


def test_land_all_oracle(tmp_path):
    now = time.time()
    stamp = lambda dt: time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(now + dt))
    logs = {}
    for k, dt in ((1, 1), (2, 2)):
        p = tmp_path / f"drone-{k}.log"
        p.write_text(f"{stamp(dt)} WARNING [x] emergency_land_all received from ground\n")
        logs[f"drone-{k}"] = p
    assert oracles.land_all_oracle(logs, now)[0]
    late = tmp_path / "drone-3.log"
    late.write_text(f"{stamp(9)} WARNING emergency_land_all received from ground\n")
    ok, msg = oracles.land_all_oracle({**logs, "drone-3": late}, now)
    assert not ok and "drone-3" in msg
    none = tmp_path / "drone-4.log"
    none.write_text("nothing\n")
    assert not oracles.land_all_oracle({"drone-4": none}, now)[0]
    assert not oracles.land_all_oracle({"drone-5": tmp_path / "missing.log"}, now)[0]


def test_commands_oracle(tmp_path):
    p = tmp_path / "commands.jsonl"
    p.write_text("\n".join(json.dumps(r) for r in [{"cmd": "command"}, {"cmd": "takeoff"}, {"cmd": "rc 0 0 0 0"},
                                                    {"cmd": "land"}]) + "\n")
    assert oracles.commands_oracle(p, ["command", "takeoff", "land"])[0]
    assert not oracles.commands_oracle(p, ["land", "takeoff"])[0]
    assert oracles.commands_oracle(p, ["land", "takeoff"], strict_order=False)[0]
    assert oracles.emergency_oracle(p)[0]
