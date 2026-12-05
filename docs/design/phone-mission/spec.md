# Phone-only mission core: specification (v1)

Status: specification for the phone-only mission (Android `mobile/mission`, iOS `ios/FlightRiskGround`). It persists
section 2 of the phone-only mission plan (v1) and adds the API of the reducer, the rules, the preflight checks, the
adapters and the mission log. Every `file:line` citation is at commit `baa4b1d` unless it names another source.

The hand-authored case files in `tests/fixtures/mission_core/` are the specification by example. Where this text and
a case disagree, the case is checked by `tests/test_mission_core_spec_cases.py` against a small Python reference of
this text, so a contradiction fails there first. Read this document and the case files before reviewing either app.

| File | What it pins | Run by |
|---|---|---|
| `rules.json` | Every rule id, title and text below | the Python test (coverage) |
| `mission_scenarios.json` | The reducer (section 4) | Kotlin K3, Swift S3 |
| `gcs_failsafe_cases.json` | GCS failsafe, return floor and takeoff battery checks (section 6) | Kotlin K2, Swift S2 |
| `tello_scenarios.json` | The Tello guards (section 5.2) | Kotlin K5, Swift S5 |
| `log_vectors.json` | The mission log writer and retention (section 7) | Kotlin K3, Swift S3 |
| `mavlink_transcripts.json` | The MAVLink client behaviours MAV-01 to MAV-31 (section 5.3), task W0-3 | Kotlin K4, Swift S4 |

## 1. Scope and owner decisions

Goal: the Android app and the iOS app each run a complete search-and-rescue mission (plan, preflight, takeoff,
lanes, return home, land) with one or more real drones and no ground station.

The owner's decisions, which every rule below honours:

- Tello is for development only. Production units are PX4 or ArduPilot over MAVLink 2. Drone-type specifics live
  only inside the adapters, and no Tello tuning value is ever shown to a user.
- The 120 m altitude cap is on by default. It goes off only with a per-mission acknowledgement that the flight is
  outside FAA jurisdiction and that the operator is fully responsible.
- The return floor is 25 % on Tello and 30 % on other drones. It can be lowered per drone only after a
  confirmation, and never to or below the 15 % critical level, at which the drone lands in place.
- Drones return home when the mission completes.
- The search uses drone video only. The phone camera is never a search source.
- "Land all" reaches every drone the phone controls and is enabled whenever any control link exists. It is never
  tied to mission or search state.
- No agent, test or tool connects to or commands a real drone.

V1 flies one Tello (UDP 8889 commands, 8890 state, 11111 raw H.264, over the Tello's own Wi-Fi) or one to four
MAVLink drones (UDP over Wi-Fi, each profile either `host:port`, where the phone sends first, or `listen:port`,
default 14550). The autopilot type comes from the HEARTBEAT (`MAV_AUTOPILOT` 3 ArduPilot, 12 PX4); any other is
refused. MAVLink video is RTP/H.264 over UDP on port 5600 plus the drone index. Out of v1: RTSP, broadcast
discovery, several Tellos, Android USB serial, obstacle avoidance on the phone, manual stick flight, search patterns
other than the parallel track, writing autopilot parameters, and a background mission on iOS.

## 2. Where it lives

| Part | Kotlin (`mobile/mission`, package `com.flightrisk.mission`, JDK only) | Swift (`ios/FlightRiskGround`) |
|---|---|---|
| Parameters, planner, preflight checks, reducer, log | `params/`, `plan/`, `checks/`, `machine/`, `log/` | target `MissionCore` (no dependencies) |
| Adapters, transports, MAVLink, video depacketizing, runner | `drone/tello/`, `drone/mavlink/`, `video/`, `runtime/` (H.264 decode stays in the app: MediaCodec) | target `DroneLinks` (Network.framework, VideoToolbox) |
| App glue and screens | `mobile/app/.../mission/`, `ui/mission/` | `ios/FlightRisk/Mission/`, target `MissionUI` |

The runner owns the clock, the adapters and the reducer. It feeds every adapter report to the reducer as an event,
executes the commands the reducer returns, and sends `Tick` at least every 100 ms. The reducer never does I/O and
never reads a clock.

Parameters come from the registry `flightrisk/params/table.py` through the generated `PhoneParams` constants (task
W1-1). Tello units use the `tello` column; PX4 and ArduPilot units use `generic_multirotor`. Nothing restates a
registry number by hand. Distances are centimetres, times are milliseconds, battery is whole percent, and
coordinates are degrees times 10^7 (`lat_e7`, `lon_e7`), so the reducer and the log have no floating point.

## 3. Plan frame and planner (summary of plan section 2.3)

The planner (tasks K1 and S1) ports `fleet_scale.py` (`scale_for`, `field_scale`, `ROOM_SCALE`), `nadir_swath_m`,
the coordinator's zone and lane generation and the plan frame conversion `frame_to_latlon` and `latlon_to_frame`
(`flightrisk/drone/geo.py:124-185`). Its golden vectors are `plan_vectors.json` (task W1-2). The plan frame has its
origin at drone 1's home (MAVLink) or the Tello's takeoff point, x across the search width (to the right when facing
the search direction) and y along it (forward). Each drone takes off at its own zone's takeoff point, which is its
home.

Field slots: the registry's `plan.alt_slots_cm` extended upward by `plan.min_slot_separation_cm` to N slots. The
ceiling of every drone is the highest slot plus `envelope.ceiling_margin_cm`; the planner refuses a plan whose
ceiling is above the altitude limit (section 6.3). MAVLink output per drone: `NAV_TAKEOFF` to the slot,
`DO_CHANGE_SPEED` from `move.speed_cm_s`, one `NAV_WAYPOINT` per lane end with collinear segments merged, and a
final `NAV_RETURN_TO_LAUNCH`, frame `MAV_FRAME_GLOBAL_RELATIVE_ALT_INT`. ArduPilot gets a home placeholder at
sequence 0 and PX4 does not (adapter detail, MAV-17). Tello output: the relative moves of the room plan.

The planner also derives, per drone, the reducer's plan input (section 4.5): `lane_items` (the index of the first
item or move of each lane) and `rtl_item` (the index of the final return item, MAVLink only).

