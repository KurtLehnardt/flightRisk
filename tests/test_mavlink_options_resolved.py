"""The edge builds ``MavlinkFleetOptions`` from the resolved values (Phase A3, step S18, EDGE-2).

``_build_mavlink_drone`` and ``_failsafe_action`` read ``args.edge_resolution`` once the edge has resolved its
unit. With today's inputs the options are exactly today's. A launcher or params-file value of a row in
``edge_resolution.MAVLINK_ROWS`` reaches the options; an environment or command-line value keeps today's
reader; an explicit ``--speed-mps`` or ``--takeoff-alt-m`` wins over the resolution, while their defaults
(a typed sentinel, plan risk R10) give way to it.
"""

from __future__ import annotations

import dataclasses
import json
import os

import pytest

from flightrisk import edge_device
from flightrisk.drone import mavlink_fleet, mavsdk_link
from flightrisk.drone.mavlink_fleet import MavlinkFleetOptions
from flightrisk.edge_resolution import LAUNCHER_PARAMS_ENV_VAR, MAVLINK_ROWS, PARAMS_FILE_ENV_VAR
from flightrisk.hardware.inventory import ENV_FILE
from flightrisk.params.spec import Source
from tests.test_edge_envelope_resolved import _FIELD, _PARSER, FIXTURE, _args, _jsonable, _Log
from tests.test_param_parity import G


@pytest.fixture
def edge_env(monkeypatch, tmp_path):
    """No FlightRisk variable, no inventory and no params file unless a test adds one."""
    for name in [n for n in os.environ if n.startswith(G)]:
        monkeypatch.delenv(name)
    monkeypatch.setenv(ENV_FILE, str(tmp_path / "no-inventory.json"))
    monkeypatch.setenv(PARAMS_FILE_ENV_VAR, str(tmp_path / "no-params.json"))
    return monkeypatch


@pytest.fixture
def built(monkeypatch):
    """Patch the drone and its link so ``_build_mavlink_drone`` returns the options it built."""
    monkeypatch.setattr(mavsdk_link, "MavsdkAutopilotLink", lambda address, autopilot=None: None)
    monkeypatch.setattr(mavlink_fleet, "MavlinkFleetDrone", lambda drone_id, link, options: options)


def _launcher(monkeypatch, values):
    monkeypatch.setenv(LAUNCHER_PARAMS_ENV_VAR, json.dumps({"unit_id": "drone-1", "values": values}))


def _resolved(argv, *, resolution_argv=None):
    args = _args(argv)
    edge_device._resolve_edge_start(args, _Log(), argv=argv if resolution_argv is None else resolution_argv,
                                    parser=_PARSER)
    assert args.edge_resolution is not None
    return args


def _options(args) -> MavlinkFleetOptions:
    return edge_device._build_mavlink_drone(args, _Log())


# --- Today's inputs build today's options -------------------------------------------------------------------


def test_the_class_defaults_are_the_baseline():
    assert _jsonable(MavlinkFleetOptions()) == FIXTURE["start_objects"]["mavlink_fleet_options"]
    for field in dataclasses.fields(MavlinkFleetOptions):
        recorded = FIXTURE["start_objects"]["mavlink_fleet_options"][field.name]
        assert type(field.default) is type(recorded), field.name


def test_the_flag_defaults_are_typed_sentinels_with_todays_values():
    args = _args(_FIELD)
    for name in ("speed_mps", "takeoff_alt_m"):
        value = getattr(args, name)
        assert isinstance(value, edge_device._DefaultOption)
        assert value == getattr(MavlinkFleetOptions, name)
    assert (args.speed_mps, args.takeoff_alt_m) == (3.0, 5.0)


@pytest.mark.parametrize("extra", [[], ["--speed-mps", "4", "--takeoff-alt-m", "7", "--failsafe-action", "land"],
                                   ["--allow-unverified-failsafes"]])
def test_without_a_resolution_the_options_are_todays(edge_env, built, extra):
    args = _args(_FIELD + extra)
    args.edge_resolution = None
    assert set(edge_device._mavlink_option_arguments(args)) == {
        "takeoff_alt_m", "speed_mps", "failsafe_action", "require_failsafes"}
    today = MavlinkFleetOptions(takeoff_alt_m=args.takeoff_alt_m, speed_mps=args.speed_mps,
                                frame_heading_deg=args.frame_heading_deg, failsafe_action=edge_device._failsafe_action(args),
                                require_failsafes=not args.allow_unverified_failsafes, sysid=1)
    assert _options(args) == today


@pytest.mark.parametrize("extra", [[], ["--speed-mps", "4", "--takeoff-alt-m", "7", "--failsafe-action", "land"],
                                   ["--allow-unverified-failsafes"]])
def test_with_todays_inputs_the_resolved_options_are_todays(edge_env, built, extra):
    today = _args(_FIELD + extra)
    today.edge_resolution = None
    assert _options(_resolved(_FIELD + extra)) == _options(today)


# --- Launcher and params-file values reach the options ------------------------------------------------------


def test_launcher_values_reach_the_options(edge_env, built):
    _launcher(edge_env, {"move.speed_cm_s": 400, "takeoff.height_cm": 600, "link.rtl_accept_s": 8.0,
                         "move.arrival_radius_cm": 150, "link.loss_action": "land", "move.stationary_s": 4.0})
    args = _resolved(_FIELD)
    assert args.edge_resolution.values["move.speed_cm_s"].source is Source.LAUNCHER
    options = _options(args)
    assert (options.speed_mps, options.takeoff_alt_m, options.rtl_accept_s) == (4.0, 6.0, 8.0)
    assert (options.arrival_radius_m, options.failsafe_action, options.stationary_s) == (1.5, "land", 4.0)
    assert edge_device._failsafe_action(args) == "land"


def test_params_file_values_reach_the_options(edge_env, built, tmp_path):
    path = tmp_path / "params.json"
    path.write_text(json.dumps({"version": 1, "units": {"drone-1": {
        "move.yaw_rate_dps": 45.0, "envelope.fence_breach_margin_cm": 200, "move.arrival_alt_cm": 50}}}),
        encoding="utf-8")
    edge_env.setenv(PARAMS_FILE_ENV_VAR, str(path))
    args = _resolved(_FIELD)
    assert args.edge_resolution.values["move.yaw_rate_dps"].source is Source.FILE
    options = _options(args)
    assert (options.yaw_rate_dps, options.fence_breach_margin_cm, options.arrival_alt_m) == (45.0, 200.0, 0.5)
    assert type(options.fence_breach_margin_cm) is float


def test_every_mavlink_row_is_resolved_for_a_mavlink_unit(edge_env):
    args = _resolved(_FIELD)
    assert set(MAVLINK_ROWS.values()) <= set(args.edge_resolution.values)


# --- The environment and the flags beat the launcher --------------------------------------------------------


def test_the_environment_beats_the_launcher_failsafe_action(edge_env, built):
    _launcher(edge_env, {"link.loss_action": "land"})
    edge_env.setenv(G + "FAILSAFE_ACTION", "rtl")
    args = _resolved(_FIELD)
    assert args.edge_resolution.values["link.loss_action"].source is Source.ENV
    assert _options(args).failsafe_action == "rtl"
    assert edge_device._failsafe_action(args) == "rtl"


def test_flags_beat_the_launcher(edge_env, built):
    _launcher(edge_env, {"move.speed_cm_s": 400, "takeoff.height_cm": 600, "link.loss_action": "land"})
    argv = _FIELD + ["--speed-mps", "5", "--takeoff-alt-m", "8", "--failsafe-action", "rtl"]
    options = _options(_resolved(argv))
    assert (options.speed_mps, options.takeoff_alt_m, options.failsafe_action) == (5.0, 8.0, "rtl")


def test_an_explicit_flag_equal_to_the_default_still_wins(edge_env, built):
    _launcher(edge_env, {"move.speed_cm_s": 400, "takeoff.height_cm": 600})
    options = _options(_resolved(_FIELD + ["--speed-mps", "3", "--takeoff-alt-m", "5"]))
    assert (options.speed_mps, options.takeoff_alt_m) == (3.0, 5.0)


def test_an_explicit_flag_wins_even_when_the_resolution_did_not_see_it(edge_env, built):
    _launcher(edge_env, {"move.speed_cm_s": 400, "takeoff.height_cm": 600})
    args = _resolved(_FIELD + ["--speed-mps", "6", "--takeoff-alt-m", "9"], resolution_argv=())
    assert args.edge_resolution.values["move.speed_cm_s"].source is Source.LAUNCHER
    options = _options(args)
    assert (options.speed_mps, options.takeoff_alt_m) == (6.0, 9.0)


def test_the_flag_defaults_give_way_to_the_resolution(edge_env, built):
    _launcher(edge_env, {"move.speed_cm_s": 250, "takeoff.height_cm": 400})
    args = _resolved(_FIELD)
    assert isinstance(args.speed_mps, edge_device._DefaultOption)
    options = _options(args)
    assert (options.speed_mps, options.takeoff_alt_m) == (2.5, 4.0)


def test_allow_unverified_failsafes_still_wins(edge_env, built):
    options = _options(_resolved(_FIELD + ["--allow-unverified-failsafes"]))
    assert options.require_failsafes is False


# --- The failsafe action resolves as today ------------------------------------------------------------------


@pytest.mark.parametrize("extra,env,expected", [
    ([], None, "rtl"),
    (["--failsafe-action", "land"], None, "land"),
    (["--failsafe-action", "rtl"], None, "rtl"),
    ([], "land", "land"),
    ([], "RTL", "rtl"),
    (["--failsafe-action", "rtl"], "land", "rtl"),
])
def test_the_failsafe_action_resolves_as_today(edge_env, built, extra, env, expected):
    if env is not None:
        edge_env.setenv(G + "FAILSAFE_ACTION", env)
    today = _args(_FIELD + extra)
    today.edge_resolution = None
    assert edge_device._failsafe_action(today) == expected
    args = _resolved(_FIELD + extra)
    assert edge_device._failsafe_action(args) == expected
    assert _options(args).failsafe_action == expected


def test_a_malformed_failsafe_environment_value_still_raises(edge_env):
    edge_env.setenv(G + "FAILSAFE_ACTION", "hover")
    args = _PARSER.parse_args(_FIELD)
    with pytest.raises(ValueError, match="must be rtl or land"):
        edge_device._failsafe_action(args)