## 4. Mission reducer

### 4.1 API

```kotlin
// Kotlin, package com.flightrisk.mission.machine
data class Step(val state: MissionState, val commands: List<Command>)
fun initialState(): MissionState
fun step(state: MissionState, event: Event, nowMs: Long): Step
fun landAllEnabled(state: MissionState): Boolean
```

```swift
// Swift, target MissionCore
public struct Step { public let state: MissionState; public let commands: [Command] }
public func initialState() -> MissionState
public func step(_ state: MissionState, _ event: Event, nowMs: Int64) -> Step
public func landAllEnabled(_ state: MissionState) -> Bool
```

`MissionState` is an immutable value. It exposes the mission state, each drone's state (in registry order: the order
of each drone's first `LinkUp`), whether the cap-off acknowledgement is active (`capAck`) and whether the landing
mark is set. `step` is pure and total: an event that does not apply is ignored (same state, no commands), never an
error. The commands of one step other than Log are in the order this section gives, and so are the Log commands
among themselves; the cases compare the two lists separately.

### 4.2 States

Mission states: `IDLE`, `PLANNED`, `CHECKING`, `READY`, `FLYING`, `RETURNING`, `DONE`, `LANDING_ALL`.

Drone states, written `NAME` or `NAME(arg)` in the cases:

| State | Meaning |
|---|---|
| `LINKED` | Registered, on the ground, not (or no longer) checked |
| `CHECK_FAILED` | Its last preflight found problems |
| `READY` | Passed preflight; before Fly, or waiting for its takeoff |
| `TAKING_OFF` | Takeoff sent; for MAVLink the start sequence (MAV-21), for Tello the takeoff, settle and slot move |
| `CLIMBING` | MAVLink: mission started, before the first lane |
| `LANE(i)` | On lane i of its zone |
| `HOLDING(alert)` | Held on a match alert |
| `RETURNING(cause)` | Returning home; cause `battery`, `battery_stale`, `fence`, `lanes_done`, `end` or `found` |
| `LANDING(cause)` | Landing; cause `land_all`, `operator`, `critical`, `altitude`, `fence`, `link`, `takeoff_failed`, `lanes_failed`, `return_failed` or `app_stop` |
| `LANDED` | On the ground after the flight, or left out of this flight (failed upload, lost before takeoff, never took off before EndAll or Found) |
| `LOST` | Link down; the reducer keeps the state it comes back to (the prior state) |
| `EXTERNAL` | MAVLink: the autopilot or a pilot changed mode; the phone sends only Land |

State sets used below:

- Ground: `LINKED`, `READY`, `CHECK_FAILED`.
- Controlled (under mission control): `TAKING_OFF`, `CLIMBING`, `LANE`, `HOLDING`.
- Airborne controlled: `CLIMBING`, `LANE`, `HOLDING`.
- Land-rule states: controlled plus `RETURNING`.
- Mode-judged states: land-rule states plus `LANDING`.
- Touchdown states: `CLIMBING`, `LANE`, `HOLDING`, `RETURNING`, `LANDING`, `EXTERNAL`.
- In flight: touchdown states plus `TAKING_OFF`. A `LOST` drone is in flight when its prior state is.

### 4.3 Events

| Event | JSON (`type` plus fields) | Source |
|---|---|---|
| `LinkUp(id, kind)` | `id`, `kind` (`tello` or `mavlink`) | adapter: first packet after connect, or packets again after a loss |
| `LinkDown(id)` | `id` | adapter: no packet for `link.loss_detect_s` (3 s; MAV-31) |
| `Plan(input)` | `input` (section 4.5) | Plan screen, Check tap (the plan is rebuilt with the current limits) |
| `Check` | none | Check screen |
| `PreflightResult(id, problems)` | `id`, `problems` (list of problem codes, section 6) | checks, after `RunPreflight` |
| `Fly(targetSet)` | `target_set` | Fly button |
| `EndAll` | none | End button |
| `LandAll` | none | Land all bar |
| `LandOne(id)` | `id` | per-drone Land |
| `Resume(id)` | `id` | per-drone resume of a held drone |
| `MatchAlert(id, scorePm, latE7, lonE7)` | `id`, `score_pm` (score times 1000, rounded half up), `lat_e7`, `lon_e7` (null when unknown) | search pipeline (section 8) |
| `NotThem(id)` | `id` | alert card |
| `Found(id, latE7, lonE7)` | `id`, `lat_e7`, `lon_e7` | alert card |
| `Telemetry(id, snapshot)` | `id`, `snapshot` (section 4.6) | adapter |
| `CommandResult(id, cmd, outcome)` | `id`, `cmd` (`upload`, `lanes`, `takeoff`, `start_lanes`, `hold`, `resume`, `return_home`, `land`), `outcome` (`ok`, `refused`, `timeout`) | adapter, when an operation ends |
| `Tick` | none | runner, at least every 100 ms |
| `AppStop` | none | Android `onDestroy` (section 4.8) |

### 4.4 Commands

| Command | JSON | Adapter operation |
|---|---|---|
| `RunPreflight(id)` | `{"cmd":"RunPreflight","id":…}` | read parameters and state, then `PreflightResult` |
| `Upload(id, items)` | `{"cmd":"Upload","id":…}` | MAVLink `upload_mission` (MAV-17), result `upload` |
| `Lanes(id, moves)` | `{"cmd":"Lanes","id":…}` | Tello: store the moves, result `lanes` |
| `Takeoff(id, slotCm)` | `{"cmd":"Takeoff","id":…,"slot_cm":…}` | MAVLink `start` (MAV-21: hold mode, arm, `MISSION_START`; the uploaded mission takes off to the slot); Tello takeoff, settle and slot move (section 5.2); result `takeoff` |
| `StartLanes(id)` | `{"cmd":"StartLanes","id":…}` | Tello only: fly the stored moves; result `start_lanes` when all are flown |
| `Hold(id)` | `{"cmd":"Hold","id":…}` | MAVLink `hold` (MAV-23); Tello: pause the moves after the current one; result `hold` |
| `Resume(id)` | `{"cmd":"Resume","id":…}` | MAVLink `resume` (MAV-24); Tello: continue the moves; result `resume` |
| `ReturnHome(id, cause)` | `{"cmd":"ReturnHome","id":…,"cause":…}` | MAVLink `return_home` (MAV-25); Tello: stop the moves, fly the net displacement back, land (section 5.2); result `return_home` |
| `Land(id, cause)` | `{"cmd":"Land","id":…,"cause":…}` | MAVLink `land` with escalation (MAV-26, MAV-27); Tello `land` up to 3 times; result `land` |
| `Log(entry)` | `{"cmd":"Log","kind":…,"drone":…,"data":{…}}` | the runner appends it to the mission log (section 7) |

`Upload` and `Lanes` carry the drone's items or moves from the plan input unchanged; the cases compare them by id.
Every adapter operation is idempotent towards a land: a `Land` while a land is already in progress (for example a
Tello guard's own land) sends at most the land commands section 5 allows and never starts anything else.

### 4.5 Plan input

```json
{"mission": "<uuid>", "takeoff_stagger_ms": 2000, "cap_ack": false,
 "drones": [{"id": "d1", "kind": "mavlink", "slot_cm": 1000, "ceiling_cm": 1500,
             "home_x_cm": 0, "home_y_cm": 0, "geofence_cm": 3000, "fence_margin_cm": 300,
             "floor_pct": 30, "critical_pct": 15, "battery_stale_ms": 3000,
             "lane_items": [2, 4, 6], "rtl_item": 8}]}
```

- `takeoff_stagger_ms`: `plan.takeoff_stagger_s` times 1000.
- `cap_ack`: true when this mission's plan carries a valid cap-off acknowledgement (section 6.3).
- Per drone, in takeoff order: `slot_cm` (its altitude slot), `ceiling_cm` (section 3), `home_x_cm` and
  `home_y_cm` (its takeoff point in the plan frame), `geofence_cm` (half-width of its square fence, capped by
  `envelope.max_geofence_cm`), `fence_margin_cm` (`envelope.fence_breach_margin_cm` on GPS units, 0 on Tello),
  `floor_pct` (its return floor after any change, section 6.4), `critical_pct` (`battery.critical_pct`),
  `battery_stale_ms` (`link.drone_stale_s` times 1000 on MAVLink, null on Tello), `lane_items` and `rtl_item`.
- The real type also carries the MAVLink items or the Tello moves.

### 4.6 Telemetry snapshot

Keys, each nullable: `airborne` and `armed` (booleans), `x_cm`, `y_cm` (plan frame), `alt_cm` (above home),
`battery_pct`, `battery_at_ms` (the runner's clock time of that battery reading), `mode` (the autopilot mode name,
MAV-29), `commanded` (MAV-29; null on Tello), `mission_item` (the plan's item index for MAVLink, MAV-30; the index
of the move being flown for Tello), `lat_e7`, `lon_e7`.

A `Telemetry` event merges into the drone's stored snapshot: a key present replaces the stored value, null included,
and a missing key keeps it. Every key starts null. The MAVLink adapter fills the snapshot from its MAV-28 snapshot
(`landed` `on_ground` gives `airborne` false; the plan frame position comes from `latlon_to_frame`). The Tello
adapter sets `armed` and `airborne` both to whether the motors run, `alt_cm` from `h`, `battery_pct` from `bat`, and
`x_cm`, `y_cm` by dead reckoning from acknowledged moves.

### 4.7 Rules

Rules, highest priority first. A land decision always beats a return decision, which beats continuing (returns
contract section 13). Each rule's full text is in `rules.json`.

| Rule | Trigger | Tello | MAVLink |
|---|---|---|---|
| `R1` | `LandAll`, from any state and screen | Set the landing mark first: every later command for every drone is dropped except `Land`, until a new plan. Then `Land(id, land_all)` to every drone with a control link, in registry order, whatever its state. Mission `LANDING_ALL`. | Same |
| `R2` | `LandOne(id)` | `Land(id, operator)`, terminal for that drone | Same |
| `R3` | Battery at or below `critical_pct` (15), in a land-rule state | `Land(id, critical)` | Same (the autopilot's own critical action may act first; it is then `EXTERNAL`) |
| `R4` | Altitude above `ceiling_cm`, in a land-rule state | `Land(id, altitude)` | Same |
| `R5` | In a controlled state: battery at or below `floor_pct`; or, airborne controlled, the battery reading `battery_stale_ms` old or older, or none | `ReturnHome(id, battery)` (no stale rule) | `ReturnHome(id, battery)` or `ReturnHome(id, battery_stale)` |
| `R6` | Position outside the drone's fence (section 4.8) | `Land(id, fence)`, in a land-rule state | `ReturnHome(id, fence)`, in a controlled state |
| `R7` | `LinkDown` while in flight | `LOST`; `Land(id, link)` at once and every 1000 ms on `Tick`; back as `LANDING(link)` with another `Land` | `LOST`; no command (the GCS failsafe returns it, section 6.2); back in its prior state, never resumed; a mode it did not command makes it `EXTERNAL` |
| `R8` | `commanded` false in a mode-judged state | n/a | `EXTERNAL`: no more mission commands and no automatic land; `Land` and Land all still sent |
| `R9` | `MatchAlert(id)` while `FLYING`, drone `CLIMBING` or `LANE` | `Hold(id)`, `HOLDING(alert)`; other drones continue | Same |
| `R10` | `NotThem(id)` or `Resume(id)`, drone `HOLDING` | `Resume(id)`, back to the held-from state (the app suppresses the track) | Same |
| `R11` | `Found(id)` while `FLYING` | Search complete: `ReturnHome(id, found)` to every controlled drone; mission `RETURNING` | Same |
| `R12` | Last lane done, or `EndAll` while `FLYING` | `start_lanes` ok gives `ReturnHome(id, lanes_done)`: fly back, then land at home | The uploaded mission ends with `NAV_RETURN_TO_LAUNCH`: `mission_item` reaching `rtl_item` gives `RETURNING(lanes_done)` with no command. `EndAll`: `ReturnHome(id, end)` |
| `R13` | Every planned drone `LANDED` while `FLYING`, `RETURNING` or `LANDING_ALL` | `DONE` | Same |

Mission-level rules:

| Rule | Text |
|---|---|
| `M-PLAN` | `Plan` is accepted only when the mission is not `FLYING` or `RETURNING`, no drone is in flight, and every planned drone is registered with the same kind. It clears the landing mark. |
| `M-CHECK` | The mission is `READY` only when every planned drone passed its preflight. |
| `M-FLY` | `Fly` is accepted only in `READY` with a target set, and uploads before any takeoff. |
| `M-STAGGER` | Takeoffs go in plan order, one per `takeoff_stagger_ms`, each after its own upload succeeded. |
| `M-QUIET` | No command without an owner-initiated `Fly`, `EndAll`, `LandAll` or `LandOne`, or a rule. |
| `M-RESULT` | A failed takeoff, lane run or return is a land decision; a failed upload leaves the drone out; a failed hold or resume puts the drone back. |

Safety rules of plan section 2.4 that the reducer, the checks or the adapters enforce: `S-GEOFENCE`, `S-ALTITUDE`,
`S-BATTERY`, `S-GCS`, `S-LANDALL`, `S-LIFECYCLE` (sections 4.8, 6 and 8). Tello guard rules: `TG-LATE`,
`TG-SETTLE`, `TG-DESCENT`, `TG-REFUSAL`, `TG-CAP`, `TG-RETURN`, `TG-KEEPALIVE`, `TG-LAND` (section 5.2). Log rules:
`L-FORMAT`, `L-KINDS`, `L-PRIVACY`, `L-RETENTION` (section 7).

### 4.8 Transitions, event by event

Unless a line says otherwise, an event for an unknown drone id is ignored.

**`LinkUp(id, kind)`.** An unknown id is registered as `LINKED` with a control link, and the link is up; log `link`
`{up: true}`. For a known drone whose link was down: the link is up again; log `link`. If it was `LOST`, it goes to
its prior state: a ground prior gives `LINKED` (it must be checked again); `LANDING(c)` gives `LANDING(c)` and
`Land(id, c)` again; `RETURNING(c)` with c other than `lanes_done` gives `RETURNING(c)` and `ReturnHome(id, c)`
again; any other prior is restored as it was, with no command. A known drone whose link is already up: nothing.

**`LinkDown(id)`.** If the link is already down, nothing. Otherwise the link is down (the control link stays) and
log `link` `{up: false}`. Then: `LANDED` or `LOST`: nothing more. A ground state: during `FLYING` or `RETURNING` a
planned drone becomes `LANDED` (left out of this flight); otherwise it becomes `LOST` with that prior. In flight,
Tello: `LOST` with prior `LANDING(c)`, where c is its landing cause if it was landing and `link` otherwise, and
`Land(id, c)` now (a land decision, R7). In flight, MAVLink: `LOST` with its current state as prior.

**`Plan(input)`.** Ignored unless M-PLAN holds. Then: the plan is stored, the mission is `PLANNED`, the mark is
cleared, `capAck` is `input.cap_ack`, the takeoff clock is reset, and every drone is reset: a `LOST` drone's prior
becomes `LINKED`, every other drone becomes `LINKED`; upload, takeoff, check and resume flags are cleared. Log `plan`
`{drones, cap_ack}`.

**`Check`.** Accepted in `PLANNED`, `CHECKING` and `READY`. The mission is `CHECKING`. For each planned drone in plan
order: if its link is up and it is in a ground state, it becomes `LINKED`, awaits a result, and gets
`RunPreflight(id)`; otherwise it awaits nothing and counts as failed. Then the check finishes if nothing awaits.

**`PreflightResult(id, problems)`.** Accepted only in `CHECKING` for a drone that awaits a result. No problems gives
`READY`, problems give `CHECK_FAILED`; log `preflight` `{ok, problems}`. When no planned drone awaits a result, the
mission is `READY` if every planned drone is `READY` and `PLANNED` otherwise.

**`Fly(targetSet)`.** Accepted only in `READY` with `target_set` true. The mission is `FLYING`, and every planned
drone in plan order gets `Upload(id)` (MAVLink) or `Lanes(id)` (Tello). Drones stay `READY` until their takeoff.

**`CommandResult(id, cmd, outcome)`.** A result for a state the drone has left is ignored.

- `upload` or `lanes`: only while `FLYING`, for a planned `READY` drone whose takeoff was not sent. Ok marks it
  uploaded. Otherwise it becomes `LANDED` (left out).
- `takeoff`: only in `TAKING_OFF`. Ok: MAVLink `CLIMBING`; Tello `LANE(0)`, `StartLanes(id)`, log `lane` `{lane: 0}`.
  Otherwise `Land(id, takeoff_failed)`.
- `start_lanes`: Tello only, in `LANE` or `HOLDING`. Ok: `ReturnHome(id, lanes_done)`. Otherwise
  `Land(id, lanes_failed)`.
- `hold`: in `HOLDING`, a failed hold puts the drone back in its held-from state.
- `resume`: after a `Resume`, while the drone is `CLIMBING` or `LANE`: a failed resume makes it `HOLDING(alert)` again.
- `return_home`: in `RETURNING`, a failed return is `Land(id, return_failed)`.
- `land`: nothing (the adapter already escalated; the UI shows the result).

**`Telemetry(id, snapshot)`.** Merge the snapshot. A `LOST` drone only stores it. Otherwise, in this order, and the
first that applies ends the step for this drone:

1. Touchdown: a touchdown state with `airborne` false and `armed` false becomes `LANDED`; log `land` `{landed: true}`.
2. R8: a mode-judged state with `commanded` false becomes `EXTERNAL`; log `external` `{mode}`.
3. Only a planned drone goes on.
4. Land decisions, in a land-rule state: R3 (`battery_pct` at or below `critical_pct`; log `battery` `{pct}`), then
   R4 (`alt_cm` above `ceiling_cm`), then R6 for Tello (log `fence` `{x_cm, y_cm}`).
5. Return decisions, in a controlled state: R5 floor (log `battery`), then R5 stale (airborne controlled and MAVLink
   only; log `battery` `{pct: null}`), then R6 for MAVLink (log `fence`).
6. Progress, in `CLIMBING` or `LANE` with a `mission_item`: at or after `rtl_item` gives `RETURNING(lanes_done)` with
   log `return` `{cause: lanes_done}` and no command; otherwise the lane is the last i with `lane_items[i]` at or
   below the item (`LANE(i)`, log `lane`), or `CLIMBING` before the first lane, which never moves a drone back.

Fence (R6, `S-GEOFENCE`): with `reach = geofence_cm + fence_margin_cm`, a breach is `|x_cm - home_x_cm| > reach` or
`|y_cm - home_y_cm| > reach`. An unknown position is no breach (the autopilot's own fence is the backstop). Stale
battery (R5): with `battery_stale_ms` set, stale is `battery_at_ms` null or `now - battery_at_ms >= battery_stale_ms`.

**`Tick`.** For each drone in registry order: a Tello `LOST` with prior `LANDING(c)` gets `Land(id, c)` when 1000 ms
or more have passed since its last `Land`. A planned MAVLink drone in an airborne controlled state with its link up
and a stale battery returns (`ReturnHome(id, battery_stale)`).

**`MatchAlert(id, …)`.** Only while `FLYING` and for a planned drone: log `alert` `{score_pm, lat_e7, lon_e7}`. If
the drone is `CLIMBING` or `LANE`, it remembers that state, becomes `HOLDING(alert)` and gets `Hold(id)`; log `hold`.
A drone already holding gets nothing more.

**`NotThem(id)`, `Resume(id)`.** Only while `FLYING`, for a `HOLDING` drone: back to its held-from state,
`Resume(id)`, log `resume`.

**`Found(id, …)`.** Only while `FLYING`: log `found` `{lat_e7, lon_e7}`, then end all with cause `found`.
**`EndAll`.** Only while `FLYING`: end all with cause `end`. End all: the mission is `RETURNING`; for each planned
drone in registry order, a controlled drone gets `ReturnHome(id, cause)` and is `RETURNING(cause)`; a `READY` drone
whose takeoff was not sent is `LANDED`; a `LOST` drone with a controlled prior gets prior `RETURNING(cause)` (sent
when it comes back). Drones already returning, landing, `EXTERNAL` or `LANDED` are unchanged.

**`LandAll`.** Set the mark, mission `LANDING_ALL`, log `land_all` `{drones}`, then for each drone with a control
link in registry order: `Land(id, land_all)`; it becomes `LANDING(land_all)`, or for a `LOST` drone its prior does.
A second `LandAll` sends again.

**`LandOne(id)`.** A drone with a control link gets `Land(id, operator)` and becomes `LANDING(operator)` (a `LOST`
drone's prior does), in any mission state.

**`AppStop`** (`S-LIFECYCLE`). Every Tello in flight (a `LOST` one included) gets `Land(id, app_stop)`. MAVLink drones
get nothing: when the heartbeats stop, their GCS failsafe returns them. The Android runner sends it from
`onDestroy`, keeping today's rule (`DroneManager.kt:221-244`); iOS never sends it, because a suspended app stops the
heartbeats and the Tello lands by itself.

A land decision (`Land(id, c)` from any rule) always clears the held-from state, logs `land` `{cause}` and, for a
`LOST` drone, sets its prior to `LANDING(c)` instead of its state. A return decision (`ReturnHome(id, c)`) clears
the held-from state, makes the drone `RETURNING(c)` and logs `return` `{cause}`. Log entries of one step come in the
order they are decided (for example `battery`, then `return`); their position among the other commands is not part
of the contract.

### 4.9 After every step

1. A `READY` mission with a planned drone that is not `READY` becomes `PLANNED`.
2. Takeoff scheduler (`M-STAGGER`), while `FLYING`: the head is the first planned drone in plan order that is
   `READY` and has no takeoff sent. When the head is uploaded and no takeoff was sent yet, or `takeoff_stagger_ms` or
   more have passed since the last one, it gets `Takeoff(id, slot_cm)`, becomes `TAKING_OFF` and logs `takeoff`
   `{slot_cm}`. At most one takeoff per step; a head that is not uploaded yet makes the later drones wait.
3. R13: with a plan, a `FLYING`, `RETURNING` or `LANDING_ALL` mission whose planned drones are all `LANDED` is `DONE`;
   `capAck` is dropped; log `done` `{landed}`.
4. With the landing mark set, every command other than `Land` and `Log` is removed from the step's output.

### 4.10 Queries

`landAllEnabled(state)` (`S-LANDALL`) is true when any registered drone has a control link. A control link exists
from the first `LinkUp` on and stays when the link is down. It reads nothing else.

`capAck` (`S-ALTITUDE`) is true from a `Plan` with `cap_ack` true until that mission is `DONE` or a new `Plan`
without it. The app builds every new plan with `cap_ack` false unless the owner acknowledged again for it.

## 5. Adapters

### 5.1 Common contract

Each drone has one adapter, which declares its profile (`tello` or `generic_multirotor`); nothing else branches on
drone type. An adapter runs one flight operation at a time plus a land, which pre-empts it. It reports:

- `LinkUp(id, kind)` on its first packet after connect and on the first packet after a loss, `LinkDown(id)` after
  `link.loss_detect_s` (3000 ms) without a packet from its vehicle;
- `Telemetry` whenever its snapshot changes, and at least once a second while the link is up;
- `CommandResult` when an operation ends: `ok`, `refused` (the vehicle said no, or a guard landed the drone) or
  `timeout`.

Every drone socket is opened through the N1 network seam and every test transport goes through the loopback guard
(127.0.0.1, ::1 or 10.0.2.2 only). From wave 2 on, adapters log only through the `Diag` facade.

### 5.2 Tello adapter

Protocol (moved from `TelloConnection.kt`): `command`, `streamon`, `takeoff`, moves of `move.min_cm` (20) to
`move.max_cm` (500) cm (`forward`, `back`, `left`, `right`, `up`, `down`), `land`, `emergency`; state on 8890; a host
parameter so the E2E fake runs on 127.0.0.1 or 10.0.2.2. One command is outstanding at a time; each waits
`tello_sdk.command_reply_timeout_s` for `ok` or `error …`, the takeoff `takeoff.reply_timeout_s`. An acknowledged
move updates the dead-reckoned position (`forward` is +y, `right` is +x).

The guards are pure functions, pinned by `tello_scenarios.json` (inputs and outputs in its `semantics`). Their
numbers come from FACT and READ_ONLY registry rows and module constants of `flightrisk/drone/tello.py`; none is
ever shown to a user.

| Guard | Rule | Behaviour (ported from `flight_guards.py`, `tello.py` `settled_height`, `lane_flight.py`) |
|---|---|---|
| `takeoff_reply` | `TG-LATE` | An `ok` within `takeoff.late_s` (10 s) of the send goes on to settle. Later, an error, or no reply within `takeoff.reply_timeout_s`: land. |
| `settle` | `TG-SETTLE` | The last `takeoff.settle_samples` (5) height packets after the reply must be fresh (`tello_sdk.state_fresh_s`, 0.5 s), without gaps above it, spread over time (no gap under 10 ms, at least 50 ms per gap), lifted (`h` above `tello.ground_height_cm` and no usable `tof` at or below `tello.ground_tof_cm`), and steady within `takeoff.settle_tolerance_cm` in `h` (and in `tof` when every `tof` is usable). Settled: the newest `h` and the lowest `tof`. Not settled within `takeoff.settle_timeout_s` (5 s): land, with nothing moved. |
| `slot_move` | `TG-DESCENT` | `delta = slot - h`; under `move.min_cm` no move. Up: land if `h + distance` is above the ceiling. Down: land unless a usable `tof` keeps `takeoff.descent_clearance_cm` (50) below the drone (`distance <= tof - clearance`). |
| `refusal` | `TG-REFUSAL`, `TG-CAP` | Only `error No valid imu` and `error Not joystick` (case and spacing ignored) are transient and counted. Only the slot move is retried, after a hover of `takeoff.refusal_hold_s`, from a new settled height, at most `takeoff.refusal_retries` times per move and while the flight's count is at most `tello.refusals_per_flight`; the count resets at takeoff. A lane or return move may have been partly flown, so any refusal there lands. Every other refusal lands. |
| `return_moves` | `TG-RETURN` | Fly back the net displacement to the drone's own takeoff point: x first, then y, each axis split as evenly as possible into moves of at most `move.max_cm`; an axis under `move.min_cm` overshoots by `move.min_cm` and comes back; then `land`. Any refusal during the return lands in place. |
| `keepalive` | `TG-KEEPALIVE` | `rc 0 0 0 0` once `tello_sdk.keepalive_interval_s` (10 s) has passed since the last command and none is outstanding, so the Tello never lands by itself (it does about 15 s after its last command). |
| `land` | `TG-LAND` | `land` up to `tello_sdk.land_attempts` (3) times until `ok`. |

A guard that lands sends `land` itself and ends the operation as `refused`; the reducer's own `Land` that follows is
absorbed by the idempotent land. Operations: `takeoff(slot)` = `takeoff`, `takeoff_reply`, `settle`, `slot_move` and
its retries; `start_lanes` = the stored moves in order, pausing after the current move on `Hold`; `return_home` =
stop the moves, `return_moves`, then land; `land`.

### 5.3 MAVLink client

The client is the GCS: it sends HEARTBEAT at 1 Hz with system id 255, component id 190, type GCS. Its behaviour is
pinned by the 31 behaviours and 72 transcripts of `mavlink_transcripts.json` (task W0-3; ArduCopter 4.6.3 and 4.7.3,
PX4 1.17.0): connect, refuse other autopilots and non-multirotors, message intervals (`GLOBAL_POSITION_INT` 5 Hz;
`SYS_STATUS`, `BATTERY_STATUS`, `GPS_RAW_INT`, `EXTENDED_SYS_STATE` 1 Hz), home on request, autopilot version,
`COMMAND_LONG` with up to 3 tries 1 s apart, parameter reads by name with aliases, the mission upload protocol,
start, hold, resume, return, land with escalation, telemetry, mode report and link liveness. The 18-message subset:
HEARTBEAT, SYS_STATUS, BATTERY_STATUS, GPS_RAW_INT, GLOBAL_POSITION_INT, HOME_POSITION, EXTENDED_SYS_STATE,
STATUSTEXT, COMMAND_LONG, COMMAND_ACK, PARAM_REQUEST_READ, PARAM_VALUE, MISSION_COUNT, MISSION_REQUEST_INT,
MISSION_ITEM_INT, MISSION_ACK, MISSION_CURRENT, AUTOPILOT_VERSION.

Mapping of reducer commands to the transcript operations: `Upload` is `upload_mission`, `Takeoff` is `start`,
`Hold` is `hold`, `Resume` is `resume`, `ReturnHome` is `return_home`, `Land` is `land`; their results map to
`CommandResult` `ok`, `refused` and `timeout` one to one.

The commanded flag (MAV-29) is what R8 and R12 read. It is true while the vehicle's mode role matches the role the
phone last commanded and got accepted: start and resume command `mission` (which also allows `takeoff`, and `return`
once `MISSION_CURRENT` shows the last item), hold commands `hold`, return commands `return`, land commands `land`. At
connect the current role counts as commanded, and heartbeats that arrive while a mode command waits for its ACK are
not judged. So the mission's own final return is commanded on both autopilots (ArduPilot stays in AUTO; PX4 switches
to AUTO.RTL at the last item), and the autopilot's failsafe return, a pilot's mode or the autopilot's own critical
land is not, which R8 turns into `EXTERNAL`.

### 5.4 Video

Tello raw H.264 NAL reassembly is moved from `TelloFrameSource.kt:213-283`. MAVLink RTP/H.264 is depacketized per
RFC 6184 (single NAL units and FU-A; STAP-A is dropped with a counter), pinned by `rtp_vectors.json`. Decoders:
Android MediaCodec (extracted), iOS VideoToolbox. Fly needs at least one drone with live video; a MAVLink drone
without video may fly a zone.

## 6. Preflight checks

`RunPreflight(id)` runs these checks and returns every problem as a code plus numbers; the UI words them (for example
"GPS 5 sats, need 8" or "Move drone 2 about 12 m right").

### 6.1 Autopilot failsafes

The port of `failsafe_problems` (`flightrisk/drone/autopilot.py:301-414`), pinned by `failsafe_vectors.json` (task
W1-2): the autopilot's fence circle at least sqrt(2) times the geofence plus 5 m, its altitude fence above the
ceiling and at most the altitude limit, battery and RC-loss actions, return altitude at or below the slot, and the
system id. With the cap off its 120 m bound becomes the altitude limit.

### 6.2 GCS failsafe (`S-GCS`)

New, because the Python edge flies onboard and has no GCS. Pinned by `gcs_failsafe_cases.json` `gcs`. The check
refuses a MAVLink drone unless losing the phone returns it home. An unreadable parameter fails closed (`unreadable`).

| Autopilot | Check, in order | Problem code |
|---|---|---|
| ArduPilot | `FS_GCS_ENABLE` is 1 (RTL), 3 (SmartRTL or RTL) or 6 (DO_LAND_START or RTL; FlightRisk missions carry no DO_LAND_START). 0, 2 (removed), 4 (SmartRTL or land), 5 (land) and 7 (brake or land) are refused. | `gcs_action_not_return` |
| ArduPilot | `FS_GCS_TIMEOUT` above 0 | `gcs_timeout_unset` |
| ArduPilot | `FS_OPTIONS` without bit 1 (value 2, "continue if in Auto on GCS failsafe"); bit 4, the default 16, is allowed because the mission never flies a pilot-controlled mode | `gcs_continues_mission` |
| ArduPilot | The phone's sysid 255 is accepted: read `SYSID_MYGCS` then `MAV_GCS_SYSID` (MAV-16). 4.6: `SYSID_MYGCS` is 255. 4.7: `MAV_GCS_SYSID` is 255, or `MAV_GCS_SYSID_HI` is at least `MAV_GCS_SYSID` and the range includes 255. Neither name readable: `unreadable` with param `SYSID_MYGCS / MAV_GCS_SYSID`. | `gcs_sysid_mismatch` |
| PX4 | `NAV_DLL_ACT` is 2 (Return); 0, 1 (Hold), 3 (Land), 5 and 6 are refused | `gcs_action_not_return` |
| PX4 | `COM_DL_LOSS_T` above 0 | `gcs_timeout_unset` |
| PX4 | `COM_DLL_EXCEPT` without bit 0 (Mission) or bit 1 (Hold, used by R9); bit 2 (Offboard) is allowed | `gcs_continues_mission` |
| other | any other autopilot | `autopilot_unknown` |

Sources: ArduCopter `Parameters.cpp` (`FS_GCS_ENABLE`, `FS_OPTIONS`, `FS_GCS_TIMEOUT`) and `libraries/GCS_MAVLink/GCS.cpp`
(`MAV_GCS_SYSID`, `MAV_GCS_SYSID_HI`) at the commits of `mavlink_transcripts.json` `sources`; PX4
`src/modules/commander/commander_params.c` (`COM_DL_LOSS_T`, `NAV_DLL_ACT`, `COM_DLL_EXCEPT`) at its commit;
https://ardupilot.org/copter/docs/gcs-failsafe.html; https://docs.px4.io/main/en/config/safety.html.

### 6.3 Altitude limit and cap acknowledgement (`S-ALTITUDE`)

The limit is `altitude_limit_cm` (`flightrisk/params/altitude.py`), pinned by `altitude_vectors.json` (task W1-2):
with `regulatory.altitude_cap_on` (default true) the 120 m cap or a lower known airframe maximum; off only with an
acknowledgement record of the exact Python shape `{"value": false, "ack": {"id": "outside_faa_jurisdiction",
"text_version", "at", "by": "phone"}}` (`acknowledgement_problem`), made for this mission only. As in Python, the cap
cannot go off for a unit with no known airframe maximum, so the acknowledgement sheet also asks for it (10 to 600 m).
The ceiling (section 3) never exceeds the limit; raising it above the registry default needs the registry's
less-safe confirmation. Tello never shows the cap switch (its airframe limit is 10 m). The reducer bounds every
drone by its ceiling (R4) and keeps the acknowledgement for one mission (`capAck`, section 4.10).

### 6.4 Return floor and takeoff battery (`S-BATTERY`)

Pinned by `gcs_failsafe_cases.json` `floor` and `takeoff_battery`.

- Floor change from `current` to `requested`: above the registry's upper bound (90) is refused; raising or keeping
  it is `ok` without a confirmation; lowering below `max(registry lower bound, battery.critical_pct + 1)` is refused
  (16 % on Tello, 20 % on others); any other lowering is `needs_confirmation` until the owner confirms ("Return at
  20 %? The drone may not get home."), then `ok`. Each change is logged as `floor_change`.
- Takeoff: `battery_unknown` without a reading; `battery_below_takeoff` under `battery.min_takeoff_pct` (30);
  `battery_not_above_floor` at or below the floor.

### 6.5 Other checks

GPS fix with at least `gps.min_satellites` (8); home set; for N of 2 or more, each drone's home within
`home.max_offset_cm` (500) of its takeoff point; a live video for at least one drone; Tello temperature
(`tello.temp_refuse_c`, never shown). These are covered by the planner and check tasks' own tests and the E2E
journeys (J40).

## 7. Mission log

Pinned by `log_vectors.json`.

- `L-FORMAT`: JSON Lines, one object per line, ending in `\n`:
  `{"v":1,"t":<ms>,"mission":"<uuid>","seq":<n>,"kind":"<kind>","drone":"<id>"|null,"data":{…}}` with exactly
  these keys in this order and no spaces. `t` is wall-clock milliseconds since the epoch, stamped by the writer.
  `seq` counts written lines from 0. Data keys are sorted by code point. Values are integers, booleans, null,
  strings and lists of strings; there are no floating-point numbers. Strings escape `"` and `\` with a backslash,
  newline, carriage return and tab as `\n`, `\r`, `\t`, other code points below U+0020 as `\u00xx` (lowercase hex),
  and nothing else: `/` and non-ASCII are written raw in UTF-8.
- `L-KINDS`: the kinds and their fields are the `kinds` table of `log_vectors.json`: `plan`, `preflight`,
  `nondefault`, `cap_ack`, `floor_change`, `takeoff`, `lane`, `hold`, `resume`, `alert`, `found`, `return`, `land`,
  `land_all`, `link`, `external`, `battery`, `fence`, `done`. A field that is not listed for its kind, or has the
  wrong type, is dropped; an unknown kind writes nothing and uses no `seq`. The reducer emits the flight kinds
  (section 4.8); the app writes `nondefault`, `cap_ack` and `floor_change` from the Check screen.
- `L-PRIVACY`: alerts and finds log drone, score, time and lat/lon only, never an image, embedding, target photo or
  key. Strings are cut to 64 code points and lists to 16 items.
- `L-RETENTION`: files live in app-private storage as `missions/<uuid>.jsonl`. When a new mission's file is created,
  all files beyond the newest 20 (ordered by the `t` of their first line, then by name) are deleted. Export is the
  system share sheet; the existing "delete local data" paths (`SavedDataEraser.kt`, the iOS Settings delete path)
  erase them.

## 8. Safety and detection (plan sections 2.4 and 2.5)

- **Geofence** (`S-GEOFENCE`). Per drone, a square of half-width `geofence_cm` from the planner around its takeoff
  point, capped by `envelope.max_geofence_cm`. Position: the GPS frame position for MAVLink, dead reckoning for Tello.
  The autopilot's own fence is the backstop (section 6.1).
- **Altitude** (`S-ALTITUDE`). Section 6.3 and R4.
- **Battery** (`S-BATTERY`). Section 6.4, R3 and R5. ArduPilot's percentage counts mAh since boot, so a partly used
  pack reads 100 %; the failsafe check requires `BATT_ARM_VOLT`, and a missing or stale reading counts as the floor.
- **Link loss** (`S-GCS`). Tello: keepalive under 15 s (10 s), loss after `link.loss_detect_s`, then R7. MAVLink:
  the phone is the GCS (heartbeat 1 Hz, sysid 255), preflight requires a GCS failsafe that returns home
  (section 6.2), and R7 sends nothing while the link is down.
- **Land all** (`S-LANDALL`). R1, enabled by `landAllEnabled` only. Per-drone result: sent, acknowledged or no answer,
  shown like the Ground tab's LAND ALL result. MAVLink sends `MAV_CMD_NAV_LAND` up to 3 times, then `DO_SET_MODE`
  LAND (MAV-27); Tello sends `land` up to 3 times (`TG-LAND`).
- **Lifecycle** (`S-LIFECYCLE`). The runner lives at application scope; the screen stays on while flying; a one-line
  hint says "Keep FlightRisk open while flying". iOS suspends apps in the background, so heartbeats stop and the GCS
  failsafe returns MAVLink drones, and the Tello lands by itself. Android sends `AppStop` from `onDestroy`.
- **Detection alerts.** The pipelines are unchanged. In phone-only mode the frame source is the mission's video
  (Android `MissionFrameSource`, iOS `DirectDroneLink`), each serving the newest frame across drones once and
  dropping frames older than 2 s. Each frame carries its drone id and that drone's position, so an alert names the
  drone and a lat/lon and becomes `MatchAlert` (R9).

## 9. Case files

Common to every case: `id` (unique across files), `title`, `rules` (one or more ids of `rules.json`), optional
`note`. Each file's `semantics` list says how to run it. A Kotlin or Swift test reads the file through the fixture
helpers (`flightrisk.fixturesDir`, the Swift package-relative path) and runs every case; a case is never skipped.

`mission_scenarios.json`: `plans` (named plan inputs), `preludes` (named step lists, one may extend another) and
`cases`. A step is `{t, event, commands?, logs?, mission?, drones?, land_all_enabled?, cap_ack?}`; section 4 decides
the outcome. Test harnesses build the plan input's items or moves as empty lists.

## 10. Decisions taken here beyond the plan text

1. R4 bounds each drone by its ceiling (highest slot plus margin, never above the altitude limit), which is the
   returns contract's "ceiling breach lands" and is at least as strict as the plan's "above the altitude limit".
2. R5's stale-battery rule applies only once the drone is airborne under mission control (`CLIMBING`, `LANE`,
   `HOLDING`). During `TAKING_OFF` the start sequence is short and a reading can be missing for reasons that are not
   flight risks; the floor and the land rules still apply there.
3. The target check is carried by `Fly(target_set)`; `READY` means every drone passed its preflight.
4. Events beyond the plan's list: `LinkUp` carries the kind (so Land all works before any plan); `AppStop` keeps the
   Android lifecycle rule; `MatchAlert` and `Found` carry integer score and lat/lon.
5. MAVLink `Takeoff` is the start sequence and flies the whole uploaded mission; `StartLanes` is Tello only.
6. A Tello lane or return move is never retried after a refusal (it may have been partly flown); only the slot move
   is.
7. A return or land decided while a drone is lost is sent when its link returns; Land and Land all are also sent to
   it at once.
8. Land all goes to every drone with a control link, landed and on-ground drones included, because it must never
   read mission state.
9. The GCS check also refuses ArduPilot `FS_GCS_ENABLE` 4 (it may land in place), `FS_OPTIONS` bit 1 and PX4
   `COM_DLL_EXCEPT` bits 0 and 1, because each would keep a drone flying without the phone.
10. `gcs_failsafe_cases.json` also holds the return floor and takeoff battery cases, so the check tasks (K2, S2) run
    one hand-authored file.

## 11. Open questions (work proceeds on the defaults)

- Q1: "Found" ends the search and every drone returns home (R11); `find.on_find_policy` `land_all` is not used.
- Q2: turning the cap off needs a known airframe maximum, asked on the acknowledgement sheet.
- Q3: several MAVLink drones join the phone's hotspot or a travel router; v1 allows up to 4.
- Q4 (new): `FS_GCS_TIMEOUT` and `COM_DL_LOSS_T` are only required to be set; an upper bound would need a registry
  row.
