# FlightRisk phone-only mission: plan (v1)

Status: plan only. Base: origin/main `baa4b1d`, integration branch `feature/phone-standalone-mission`. Every `file:line` citation is at `baa4b1d`. Nothing in the repository was changed. External facts carry a URL or are labelled ASSUMPTION.

## 0. Summary

Goal: the Android app and the iOS app each run a complete search-and-rescue mission (plan, preflight, takeoff, lanes, return home, land) with one or more real drones and no ground station.

Owner decisions honoured throughout: Tello is development-only and production units are PX4 or ArduPilot over MAVLink, with type specifics only inside adapters and no Tello tuning facts shown to users; the 120 m cap is on by default and goes off only with a per-mission "outside FAA jurisdiction, fully responsible" acknowledgement; the return floor is 25 % (Tello) or 30 % (others), lowerable per drone only after a confirmation and never to or below the 15 % critical level, where the drone lands in place; drones return home when the mission completes; search uses drone video only; "Land all" reaches every drone the phone controls and is enabled whenever any control link exists, never tied to search state; no agent connects to or commands a real drone.

Shape of the work:

- One mission core, specified once (section 2) and implemented twice: a new pure-JVM Gradle module `mobile/mission` (the pattern of `mobile/contract`, `mobile/contract/build.gradle.kts:1-6`) and new SwiftPM targets `MissionCore` and `DroneLinks` in `ios/FlightRiskGround/Package.swift` (the pattern of `GroundProtocol` and `PersonVision`, `Package.swift:25-57`). Both run the same golden vectors in `tests/fixtures/mission_core/`, generated from the Python code where a Python source exists (the pattern of `tests/fixtures/mobile_contract` and `tests/fixtures/plan_geometry_vectors.json`).
- Drone adapters (Tello UDP, MAVLink UDP) live in the same pure modules, so they are tested on the JVM and on macOS against fakes and SITL without a device.
- The apps add a short mission flow (five screens) and keep ground-link mode as an option.
- The E2E Maestro suite of the existing plan (`e2e-ui-test-plan.md`, 16 PRs) is built as part of this work and extended with 16 phone-only journeys.
- Addendum (section 8): in-app diagnostics logging with three levels, shared upload (Sentry by default, Firebase Crashlytics optional, Grafana Loki additional), consent with an EU, EEA and UK first-launch choice, a location-precision setting, a tested scrubber, and dual networking (drone traffic on the Wi-Fi, everything else on mobile data).
- Spec note: `docs/design/hardware-profiles/spec-v1.md:37` and `requirements.md:801` (MOB-5) list "the Android direct single-Tello mode" as a non-goal, and `design.md:158` records the Android direct-mode landing at 10 % as unchanged. The owner's decision for this work supersedes those lines; task D1 amends them.

## 1. V1 scope: drones, links and video per platform

### 1.1 What v1 flies

| Item | Android | iOS | Notes |
|---|---|---|---|
| Tello (development only) | 1 drone, UDP 8889 commands, 8890 state, 11111 raw H.264, over the Tello's own Wi-Fi | Same; new direct client (the app has none today, `mobile/README.md:7`) | Ports from `FlightRiskConfig.kt:240-243` and `FlightRiskConfig.swift:71-74`. Several Tellos need station mode and per-drone video ports (SDK 3.0); out of v1. |
| PX4 or ArduPilot over MAVLink 2 | 1 to 4 drones, UDP over Wi-Fi | 1 to 4 drones, UDP over Wi-Fi | 4 matches the SITL harness (`sitl-SITL_READY.md`, `sitl-up.sh` count 1-4) and four altitude slots 5 m apart. Autopilot type comes from HEARTBEAT (`MAV_AUTOPILOT` 3 ArduPilot, 12 PX4); any other is refused. |
| Wi-Fi topology | One drone: join the drone's Wi-Fi bridge. Several: the drones' bridges join the phone's hotspot or a travel router the phone is on | Same, with Personal Hotspot | Unicast only. Each MAVLink drone profile is either `host:port` (the phone sends first) or `listen:port` (default 14550: the phone waits for the bridge's unicast packets and replies to their source). A bridge that only broadcasts must be set to unicast for iOS. A travel router is a network, not a ground station. |
| Android USB serial telemetry | **Out of v1** | n/a | iOS has no USB serial path without MFi, so the two apps would diverge; it adds a dependency, a permission flow and no CI coverage. The core's `MavTransport` interface leaves room for it. |
| MAVLink video | RTP/H.264 over UDP, port 5600 + drone index | Same | QGroundControl's convention (UDP port 5600, `application/x-rtp ... H264`): https://discuss.ardupilot.org/t/difference-in-gstreamer-between-qgc-and-mp/40099 and QGC's VideoReceiver README (https://squid.nt.tuwien.ac.at/gitlab/platzgummer/qgroundcontrol/raw/26a4db5c495f31eb442cf27a3549d634f25531f4/src/VideoReceiver/README.md). **RTSP is out of v1**: Android MediaCodec and iOS AVFoundation have no RTSP client, so it needs a new library on each platform. A MAVLink drone with no video may fly a zone, but Fly needs at least one drone with live video, since search uses drone video only. |
| Phone camera | Never a search source | Never | Unchanged rule (`FrameSource.swift:3-5`). |

Network facts that shape v1:

- iOS needs Apple's multicast entitlement to send or receive broadcast or multicast on a device (https://developer.apple.com/forums/thread/655920, https://developer.apple.com/news/?id=0oi77447). v1 therefore uses unicast only: the phone sends first (MAVLink heartbeats to `host:port`; Tello `command` to 192.168.10.1:8889) and reads replies on the same socket. Broadcast discovery is out. The local-network permission prompt still applies; `NSLocalNetworkUsageDescription` (`ios/project.yml`, Info.plist block) is reworded to name drones.
- Android has no network binding today (no `bindSocket` or `bindProcessToNetwork` in `mobile/app/src/main`). A Wi-Fi with no internet may lose the default route to cellular, so v1 binds the drone sockets to the Wi-Fi `Network` (tasks N1 and N2; section 8.7).
- Tello lands by itself about 15 s after its last command (Tello SDK 2.0 User Guide, https://xcopter.com/download/Tello%20SDK%202.0%20User%20Guide.pdf). The existing keepalive sends `rc 0 0 0 0` every 10 s (`TelloConnection.kt:420-468`, `FlightRiskConfig.kt:244`).

### 1.2 MAVLink library choice

| Option | Licence | Verdict | Reason |
|---|---|---|---|
| MAVSDK-Java plus mavsdk_server AAR (https://github.com/mavlink/MAVSDK-Java) | BSD-3-Clause | Rejected | Its README states mavsdk_server "is not compatible for running on x86 and x86_64 Android images", which rules out the emulator E2E journeys in CI. It also adds gRPC, a native server per ABI and a local port. |
| MAVSDK-Swift (https://github.com/mavlink/MAVSDK-Swift) | BSD-3-Clause | Rejected | Needs the mavsdk_server binary framework, gRPC and RxSwift; heavy for an 18-message subset, and the runtime cannot run inside a pure SwiftPM test target on macOS without the binary. |
| mavlink-kotlin (https://github.com/divyanshupundir/mavlink-kotlin, `com.divpundir.mavlink`) | Apache-2.0 | **Chosen for Android** | Pure Kotlin (Multiplatform), typed messages for the common and ardupilotmega dialects, a coroutines adapter and a UDP client connection (https://divyanshupundir.github.io/mavlink-kotlin/connections/connection-udp/com.divpundir.mavlink.connection.udp/index.html). Runs in the pure-JVM `mobile/mission` module and on x86_64 emulators. Pin the newest 1.2.x on Maven Central (1.2.15 was the newest seen; ASSUMPTION until the worker checks). FlightRisk keeps its own transport so tests can swap UDP for loopback or SITL TCP. |
| Hand-written MAVLink 2 codec for the subset ("MAVLinkLite") | FlightRisk's GPL-3.0-or-later (`LICENSE`) | **Chosen for iOS** | 18 messages (section 2.6). No binary, no new dependency, runs in `swift test` on macOS. Field layouts and CRC_EXTRA bytes come from the MAVLink XML; correctness is pinned by golden frames that `pymavlink` encodes (its generated code is MIT and the tool LGPL-3.0, https://github.com/ArduPilot/pymavlink; used only by a fixture generator, never shipped). ASSUMPTION: no maintained pure-Swift MAVLink codec exists; the mavgen Swift output (https://mavlink.io/en/) generates whole dialects. |

All licences are compatible with the project's GPL-3.0-or-later (`docs/licensing.md:5`). Android's licence screen gets the mavlink-kotlin entry (`mobile/app/config/aboutlibraries/`).

Both MAVLink clients follow one behaviour spec (section 2.6) and are tested against the same golden frames and the same scripted transcripts, so the two codecs cannot drift.

### 1.3 Out of v1

RTSP video; broadcast discovery; several Tellos; Android USB serial; obstacle avoidance on the phone (the MiDaS guard, `ObstacleGuard.kt`, is off in store builds today, `DroneManager.kt:55-59`); manual stick or d-pad flight (it bypasses the mission's safety rules; the old direct flow's `FlightControlsOverlay.kt` leaves the user path); search patterns other than the coordinator's parallel track; writing autopilot parameters from the phone (v1 reads and refuses, like `link.require_failsafes`, `flightrisk/params/table.py:337-339`); a background mission on iOS (section 2.4; risk H4).

## 2. Shared mission core spec

### 2.1 Where it lives, and what is reused

| Part | Kotlin (`mobile/mission`, package `com.flightrisk.mission`, JDK-only like `mobile/contract`) | Swift (`ios/FlightRiskGround`) |
|---|---|---|
| Params, planner, preflight checks, state machine (with the in-flight rules), log | `params/`, `plan/`, `checks/`, `machine/`, `log/` | target `MissionCore` (no dependencies) |
| Adapters, transports, MAVLink, video depacketizing, H.264 decode, runner | `drone/tello/`, `drone/mavlink/`, `video/`, `runtime/` (H.264 decode stays in the app: MediaCodec) | target `DroneLinks` (depends on `MissionCore`; Network.framework and VideoToolbox, both on macOS too) |
| App glue and UI | `mobile/app/.../mission/`, `ui/mission/` | glue in `ios/FlightRisk/Mission/`; screens in target `MissionUI` (in the package so parallel tasks never touch the generated `project.pbxproj`; the app injects the plan canvas) |

Reused, not rebuilt: the Tello protocol and NAL reassembly (`TelloConnection.kt`, `TelloFrameSource.kt:213-283`, moved into the core); the Android MediaCodec decoder (`TelloFrameSource.kt:96-145, 287-420`, extracted); the plan canvas and its lane tracing (`PlanGeometry.kt:154`, `PlanGeometry.swift:181`, `ui/ground/PlanCanvas.kt`, `UI/Ground/PlanGridView.swift`), fed a contract `FleetPlan` built from the mission plan; the search pipelines and alerts (`SearchPipeline.kt`, `SearchPipeline.swift`, `AlertManager`); the iOS `DroneLink` seam (`DroneFrameSource.swift:7-13`) with a new `DirectDroneLink` beside `GroundDroneLink`; the Ground tab's LAND ALL feedback pattern (`GroundViewModel.swift:341-394`, `GroundConsoleScreen.kt:243`); the local-data erasers (`SavedDataEraser.kt`, iOS Settings delete path) for mission logs.

### 2.2 Mission state machine

A pure reducer, identical on both platforms: `step(state, event, nowMs) -> (state', commands)`. Adapters execute commands and feed results back as events. No I/O, no clocks, no threads inside it.

Mission states: `IDLE -> PLANNED -> CHECKING -> READY -> FLYING -> RETURNING -> DONE`, plus `LANDING_ALL` (terminal until a new plan). `FLYING` covers takeoff, climb, lanes and holds; per-drone detail is in the drone state.

Drone states: `LINKED`, `CHECK_FAILED(reasons)`, `READY`, `TAKING_OFF`, `CLIMBING`, `LANE(i)`, `HOLDING(cause)`, `RETURNING(cause)`, `LANDING(cause)`, `LANDED`, `LOST`, `EXTERNAL` (the autopilot or a pilot changed mode; the phone then sends only Land).

Events: `Plan(input)`, `Check`, `Fly`, `EndAll`, `LandAll`, `LandOne(id)`, `Resume(id)`, `MatchAlert(id, score, latlon)`, `NotThem(id)`, `Found(id)`, `Telemetry(id, snapshot)`, `LinkUp(id)`, `LinkDown(id)`, `CommandResult(id, cmd, ok|refused|timeout)`, `PreflightResult(id, problems)`, `Tick`.

Commands: `RunPreflight(id)`, `Upload(id, items)` (MAVLink) or `Lanes(id, moves)` (Tello), `Takeoff(id, slotCm)`, `StartLanes(id)`, `Hold(id)`, `Resume(id)`, `ReturnHome(id, cause)`, `Land(id, cause)`, `Log(entry)`.

Rules, highest priority first. A land decision always beats a return decision, which beats continuing (returns contract section 13, `plan-RETURNS-CONTRACT.md:523-545`).

| # | Trigger | Tello | MAVLink |
|---|---|---|---|
| R1 | `LandAll`, from any state and any screen | Mark first: every later command for every drone is dropped except `Land`. Then `Land` to every drone with a control link, in parallel (returns contract 8.1-8.2). Terminal until a new plan. | Same |
| R2 | `LandOne(id)` | `Land(id)`, terminal for that drone | Same |
| R3 | Battery at or below `battery.critical_pct` (15) | Land in place | Land in place (the autopilot's own critical action may act first; it is accepted as `EXTERNAL`) |
| R4 | Altitude above the altitude limit (section 2.4) | Land | Land (ceiling breach lands, returns contract section 13 table) |
| R5 | Battery at or below the drone's return floor, or no fresh battery reading for `link.drone_stale_s` while airborne (returns contract B3) | Return home | Return home |
| R6 | Position outside the drone's geofence (plus `envelope.fence_breach_margin_cm` on GPS units) | Land (`link.loss_action` Tello is `land`, `table.py:334-336`) | Return home |
| R7 | Link lost (`link.loss_detect_s`, 3 s, without state packets) | Mark `LOST`; keep sending `land` once a second; the Tello lands by itself about 15 s after its last command | Mark `LOST`; the autopilot's GCS failsafe returns home (checked at preflight, section 2.4); on reconnect show the autopilot's mode, never resume by itself |
| R8 | A mode change the phone did not command | n/a | `EXTERNAL`: no more mission commands; Land and Land all still sent |
| R9 | `MatchAlert(id)` | `Hold(id)`; other drones continue | Same |
| R10 | `NotThem(id)` | Suppress the track (existing `suppressTrack`), `Resume(id)` | Same |
| R11 | `Found(id)` | The search is complete: every drone returns home; the location is logged and offered as a map link (open question Q1) | Same |
| R12 | Last lane done, or `EndAll` | Return home, then land at home | The uploaded mission ends with `NAV_RETURN_TO_LAUNCH`, so the drone returns even without the phone |
| R13 | All drones `LANDED` | `DONE` | `DONE` |

`Fly` is accepted only in `READY` (every drone passed its preflight and a target photo is set). Takeoffs are staggered by `plan.takeoff_stagger_s` (2 s). No command is ever sent without an owner-initiated `Fly`, `EndAll`, `LandAll` or `LandOne`, or a rule above.

### 2.3 Lane planner (port of `fleet_scale.py` essentials)

Ported, with the Python code as the reference for golden vectors:

- `scale_for(environment, n, camera...)` and `field_scale(...)` (`fleet_scale.py:157-258, 311-351`): zones across the width, lanes inset by half the nadir swath and spaced at most `swath * (1 - overlap)`, takeoff x per zone, the derived geofence (farthest lane point plus 5 m), coverage fraction and note, and every refusal (`ValueError` text becomes a refusal id plus numbers; the UI words it).
- `ROOM_SCALE` (`fleet_scale.py:141-148`) for Tello: 400 x 400 cm, 75 cm strips, slots 100 and 130 cm, 500 cm fence.
- `nadir_swath_m` (`coverage.py:326-335`).
- The coordinator's zone and lane generation (`coordinator.py:1090-1140`, using `split_parallel_track_zones` and `generate_parallel_track`, `search.py:139-173, 296-318`, and `_split_long_move`, `search.py:59-73`).
- The plan frame and lat/lon conversion `frame_to_latlon` and `latlon_to_frame` (`flightrisk/drone/geo.py:124-185`), tested against the existing `frame` vectors in `tests/fixtures/plan_geometry_vectors.json`.

Phone-side rules on top of the port:

- Field slots: the registry's `plan.alt_slots_cm` (generic 1000, 1500, `table.py:298-299`) extended upward by `plan.min_slot_separation_cm` (500) to N slots. The user sets one "Height" (the lowest slot); the others follow. Finding: `field_scale`'s own default is (15, 20) m (`fleet_scale.py:161`), not the registry's; the phone follows the registry.
- Takeoff points follow `field_scale`: each drone takes off at its own zone's takeoff point (`edge_settings`, `fleet_scale.py:125-137`). This keeps homes a zone apart, so the autopilots' own returns never descend through each other. The plan anchor is drone 1's home (MAVLink) and the heading is the phone's compass heading when the user taps "Set direction" (north if there is no compass). For N >= 2, preflight requires each drone's home within `home.max_offset_cm` (500) of its takeoff point and shows "Move drone 2 about 12 m right" otherwise.
- MAVLink output per drone: a mission of `NAV_TAKEOFF` to the slot, one `NAV_WAYPOINT` per lane end with collinear segments merged (the 5 m Tello segmentation does not apply, `fleet_scale.py:21-23`), `DO_CHANGE_SPEED` from `move.speed_cm_s` (300), and a final `NAV_RETURN_TO_LAUNCH`; frame `MAV_FRAME_GLOBAL_RELATIVE_ALT_INT`. ArduPilot gets a home placeholder at sequence 0; PX4 does not (adapter detail).
- Tello output: the relative moves of the room plan; return home is the net displacement flown back (x, then y, each split at 500 cm), then land. Any refusal during the return lands in place.
- The plan is also emitted as a contract `FleetPlan` so the existing canvas draws it unchanged.

### 2.4 Safety

- **Geofence.** Per drone, a square of half-width `geofence_cm` from the planner around its takeoff point (the registry meaning, `table.py:282`), capped by `envelope.max_geofence_cm`. Position: GPS frame position for MAVLink; dead reckoning from acknowledged moves for Tello. The autopilot's own fence is the backstop, checked at preflight by the ported `failsafe_problems` (`autopilot.py:301-414`): circle radius at least sqrt(2) x geofence + 5 m, altitude fence above the ceiling and at most the altitude limit.
- **Altitude cap.** Limit = `altitude_limit_cm` (`flightrisk/params/altitude.py`): with `regulatory.altitude_cap_on` (default true, `table.py:672-677`) the 120 m cap or a lower known airframe maximum; off only with an acknowledgement record of the exact Python shape `{"value": false, "ack": {"id": "outside_faa_jurisdiction", "text_version", "at", "by": "phone"}}` (`altitude.py:28, 102-129`), made for this mission only and dropped when it ends. As in Python, the cap cannot go off for a unit whose airframe maximum is unknown, so the acknowledgement sheet also asks for it (open question Q2). The ceiling is derived (highest slot + `envelope.ceiling_margin_cm`); raising it above the registry default needs the registry's less-safe confirmation. Tello never shows the cap switch (its airframe limit is 10 m, `table.py:306-308`). With the cap off, the ported `failsafe_problems` takes the altitude limit as its 120 m bound (`autopilot.py:228`); with it on, its results equal Python's.
- **Battery.** Return floor default `battery.return_floor_pct` 25 Tello, 30 others (`table.py:551-552`). Per drone, lowering needs an explicit confirmation naming the value; the lowest allowed is max(registry lower bound, `battery.critical_pct` + 1), so 16 % on Tello (the registry allows 15, `table.py:552`; the owner's rule is stricter) and 20 % on others. Raising needs no confirmation. Takeoff needs at least `battery.min_takeoff_pct` (30) and more than the floor. Critical (15) lands in place.
- **Link loss.** Tello: keepalive under 15 s (kept at 10 s); phone-side loss after `link.loss_detect_s`. MAVLink: the phone is the GCS; it sends HEARTBEAT at 1 Hz (type GCS, system id 255) and preflight also refuses unless the GCS failsafe returns home: ArduPilot `FS_GCS_ENABLE` a return value and `FS_GCS_TIMEOUT` set, the GCS id parameter matching 255 (https://ardupilot.org/copter/docs/gcs-failsafe.html); PX4 `NAV_DLL_ACT` return and `COM_DL_LOSS_T` set (https://docs.px4.io/main/en/config/safety.html). Python has no GCS check because its edge flies onboard; this is new, hand-authored vectors. ASSUMPTION: ArduCopter 4.7 renamed the GCS id parameter (as it renamed `RTL_ALT` to `RTL_ALT_M`, `autopilot.py:238-243`); the adapter reads both names and SITL 4.7.3 confirms.
- **Land all.** R1. Enabled whenever any adapter holds a control link (socket open and at least one packet received since connect, even if stale now). It never reads mission or search state. Per-drone result: sent, acknowledged, or no answer, shown like the Ground tab's LAND ALL result. MAVLink sends `MAV_CMD_NAV_LAND` up to 3 times, then `DO_SET_MODE` LAND; Tello sends `land` up to 3 times.
- **Lifecycle.** The runner lives at application scope, not in a screen. The screen stays on while flying. iOS suspends apps in the background, so heartbeats stop and the GCS failsafe returns MAVLink drones; the Tello lands by itself. A one-line hint says "Keep FlightRisk open while flying". Android keeps today's rule that destroying the app while a Tello flies sends `land` (`DroneManager.kt:221-244`).
- **Tello guards.** Ported from `flight_guards.py` (incident notes at `flight_guards.py:1-40`): wait for a settled height after takeoff, land if the takeoff reply is late, bound descents by the time-of-flight sensor, retry only the transient refusals, cap refusals per flight. Defaults come from the FACT rows (`takeoff.*`, `tello.refusals_per_flight`); none is user-facing.

### 2.5 Detection alerts

The pipelines are unchanged. In phone-only mode the frame source is the mission's video: Android `MissionFrameSource` (a `FrameSource`), iOS `DirectDroneLink` (a `DroneLink`), each serving the newest frame across drones once and dropping frames older than 2 s (the rule of `DroneFrameSource.swift:25-27` and the Android fix in #265). Each served frame carries its drone id and that drone's position, so an alert names the drone and a lat/lon and triggers R9.

### 2.6 Adapter behaviour spec (both platforms)

MAVLink client: wait for a vehicle HEARTBEAT and record its system id, component id and autopilot; request message intervals (`GLOBAL_POSITION_INT` 5 Hz; `SYS_STATUS`, `BATTERY_STATUS`, `GPS_RAW_INT`, `EXTENDED_SYS_STATE` 1 Hz; `HOME_POSITION` on request); send `COMMAND_LONG` with up to 3 tries 1 s apart, raising `confirmation`, until `COMMAND_ACK`; read parameters by name with retries, decoding values byte-wise on PX4 and by C cast on ArduPilot (https://mavlink.io/en/services/parameter.html); upload missions with the mission protocol (`MISSION_COUNT`, `MISSION_REQUEST_INT`, `MISSION_ITEM_INT`, `MISSION_ACK`); arm, start, hold (ArduPilot GUIDED hold, PX4 Hold), resume (AUTO or MISSION), return (`MAV_CMD_NAV_RETURN_TO_LAUNCH`), land (`MAV_CMD_NAV_LAND`). The per-autopilot start sequence is fixed by SITL runs on ArduCopter 4.6.3 and 4.7.3 and PX4 1.17.0 SIH. Message subset: HEARTBEAT, SYS_STATUS, BATTERY_STATUS, GPS_RAW_INT, GLOBAL_POSITION_INT, HOME_POSITION, EXTENDED_SYS_STATE, STATUSTEXT, COMMAND_LONG, COMMAND_ACK, PARAM_REQUEST_READ, PARAM_VALUE, MISSION_COUNT, MISSION_REQUEST_INT, MISSION_ITEM_INT, MISSION_ACK, MISSION_CURRENT (lane progress), AUTOPILOT_VERSION (18 messages; message intervals are requested with `MAV_CMD_SET_MESSAGE_INTERVAL`).

Tello client: the existing protocol (`command`, `streamon`, `takeoff`, moves of 20 to 500 cm, `land`, `emergency`, state on 8890), the guards above, and a host parameter (the E2E fake runs on 127.0.0.1 or 10.0.2.2).

Video: Tello raw H.264 NAL reassembly (moved from `TelloFrameSource.kt:213-283`); MAVLink RTP/H.264 depacketizing (RFC 6184 single NAL and FU-A; STAP-A is dropped with a counter). Decoders: Android MediaCodec (extracted), iOS VideoToolbox (new, decoding the committed `e2e/fixtures/tello_testsrc2.h264` in `swift test`).

### 2.7 Mission log and export

JSON Lines, one object per event: `{"v":1,"t":<ms>,"mission":<uuid>,"seq":n,"kind":k,"drone":id|null,"data":{...}}`. Kinds: `plan`, `preflight`, `nondefault`, `cap_ack`, `floor_change`, `takeoff`, `lane`, `hold`, `resume`, `alert`, `found`, `return`, `land`, `land_all`, `link`, `external`, `battery`, `fence`, `done`. Alerts log drone, score, time and lat/lon only: never an image, embedding, target photo or key. Files live in app-private storage (`missions/<uuid>.jsonl`), the newest 20 are kept, export is the system share sheet, and the existing "delete local data" paths erase them.

### 2.8 Golden vectors (`tests/fixtures/mission_core/`)

| File | Made by | Covers |
|---|---|---|
| `params.json` | generated from `flightrisk/params/table.py` | section 3 |
| `plan_vectors.json` | generated: `scale_for`, `field_scale`, a real `FleetCoordinator.plan()` with dummy links, `frame_to_latlon`; 1-4 drones, room and field, several areas, cameras, overlaps and every refusal | 2.3 |
| `altitude_vectors.json` | generated: `altitude_limit_cm`, `acknowledgement_problem` | 2.4 |
| `failsafe_vectors.json` | generated: `failsafe_problems` (ArduPilot 4.6 and 4.7 names, PX4) | 2.4 |
| `rules.json`, `gcs_failsafe_cases.json`, `mission_scenarios.json`, `tello_scenarios.json`, `mavlink_transcripts.json`, `log_vectors.json` | hand-authored spec by example; each case names the rule ids (R1-R13, 2.4 bullets) it covers, and a Python test fails if a rule has no case | 2.2, 2.4, 2.6, 2.7 |
| `mavlink_frames.json` | generated with `pymavlink` (dev-only) | 2.6 codec |
| `rtp_vectors.json` | generated by an RFC 6184 packetizer over synthetic NAL units | 2.6 video |

Generators: `scripts/mission_vectors/*.py` with a driver `scripts/make_mission_core_vectors.py --check`, which regenerates in memory and fails on any difference (the `make_param_golden.py` pattern, `tests/test_param_golden.py:21-23`).

## 3. Parameter defaults and parity

One source of truth: the registry `flightrisk/params/table.py` (`TABLE`, `table.py:684-686`). Nothing on the phone restates a registry number by hand.

- `scripts/export_phone_params.py` reads `TABLE` and writes three files: `tests/fixtures/mission_core/params.json` (the rows the phone uses: id, unit, kind, per-profile default and bounds for `tello` and `generic_multirotor`, safer direction, confirm rule, edit class), `mobile/mission/src/main/kotlin/com/flightrisk/mission/params/PhoneParams.kt` and `ios/FlightRiskGround/Sources/MissionCore/PhoneParams.swift` (generated constants with a "generated, do not edit" header). `--check` regenerates in memory and fails on any byte difference.
- The phone's row list is explicit in the script (about 40 ids: `envelope.*`, `plan.*`, `battery.*`, `link.*`, `gps.min_satellites`, `home.*`, `move.speed_cm_s`, `takeoff.*`, `tello.*` facts, `regulatory.*`, `find.verification_window_s`, `search.required_overlap_pct`). A row id that leaves the registry fails the export.
- Phone-only constants that have no registry row (GCS system id 255, heartbeat 1 Hz, Tello keepalive 10 s, Tello self-landing 15 s, video ports, `MAX_TELLO_DRONES = 1`, `MAX_MAVLINK_DRONES = 4`) sit in one `PHONE_ONLY` table in the same script, each with a source note or URL, and are generated into the same files. Battery floor lower bound = max(registry lower bound, critical + 1) is a rule in the core, tested by vectors.
- Profiles: Tello units use the `tello` column; PX4 and ArduPilot units use `generic_multirotor`. The adapter declares its profile; nothing else branches on drone type.
- User-facing rule: only rows with edit class `UI` are editable on a screen; `READ_ONLY` rows may be shown (the 120 m cap) but not edited; `FACT` rows never appear (owner rule; `table.py:13-14`, `FACT_NOTE` `table.py:52`). A unit test on each platform scans the mission UI string tables and fails if any FACT row id or Tello tuning value label appears.
- Parity tests: `tests/test_phone_params_parity.py` (Python: export `--check`, plus every exported default equals `model_default(id, profile)`); `ParamsParityTest.kt` and `ParamsParityTests.swift` (the generated constants equal `params.json`). CI runs all three (pytest, `:mission:test`, `swift test`).
- Today's Android drone values that disagree with the registry and are replaced in phone-only mode: battery warn 20 and critical 10 (`FlightRiskConfig.kt:238-239`; registry critical 15, return floor 25 or 30). `DroneConfig` keeps only transport values (host and ports).

## 4. UI flow

Mode: one picker, "Fly from this phone" (default when no ground station is set up) or "Use a ground station". It sits on the first mission screen and in Settings. Ground-link mode keeps today's Search and Ground tabs unchanged; phone-only mode shows the Mission flow in the first tab and hides the Ground tab. Target and Settings tabs are unchanged in both modes.

Five screens, one line of hint at most each (a unit test caps hints at 60 characters and titles at 24):

| # | Screen | Content | Hint | Leaves by |
|---|---|---|---|---|
| 1 | Drones | One row per drone: name, type icon, link, battery, video. "+ Add": Tello, or MAVLink with `host:port`. Connect per row. | "Join the drone's Wi-Fi, then Connect." | Next (at least one linked drone) |
| 2 | Plan | Width and depth (m) steppers, Height (m), "Set direction" (phone heading), the existing plan canvas with zones and lanes, coverage %. | "Point the phone at the search area." | Check |
| 3 | Check | Per-drone pass or fail rows with a short reason ("GPS 5 sats, need 8"; "Move drone 2 about 12 m right"); non-default safety values; per-drone return battery (tap to lower, confirm dialog); altitude cap row (MAVLink only; tap to open the acknowledgement sheet). | "Fix every red row to fly." | Fly (all green and a target set) |
| 4 | Fly | Video tile per drone (1 to 4), plan canvas with live positions, per-drone chips (battery, state), the match alert card (Not them, Found). | "Keep FlightRisk open while flying." | End (return all) or automatically when all landed |
| 5 | Done | Duration, coverage flown, finds with map links, Export log, New mission. | none | New mission |

Pinned on screens 1 to 5 and above the tab bar: **Land all** (danger colour, never adjacent to End), enabled by rule R1 and nothing else, with its per-drone result line. End (return all) is the primary button on screen 4. Neither needs a confirmation (spec 9.4, `spec-v1.md:259`).

Dialogs: lower return battery ("Return at 20 %? The drone may not get home." Cancel / Lower), altitude cap off (the acknowledgement text, versioned as `text_version`, a typed airframe maximum, an "I accept" switch, Cancel / Turn off cap), and nothing else.

Identifiers follow the E2E convention `<screen>.<element>[.<id>]`: `mission.mode.phone`, `mission.mode.ground`, `mission.drones.add`, `mission.drones.addTello`, `mission.drones.addMavlink`, `mission.drones.host`, `mission.drone.<n>.connect`, `mission.next`, `mission.plan.width`, `mission.plan.depth`, `mission.plan.height`, `mission.plan.direction`, `mission.plan.check`, `mission.check.row.<n>`, `mission.check.floor.<n>`, `mission.floor.confirm`, `mission.check.cap`, `mission.cap.accept`, `mission.cap.airframeMax`, `mission.cap.confirm`, `mission.fly`, `mission.landAll`, `mission.landAllResult`, `mission.end`, `mission.tile.<n>`, `mission.alert.notThem`, `mission.alert.found`, `mission.done.export`, `mission.done.new`.

Android: `mobile/app/src/main/java/com/flightrisk/app/ui/mission/` (Compose, `testTag` on every control). iOS: SwiftPM target `MissionUI` (SwiftUI, `accessibilityIdentifier` on every control). The texts live in `MissionText.kt` and `MissionText.swift`, the same strings on both.

## 5. Testing

### 5.1 Layers

| Layer | What | Where | Runs in CI |
|---|---|---|---|
| Unit | Reducer, planner, safety rules, params, codecs, depacketizer, log, adapters against in-process loopback fakes | `mobile/mission/src/test`, `ios/FlightRiskGround/Tests/{MissionCoreTests,DroneLinksTests}`, app unit tests (`:app:testDebugUnitTest`, `FlightRiskTests`) | yes |
| Golden vectors | Section 2.8 files, consumed by both platforms; Python checks generation and rule coverage | `tests/test_mission_core_vectors.py`, `tests/test_mission_core_spec_cases.py`, `tests/test_mission_link_vectors.py`, `tests/test_phone_params_parity.py` | yes |
| Fake Tello | UDP shim on 8889/8890/11111 over the repo's simulated Tello (`FakeTelloController`, `flightrisk/drone/tello.py`, used at `edge_device.py:2476-2479`); adds scripted faults: late takeoff reply, `error No valid imu`, silence, battery drain, self-landing 15 s after the last command; writes `commands.jsonl` | `e2e/harness/fake_tello.py` (E2E plan PR3, extended) | yes (E2E) |
| Fake MAVLink vehicle | `pymavlink` kinematic vehicle, ArduPilot or PX4 flavour: heartbeat, parameter table (failsafes correct or deliberately wrong), mission protocol, modes, motion along the mission at `move.speed_cm_s`, battery drain, GCS failsafe return after heartbeat loss, fence breach, RC mode change; streams RTP/H.264 from the committed clip to port 5600 + n; writes `vehicle-<n>.jsonl` | `e2e/harness/fake_mavlink.py` | yes (E2E) |
| SITL | ArduCopter 4.6.3 and 4.7.3, PX4 1.17.0 SIH, 1 to 4 instances (`~/sitl/bin/sitl-up.sh`, `sitl-SITL_READY.md`); proves the start, hold, resume, return, land and parameter sequences on real autopilot code | Opt-in live tests: `MavlinkSitlLiveTest.kt`, `MavlinkSitlLiveTests.swift`, run when `FLIGHTRISK_SITL_ADDRESS` is set (the variable the Python SITL tests use, `pytest.ini:10`) | no (local on the Mac; ASSUMPTION: a Linux SITL CI job is a follow-up) |
| E2E | Maestro journeys on the Android emulator and the iOS simulator; native crawlers; monkey | `e2e/` (E2E plan sections 1-7) | PR smoke (advisory), nightly |

ArduCopter SITL listens on TCP 5760 without MAVProxy (`sitl-SITL_READY.md`), so both cores carry a test-only TCP `MavTransport`; PX4 SIH uses UDP 14540. EKF warm-up takes about 45 s, so the live tests allow 90 s.

### 5.2 E2E suite: the existing plan, built here, plus phone-only journeys

The E2E plan is adopted as written (tool Maestro, `id:` selectors only, debug-only hooks with a release-clean check, PR job advisory, nightly filing off until the owner enables it, screenshots as artifact links only, no images of people in issues, synthetic fixtures only). Changes:

- `e2e/ids.yaml` becomes a directory `e2e/ids/*.yaml`, one file per owning task, merged by `check_ids.py`, so parallel tasks never edit one file.
- J10-J13 (the old Android direct Tello journeys) are retired: the direct flow they drive leaves the user path. J30 (lifecycle) stays. Android: 24 shared + J08 + J30 + 16 new + 4 diagnostics journeys (J47-J50, section 8.9) = 46 journeys; iOS: 24 + 16 + 4 = 44.
- New debug-only hooks (same rules as E2E plan section 3): `e2e.telloHost`, `e2e.mavlinkHosts` (comma-separated `host:port`), `e2e.videoPortBase`, `e2e.heading` (fixed compass heading), `e2e.injectMatch` (a debug button that injects a match alert on drone n; no image involved), `e2e.mode` (phone or ground).
- Emulator networking: the app sends first, so MAVLink and Tello replies return through the emulator's NAT; state and video pushed to the phone need `adb emu redir add udp:8890:8890`, `udp:11111:11111` and `udp:5600:5600` to `udp:5603:5603` (`devices.py`). The simulator shares the host network.

New shared journeys (both apps). Smoke (S) runs on pull requests, full (F) nightly. Oracles read the fakes' logs.

| ID | Journey | Oracle | Tag |
|---|---|---|---|
| J31 | Mode switch phone-only and ground, both ways, relaunch keeps it | the right tabs shown | S |
| J32 | Tello full mission: add, connect, plan, check, fly, lanes, return, land | `commands.jsonl` order: `command`, `streamon`, `takeoff`, slot move, lane moves, return moves, `land` | S |
| J33 | One MAVLink drone (ArduPilot flavour) full mission | mission uploaded, armed, started, RTL item reached, landed within 2 m of home | S |
| J34 | Two MAVLink drones (one ArduPilot, one PX4) full mission | two zones; both missions flown; both land at their own homes | F |
| J35 | Land all while flying | every fake logs a land within 2 s of the tap | S |
| J36 | Land all enabled with a link and nothing flying, after Done, and disabled with no link | button state per step; land sent when tapped pre-flight | F |
| J37 | Battery return floor then critical: drain to 29 % then 15 % | return at the floor, land at critical | F |
| J38 | Lower the return floor: cancel, confirm 20 %, try 15 % (refused) | stored floor 20; log has `floor_change` | F |
| J39 | Altitude cap: Height above 120 m refused; acknowledgement cancel, then accept with airframe maximum; a new mission asks again | log has `cap_ack`; second mission shows the cap on | F |
| J40 | Preflight refusal: fake with `FS_GCS_ENABLE=0` and too few satellites | red rows; Fly disabled; nothing sent but reads | S |
| J41 | MAVLink link loss: fake stops answering, then returns by GCS failsafe | `LOST`, then `EXTERNAL` with the RTL mode shown; Land still sends | F |
| J42 | Tello link loss: fake silent | `LOST`; fake self-lands at 15 s; no crash | F |
| J43 | Match alert (injected): hold, Not them, resume; second alert, Found | the fake logs hold, resume, then RTL for every drone | F |
| J44 | Export the mission log: share sheet opens, cancel | the debug dump lists the file; it has no image or key | F |
| J45 | Geofence breach: fake drifts outside | return home (MAVLink) logged with cause `fence` | F |
| J46 | Lifecycle mid-mission: Android home and resume, `am kill`; iOS background and foreground | MAVLink fake returns by GCS failsafe when heartbeats stop; app shows the state on resume | F |

"Every option" coverage: J24-J28 cover settings, J31-J45 every phone-only option (mode, add Tello or MAVLink, area, height, direction, floor, cap, alert actions, export, Land all, End), and the crawlers explore the rest with the E2E plan's deny-list.

### 5.3 Error reports and issues

As the E2E plan sections 4-6: `report.json` schema `flightrisk-e2e-report/1`, fingerprints, dedupe, rate limit (5 new issues and 10 comments per run), redaction, nightly-only filing with `issues: write`, no images in issues, labels created by the owner's script. Additions: kind `safety` also covers the fake-log oracles of J35, J36, J37, J41, J42 and J45, and `e2e/triage.yml` maps any failure in those journeys to `priority: critical`. Kind `privacy` (J47-J50: a deny-list value or fixture image bytes reaching a fake sink, or an upload after opt-out) is also critical (L10). The fakes' JSONL logs are attached as artifacts, never pasted with tokens (redact.py runs on them).

### 5.4 How to run

Locally on the Mac:

```
python -m pytest -q tests/test_mission_core_*.py tests/test_mission_link_vectors.py tests/test_phone_params_parity.py tests/test_e2e_*.py
python scripts/make_mission_core_vectors.py --check && python scripts/export_phone_params.py --check
(cd mobile && ./gradlew :mission:test :contract:test :app:testDebugUnitTest)
(cd ios/FlightRiskGround && swift test)
python scripts/check_phone_boundaries.py
xcodebuild test -project ios/FlightRisk.xcodeproj -scheme FlightRisk -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:FlightRiskTests
~/sitl/bin/sitl-up.sh arducopter 4.6.3 2 && export FLIGHTRISK_SITL_ADDRESS=tcpout://127.0.0.1:5760 FLIGHTRISK_SITL_ADDRESS_2=tcpout://127.0.0.1:5770
(cd mobile && ./gradlew :mission:test --tests '*SitlLive*'); (cd ios/FlightRiskGround && swift test --filter SitlLive); ~/sitl/bin/sitl-down.sh
python e2e/harness/run_e2e.py --platform android --suite smoke --no-file    # and --platform ios
```

CI: `tests.yml` adds `:mission:test` to the Android job (`tests.yml:116`); the iOS package job already runs every SwiftPM target (`tests.yml:118-127`); pytest picks up the new Python tests (`pytest.ini`). E2E: `e2e-pr.yml` (advisory) and `e2e-nightly.yml` from the E2E plan, with the fakes started by `run_e2e.py`.

## 6. Task decomposition

### 6.1 Rules for every worker

- Branch: `git worktree add <scratch>/wt-<ID> -b task/<ID> feature/phone-standalone-mission`, after every task in "Needs" has merged. Finished tasks merge back with `--no-ff`; the merger reruns the merge gate below. A task whose branch no longer merges cleanly rebases; it never edits a file another task of the same wave owns.
- One session per task. Edit only the files in "Owns"; new test files sit next to the owned code. Read anything.
- Never connect to or command a real drone. Every test transport goes through the loopback guard in the fixture helpers (W0-1), which refuses any address other than 127.0.0.1, ::1 or 10.0.2.2. No Wi-Fi joining, no SITL outside `~/sitl`.
- From wave 2 on, core and app code logs only through the L1 `Diag` facade (section 8) and opens drone sockets only through the N1 network seam.
- There is one review, on the final PR into main, so the "Done when" command is the quality gate: it must exit 0 on a clean checkout of the task branch, and its output goes in the task's merge note.

Gate shorthands (run from the repository root):

- `G-PY`: `python -m pytest -q -p no:cacheprovider`
- `G-VEC`: `python scripts/make_mission_core_vectors.py --check && python scripts/export_phone_params.py --check && python scripts/check_phone_boundaries.py && python scripts/make_diag_vectors.py --check` (the last part from L1 on)
- `G-AND`: `(cd mobile && ./gradlew :mission:test :contract:test :app:testDebugUnitTest :app:assembleDebug --console=plain)`
- `G-SPM`: `(cd ios/FlightRiskGround && swift build && swift test)`
- `G-IOS`: `(cd ios && xcodegen generate && git diff --exit-code FlightRisk.xcodeproj && xcodebuild test -project FlightRisk.xcodeproj -scheme FlightRisk -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:FlightRiskTests)`
- `G-E2E p ids`: `python e2e/harness/run_e2e.py --platform p --journey ids --no-file`
- Merge gate (after every merge): `G-PY && G-VEC && G-AND && G-SPM` (`G-VEC` from wave 1 on).

Paths: `KM` = `mobile/mission/src/main/kotlin/com/flightrisk/mission`, `KT` = `mobile/mission/src/test/kotlin/com/flightrisk/mission`, `SP` = `ios/FlightRiskGround/Sources`, `ST` = `ios/FlightRiskGround/Tests`, `APP` = `mobile/app/src/main/java/com/flightrisk/app`. "PRn" is task n of the E2E plan, built as specified there unless noted.

Shared files and their single owner per wave: `mobile/settings.gradle.kts` and `mobile/mission/build.gradle.kts` (W0-1 only); `mobile/app/build.gradle.kts` (W0-1, L5 in wave 3, PR13 in wave 5); `mobile/build.gradle.kts` (L5); `AndroidManifest.xml` (N2 in wave 2, L5 in wave 3); `CloudPathAuditTest.kt` (N2 in wave 2, L5 in wave 3); `FlightRiskApp.kt` (L5); `ios/FlightRiskGround/Package.swift` (W0-1 only); `ios/project.yml` and `ios/FlightRisk.xcodeproj` (W0-1, PR7, L6, I3, PR14: one per wave); `ios/FlightRisk/FlightRiskApp.swift` (PR7 in wave 2, L6 in wave 3); `MainActivity.kt` (PR4 in wave 2, PR6 in wave 3, A3 in wave 4); `SettingsScreen.kt` and `SettingsView.swift` (L7 and L8 in wave 3, A3 and I3 in wave 4); `PrivacyComplianceTests.swift` (I3); `.gitignore` and `mobile/.gitignore` (L1); `e2e/triage.yml` (L10 in wave 5); `requirements-dev.txt` and `.github/workflows/tests.yml` (W0-1 only); `e2e/ids/` one file per task; `SP/MissionUI/Diagnostics/` belongs to L8, the rest of `SP/MissionUI/` to I2.

### 6.2 Wave 0: scaffolding (3 tasks)

| ID | Task | Tier | Owns | Needs | Done when |
|---|---|---|---|---|---|
| W0-1 | Empty modules and CI hooks: Gradle module `:mission` (JDK 17, kotlinx-serialization-json 1.8.1, mavlink-kotlin pinned, `flightrisk.fixturesDir` set to `tests/fixtures/mission_core`); SwiftPM targets `MissionCore`, `DroneLinks`, `MissionUI` and their test targets; fixture helpers with the loopback guard; app dependencies; `:mission:test` in CI; pymavlink in dev requirements | sonnet | `mobile/settings.gradle.kts`, `mobile/mission/**` (build file, `KM/Placeholder.kt`, `KT/MissionFixtures.kt`, `KT/LoopbackGuard.kt`), `mobile/app/build.gradle.kts` (one dependency line), `ios/FlightRiskGround/Package.swift`, `SP/{MissionCore,DroneLinks,MissionUI}/Placeholder.swift`, `ST/{MissionCoreTests,DroneLinksTests,MissionUITests}/MissionFixtures.swift` (with the guard), `ios/project.yml`, `ios/FlightRisk.xcodeproj/**`, `.github/workflows/tests.yml`, `requirements-dev.txt`, `tests/fixtures/mission_core/README.md` | none | `G-PY && G-AND && G-SPM && G-IOS` |
| W0-2 | PR1 scaffold, with `e2e/ids/` as a directory and `e2e/triage.yml` mapping J35, J36, J37, J41, J42, J45 to critical | haiku | PR1 files, `e2e/ids/README.md` instead of `e2e/ids.yaml` | none | PR1's YAML load command over `e2e/triage.yml e2e/quarantine.yml e2e/labels.yml` |
| W0-3 | MAVLink golden frames (pymavlink), RTP vectors, client transcripts (section 2.6 behaviours, each with a behaviour id) | opus | `scripts/mission_vectors/{mavlink_frames,rtp}.py`, `tests/fixtures/mission_core/{mavlink_frames,rtp_vectors,mavlink_transcripts}.json`, `tests/test_mission_link_vectors.py` | none | `python -m pytest -q tests/test_mission_link_vectors.py` (regenerates and compares; every 2.6 behaviour has a transcript for ArduPilot and PX4) |

### 6.3 Wave 1: specs, vectors, fakes, harness (10 tasks)

| ID | Task | Tier | Owns | Needs | Done when |
|---|---|---|---|---|---|
| W1-1 | Params export, generated constants, parity tests, boundary checker (no FACT ids or Tello tuning names in UI code; no drone-type branches outside `drone/` and `DroneLinks`) | sonnet | `scripts/export_phone_params.py`, `scripts/check_phone_boundaries.py`, `tests/test_phone_params_parity.py`, `tests/fixtures/mission_core/params.json`, `KM/params/**`, `KT/params/**`, `SP/MissionCore/Params/**`, `ST/MissionCoreTests/Params/**` | W0-1 | `python -m pytest -q tests/test_phone_params_parity.py && python scripts/export_phone_params.py --check && G-AND && G-SPM` |
| W1-2 | Python-derived vectors (planner via a real `FleetCoordinator.plan()` with dummy links, frame, altitude and acknowledgement, `failsafe_problems`) and the generator driver (discovers `scripts/mission_vectors/*.py`) | sonnet | `scripts/make_mission_core_vectors.py`, `scripts/mission_vectors/{plan,altitude,failsafe}.py`, `tests/fixtures/mission_core/{plan_vectors,altitude_vectors,failsafe_vectors}.json`, `tests/test_mission_core_vectors.py` | W0-1, W0-3 | `python scripts/make_mission_core_vectors.py --check && python -m pytest -q tests/test_mission_core_vectors.py` |
| W1-3 | Spec by example: rule list, mission scenarios, GCS failsafe cases, Tello guard cases, log vectors; the persisted spec (section 2 of this plan plus the API of the reducer, rules and adapters) | opus | `docs/design/phone-mission/spec.md`, `tests/fixtures/mission_core/{rules,mission_scenarios,gcs_failsafe_cases,tello_scenarios,log_vectors}.json`, `tests/test_mission_core_spec_cases.py` | W0-1 | `python -m pytest -q tests/test_mission_core_spec_cases.py` (schema; every rule has at least 2 cases; every case cites a rule) |
| W1-4 | Fake MAVLink vehicle (ArduPilot and PX4 flavours, faults, RTP video) and its oracles | sonnet | `e2e/harness/fake_mavlink.py`, `e2e/harness/oracles_mavlink.py`, `tests/test_e2e_fake_mavlink.py` | W0-1, W0-2 | `python -m pytest -q tests/test_e2e_fake_mavlink.py && python e2e/harness/fake_mavlink.py --self-test` |
| W1-5 | PR2 harness core; `check_ids.py` merges `e2e/ids/*.yaml`, checks that both apps carry every `mission.*` and `diag.*` id, and takes `--only <prefix>` | sonnet | PR2 files | W0-2 | PR2's command |
| W1-6 | PR3 fixtures, fake Tello, fleet wrapper, oracles; adds fault scripts | sonnet | PR3 files | W0-2 | PR3's command and `python e2e/harness/fake_tello.py --self-test --faults late_takeoff,imu_refusal,silence,drain` |
| W1-7 | MAVLinkLite: Swift MAVLink 2 framing, CRC and the 18-message subset | sonnet | `SP/DroneLinks/MAVLink/Codec/**`, `ST/DroneLinksTests/MAVLink/CodecTests.swift` | W0-1, W0-3 | `G-SPM` (every golden frame encodes byte-identical and decodes; truncated, bad-CRC and unknown frames are skipped) |
| L1 | Diagnostics spec and vectors (8.2-8.5): `diagnostics.md` with the API; `events.json` (events and allowed fields, location fields marked); deny list; scrub cases from a Python reference on `obs_redact.py`; EU, EEA and UK country and time-zone table (hand-authored from the IANA tz database, https://www.iana.org/time-zones) and region cases; consent, location, rate and uploader cases; the `Diag` facades with the sink and poster interfaces and an in-memory pipeline for tests; gitignore entries for every secret file of 8.6; the committed-secrets test | opus | `docs/design/phone-mission/diagnostics.md`, `scripts/make_diag_vectors.py`, `scripts/diag_reference/**`, `tests/fixtures/diag/**`, `tests/test_diag_vectors.py`, `tests/test_no_committed_secrets.py`, `KM/diag/Diag.kt`, `KT/diag/DiagFacadeTest.kt`, `SP/MissionCore/Diag/Diag.swift`, `ST/MissionCoreTests/Diag/DiagFacadeTests.swift`, `.gitignore`, `mobile/.gitignore` | W0-1 | `python scripts/make_diag_vectors.py --check && python -m pytest -q tests/test_diag_vectors.py tests/test_no_committed_secrets.py && G-AND && G-SPM` |
| L2 | Grafana logs-token script (8.6): dry run and apply, scope report on 401 or 403, writes only gitignored files with mode 600; mocked-HTTP tests. The worker runs tests and at most `--dry-run`; `--apply` runs later, from the owner's shell or by the orchestrator after the owner says go | opus | `scripts/grafana_logs_token.py`, `tests/test_grafana_logs_token.py` | none (`--apply` needs L1's gitignore entries) | `python -m pytest -q tests/test_grafana_logs_token.py` (dry run, apply, 403 scope report; the admin token never appears in output, files or argv) |
| N1 | Network seam in both cores: Kotlin `DroneNetwork` (binds each drone `DatagramSocket`, reports availability) with a no-op default; Swift drone `NWParameters` (Wi-Fi required, cellular prohibited) and a path-watch protocol over `NWPathMonitor` | sonnet | `KM/net/**`, `KT/net/**`, `SP/DroneLinks/Net/{DroneNetwork,PathWatch}.swift`, `ST/DroneLinksTests/Net/DroneNetworkTests.swift` | W0-1 | `G-AND && G-SPM` |

### 6.4 Wave 2: core implementations and app preparation (20 tasks)

| ID | Task | Tier | Owns | Needs | Done when |
|---|---|---|---|---|---|
| K1 | Kotlin planner and frame (2.3) | opus | `KM/plan/**`, `KT/plan/**` | W1-1, W1-2 | `G-AND` (all `plan_vectors` and the `frame` cases of `plan_geometry_vectors.json` pass) |
| K2 | Kotlin preflight checks: `failsafe_problems` port, GCS failsafe, altitude limit and acknowledgement, battery floor rules, takeoff checks | opus | `KM/checks/**`, `KT/checks/**` | W1-1, W1-2, W1-3 | `G-AND` (`failsafe_vectors`, `altitude_vectors`, `gcs_failsafe_cases`) |
| K3 | Kotlin reducer (2.2, limits taken as plan input) and mission log (2.7) | opus | `KM/machine/**`, `KM/log/**`, `KT/machine/**`, `KT/log/**` | W1-1, W1-3 | `G-AND` (`mission_scenarios`, `log_vectors`) |
| K4 | Kotlin MAVLink client over mavlink-kotlin; UDP and test-only TCP transports; loopback vehicle for tests; licence entry | opus | `KM/drone/mavlink/**`, `KT/drone/mavlink/**`, `mobile/app/config/aboutlibraries/libraries/com.divpundir.mavlink*.json` | W0-3, W1-1, L1, N1 | `G-AND` (`mavlink_frames` decode; every `mavlink_transcripts` case passes) |
| K5 | Kotlin Tello adapter: protocol moved from `TelloConnection.kt`, guards, host parameter, NAL assembler moved from `TelloFrameSource.kt:213-283`; loopback Tello for tests | opus | `KM/drone/tello/**`, `KM/video/NalAssembler.kt`, `KT/drone/tello/**`, `KT/video/NalAssemblerTest.kt` | W1-1, W1-3, L1, N1 | `G-AND` (`tello_scenarios`) |
| K6 | Kotlin RTP/H.264 depacketizer | sonnet | `KM/video/RtpH264.kt`, `KT/video/RtpH264Test.kt` | W0-3 | `G-AND` (`rtp_vectors`) |
| S1 | Swift planner and frame | opus | `SP/MissionCore/Plan/**`, `ST/MissionCoreTests/Plan/**` | W1-1, W1-2 | `G-SPM` |
| S2 | Swift preflight checks (as K2) | opus | `SP/MissionCore/Checks/**`, `ST/MissionCoreTests/Checks/**` | W1-1, W1-2, W1-3 | `G-SPM` |
| S3 | Swift reducer and mission log (as K3) | opus | `SP/MissionCore/Machine/**`, `SP/MissionCore/Log/**`, `ST/MissionCoreTests/{Machine,Log}/**` | W1-1, W1-3 | `G-SPM` |
| S4 | Swift MAVLink client on MAVLinkLite; Network.framework UDP and test-only TCP; loopback vehicle | opus | `SP/DroneLinks/MAVLink/Client/**`, `ST/DroneLinksTests/MAVLink/Client/**` | W1-1, W1-7, L1, N1 | `G-SPM` (every transcript passes) |
| S5 | Swift Tello adapter, guards, NAL assembler; loopback Tello | opus | `SP/DroneLinks/Tello/**`, `SP/DroneLinks/Video/NalAssembler.swift`, `ST/DroneLinksTests/Tello/**` | W1-1, W1-3, L1, N1 | `G-SPM` (`tello_scenarios`) |
| S6 | Swift RTP depacketizer and VideoToolbox H.264 decoder | sonnet | `SP/DroneLinks/Video/{RtpH264,H264Decoder}.swift`, `ST/DroneLinksTests/Video/**` | W0-3, W1-6 | `G-SPM` (`rtp_vectors`; decodes `e2e/fixtures/tello_testsrc2.h264` to frames of the right size) |
| A1 | Android: extract the MediaCodec decoder from `TelloFrameSource.kt` (behaviour unchanged); the Wi-Fi binding moved to N2 | sonnet | `APP/video/H264Decoder.kt`, `APP/drone/TelloFrameSource.kt`, their tests | W0-1 | `G-AND` (`FrameOnceTest` still green) |
| PR4 | Android tags and `testTagsAsResourceId` | sonnet | PR4 files, `e2e/ids/android-shell.yaml` | W1-5 | PR4's command |
| PR5 | iOS identifiers; replace the label assertion | sonnet | PR5 files, `e2e/ids/ios-shell.yaml` | W1-5 | PR5's command |
| PR7 | iOS debug-only launch hooks plus the mission hooks of 5.2 | sonnet | PR7 files, `ios/project.yml`, `ios/FlightRisk.xcodeproj/**` | W1-5 | PR7's command and `G-IOS` |
| L3 | Kotlin diagnostics pipeline: allowlist, deny list and pattern scrubber, location precision, rate limiter and caps, disk rings, consent and region logic, uploader (batch, gzip, backoff, `Retry-After`, pause while flying, purge), Loki sink | opus | `KM/diag/**` except `Diag.kt`, `KT/diag/**` except `DiagFacadeTest.kt` | L1 | `G-AND` (every `tests/fixtures/diag` case and the leak tests) |
| L4 | Swift diagnostics pipeline, as L3 (the uploader posts through L1's poster interface) | opus | `SP/MissionCore/Diag/**` except `Diag.swift`, `ST/MissionCoreTests/Diag/**` except `DiagFacadeTests.swift` | L1 | `G-SPM` |
| N2 | Android dual network (8.7): `AndroidDroneNetwork` on the N1 seam, `requestNetwork(TRANSPORT_WIFI)` without the internet capability, `bindSocket` for drone sockets, process binding to validated cellular while the drone Wi-Fi has no internet, `CHANGE_NETWORK_STATE`; fake `ConnectivityManager` | opus | `APP/mission/AndroidDroneNetwork.kt`, `mobile/app/src/test/java/com/flightrisk/app/mission/AndroidDroneNetworkTest.kt`, `mobile/app/src/main/AndroidManifest.xml`, `ManifestPermissionTest.kt`, `CloudPathAuditTest.kt` | N1, L1 | `G-AND` |
| N3 | iOS upload route: path-watch choice between `URLSession` and a cellular-only `NWConnection` HTTPS poster (L1's poster interface) | sonnet | `SP/DroneLinks/Net/{UploadRoute,CellularPoster}.swift`, `ST/DroneLinksTests/Net/UploadRouteTests.swift` | N1, L1 | `G-SPM` (route choice with a fake path watch; poster against a loopback server) |

### 6.5 Wave 3: runtimes, SITL proof, screens, sinks (11 tasks)

| ID | Task | Tier | Owns | Needs | Done when |
|---|---|---|---|---|---|
| K7 | Kotlin `MissionRunner` (coroutines): machine plus adapters plus timers plus video routing; full missions against the loopback fakes (1 Tello; 2 MAVLink; Land all; link loss; battery) | opus | `KM/runtime/**`, `KT/runtime/**` | K1-K6 | `G-AND` |
| S7 | Swift `MissionRunner` (actor), as K7 | opus | `SP/DroneLinks/Runtime/**`, `ST/DroneLinksTests/Runtime/**` | S1-S6 | `G-SPM` |
| K8 | Kotlin SITL live tests (opt-in): connect, parameters, failsafe check, upload, arm, start, hold, resume, return, land, on ArduCopter 4.6.3, 4.7.3 and PX4 SIH; fixes to the start sequence go back into K4's files | sonnet | `KT/live/**`, and K4's files for fixes | K4 | `~/sitl/bin/sitl-up.sh arducopter 4.6.3 1 && FLIGHTRISK_SITL_ADDRESS=tcpout://127.0.0.1:5760 (cd mobile && ./gradlew :mission:test --tests '*SitlLive*')`, repeated for 4.7.3 and for `px4 1.17.0` (`udpin://0.0.0.0:14540`, the listen mode), then `sitl-down.sh`; plus `G-AND` |
| S8 | Swift SITL live tests, as K8 | sonnet | `ST/DroneLinksTests/Live/**`, and S4's files for fixes | S4 | as K8 with `swift test --filter SitlLive`; plus `G-SPM` |
| A2 | Android mission screens 1-5, Land all bar, dialogs, `MissionText.kt` (with the dual-network hints of 8.7); built against the runner's state type with fakes, no wiring | sonnet | `APP/ui/mission/**`, `mobile/app/src/test/java/com/flightrisk/app/ui/mission/**`, `e2e/ids/mission-android.yaml` | K3 | `G-AND && python scripts/check_phone_boundaries.py && python e2e/harness/check_ids.py --platform android --only mission` |
| I2 | iOS `MissionUI` screens (canvas injected by the app), as A2 | sonnet | `SP/MissionUI/**` and `ST/MissionUITests/**` except their `Diagnostics/` folders, `e2e/ids/mission-ios.yaml` | S3 | `G-SPM && python scripts/check_phone_boundaries.py && python e2e/harness/check_ids.py --platform ios --only mission` |
| PR6 | Android debug-only hooks plus the mission hooks of 5.2; release-clean check, which also fails on the debug sink override and on the `GRAFANA_API_KEY` value (no Tello seam: the mission's Tello host comes from the hook) | opus | PR6 files except the Tello seam; no Gradle file | PR4 | PR6's command |
| L5 | Android sinks and bootstrap: Sentry (default) and Crashlytics adapters, sink factory from `BuildConfig`, debug-only owner override and the diag E2E hooks of 8.9 (debug and release source sets), init only after consent, SDK privacy options of 8.3; build values from `mobile/secrets.properties` or env; Firebase plugins only when `google-services.json` exists; licence entries | opus | `APP/diag/**`, `mobile/app/src/{debug,release}/java/com/flightrisk/app/diag/**`, `APP/FlightRiskApp.kt`, `mobile/app/build.gradle.kts`, `mobile/build.gradle.kts`, `mobile/app/src/main/AndroidManifest.xml`, `CloudPathAuditTest.kt`, `mobile/app/config/aboutlibraries/libraries/{io.sentry,com.google.firebase}*.json`, `mobile/app/src/test/java/com/flightrisk/app/diag/**` | L3, N2 | `G-AND && (cd mobile && ./gradlew :app:assembleRelease) && python -m pytest -q tests/test_no_committed_secrets.py` |
| L6 | iOS sinks and bootstrap, as L5: sentry-cocoa and FirebaseCrashlytics packages, sink factory from Info.plist keys fed by `ios/Config/Secrets.local.xcconfig`, `#if DEBUG` owner override and diag hooks, a `GoogleService-Info.plist` copy phase that runs only when the file exists | opus | `ios/FlightRisk/Diag/**`, `ios/FlightRisk/FlightRiskApp.swift`, `ios/project.yml`, `ios/FlightRisk.xcodeproj/**`, `ios/FlightRisk/Info.plist`, `ios/Config/Signing.xcconfig`, `ios/FlightRiskTests/Diag*Tests.swift` | L4, N3 | `G-SPM && G-IOS && python -m pytest -q tests/test_no_committed_secrets.py` |
| L7 | Android diagnostics settings (share switch, location, detail, diagnostics id, export), the notice's share line or EU, EEA and UK choice, region signals from `TelephonyManager`, locale and time zone | sonnet | `APP/ui/settings/DiagnosticsSection.kt`, `APP/ui/settings/SettingsScreen.kt` (one call), `APP/ui/privacy/PrivacyNoticeScreen.kt`, `APP/privacy/{PrivacyNoticeText,PrivacyNoticeGate,RegionSignals}.kt`, `mobile/app/src/test/java/com/flightrisk/app/privacy/{PrivacyNoticeTextTest,PrivacyGateTest,RegionSignalsTest}.kt`, `e2e/ids/diag-android.yaml` | L3 | `G-AND && python e2e/harness/check_ids.py --platform android --only diag` |
| L8 | iOS diagnostics settings and notice, as L7; views, texts and region signals in `MissionUI/Diagnostics` so no project file changes | sonnet | `SP/MissionUI/Diagnostics/**`, `ST/MissionUITests/Diagnostics/**`, `ios/FlightRisk/UI/Settings/SettingsView.swift` (one call), `ios/FlightRisk/UI/Onboarding/OnboardingView.swift`, `e2e/ids/diag-ios.yaml` | L4 | `G-SPM && G-IOS && python e2e/harness/check_ids.py --platform ios --only diag` |

### 6.6 Wave 4: integration (4 tasks)

| ID | Task | Tier | Owns | Needs | Done when |
|---|---|---|---|---|---|
| A3 | Android integration (after L7's Settings edit): mode picker, Mission tab, `MissionViewModel` holding the runner at app scope, `MissionFrameSource`, drone profiles and per-mission acknowledgement store, log files and share, keep-screen-on, erasing logs with local data; the old direct flow leaves the user path | opus | `APP/MainActivity.kt`, `APP/ui/navigation/FlightRiskNavHost.kt`, `APP/ui/settings/SettingsScreen.kt`, `APP/privacy/SavedDataEraser.kt`, `APP/mission/**` except `AndroidDroneNetwork.kt`, their tests | K7, A1, A2, PR6, N2, L7 | `G-AND && G-VEC && python e2e/harness/check_ids.py --platform android` |
| I3 | iOS integration: mode picker, `DirectDroneLink`, app model holding the runner, heading, idle timer, store, logs and share, erase path, local-network text | opus | `ios/FlightRisk/UI/Navigation/ContentView.swift`, `ios/FlightRisk/UI/Settings/SettingsView.swift`, `ios/FlightRisk/Mission/**`, `ios/FlightRiskTests/Mission*Tests.swift`, `ios/FlightRiskTests/PrivacyComplianceTests.swift` (local-network wording), `ios/project.yml`, `ios/FlightRisk.xcodeproj/**` | S7, I2, PR7, L6, L8 | `G-SPM && G-IOS && G-VEC && python e2e/harness/check_ids.py --platform ios` |
| L9 | Docs and store forms (8.8): privacy policy, store compliance doc, first-launch notice spec, `PrivacyInfo.xcprivacy` entries, owner setup `docs/diagnostics-setup.md` (8.6 lists); a test that the store answers, the policy's data list and the privacy manifest agree | sonnet | `docs/privacy-policy.md`, `docs/app-store-compliance.md`, `docs/first-launch-notice.md`, `docs/diagnostics-setup.md`, `ios/FlightRisk/PrivacyInfo.xcprivacy`, `tests/test_store_disclosures.py` | L5, L6, L7, L8 | `plutil -lint ios/FlightRisk/PrivacyInfo.xcprivacy && python -m pytest -q tests/test_store_disclosures.py` |
| PR8 | Runner (with `--journey all`), collector, smoke flows; `devices.py` with the mission redirects; per-journey fixture files `e2e/journeys/<id>.yaml` that start the fakes | sonnet | PR8 files, `e2e/journeys/{J01,J06,J09,J15}.yaml` | W1-4, W1-5, W1-6, PR6 | `G-E2E android J01,J06,J09,J15` |

### 6.7 Wave 5: journeys, crawlers, cleanup, docs (11 tasks)

| ID | Task | Tier | Owns | Needs | Done when |
|---|---|---|---|---|---|
| E1 | Journeys J31, J32, J35, J36, J42, J44 (mode, Tello, Land all, export) | opus | `e2e/maestro/flows/J3{1,2,5,6}-*.yaml`, `J42-*.yaml`, `J44-*.yaml`, `e2e/journeys/` files of those ids | A3, I3, PR8 | `G-E2E android J31,J32,J35,J36,J42,J44 && G-E2E ios J31,J32,J35,J36,J42,J44` |
| E2 | Journeys J33, J34, J37-J41, J43, J45, J46 (MAVLink) | opus | their flow and journey files | A3, I3, PR8 | the same two commands for those ids |
| PR9 | Pull request workflow (advisory); smoke = E2E plan's plus J31, J32, J33, J35, J40 | sonnet | PR9 files | PR8, PR7 | PR9's command |
| PR10 | Journeys batch A | sonnet | PR10 files | PR8, A3, I3 | PR10's command |
| PR11 | Journeys batch B (ground mode; flows set `e2e.mode=ground`) | opus | PR11 files | PR8, A3, I3 | PR11's command |
| PR12 | Journeys J08 and J30 (J10-J13 retired; J30 uses J18 and J32) | sonnet | PR12 files | PR8, A3 | `G-E2E android J08,J30` |
| PR13 | Android crawler and monkey | opus | PR13 files, `mobile/app/build.gradle.kts` | PR4, PR6, A3 | PR13's command |
| PR14 | iOS crawler | opus | PR14 files, `ios/project.yml`, `ios/FlightRisk.xcodeproj/**` | PR5, PR7, I3 | PR14's command |
| C1 | Delete Android files of the old direct flow that nothing references (`APP/drone/{DroneManager,SearchPattern,TelloConnection,TelloState,TelloFrameSource}.kt`, `APP/ui/search/{FlightControlsOverlay,TelloStatusBadge}.kt`, their tests); keep anything still referenced | haiku | those files only | A3 | `G-AND` and `! grep -rn "DroneManager\|SearchPattern\|TelloConnection" mobile/app/src` |
| L10 | Diagnostics journeys J47-J50 (8.9) on both apps, the fake Loki and Sentry receiver, and a `privacy` triage rule (critical) | opus | `e2e/harness/fake_log_sink.py`, `tests/test_e2e_fake_log_sink.py`, `e2e/maestro/flows/J4{7,8,9}-*.yaml`, `J50-*.yaml`, `e2e/journeys/J4{7,8,9}.yaml`, `e2e/journeys/J50.yaml`, `e2e/triage.yml` | L5, L6, L7, L8, PR8 | `python -m pytest -q tests/test_e2e_fake_log_sink.py && G-E2E android J47,J48,J49,J50 && G-E2E ios J47,J48,J49,J50` |
| D1 | Docs: `docs/phone-mission.md` (user guide, the dual-network hints of 8.7 and the field checklist of section 7); amend `spec-v1.md:37`, `requirements.md:801`, `design.md:158`; `mobile/README.md:7`, `ios/README.md` | sonnet | those files | A3, I3 | `python -m pytest -q tests/test_param_golden.py tests/test_param_table.py` (design docs are parsed there) |

### 6.8 Wave 6: release gates (3 tasks)

| ID | Task | Tier | Owns | Needs | Done when |
|---|---|---|---|---|---|
| PR15 | Replay generator and untagged-control rollup | sonnet | PR15 files | PR13 | PR15's command |
| PR16 | Nightly workflow, release smoke, filing job (filing off by default) | sonnet | PR16 files | PR9-PR15, E1, E2, L10 | PR16's command |
| F1 | Final gate on the integration branch: every gate, every journey on both platforms, SITL live tests on three autopilots; writes `docs/phone-mission-verification.md` with the outputs; opens nothing | sonnet | `docs/phone-mission-verification.md` | all | `G-PY && G-VEC && G-AND && G-SPM && G-IOS && G-E2E android all && G-E2E ios all` and the K8 and S8 commands |

Then the orchestrator opens the one PR from `feature/phone-standalone-mission` into main for the single review.

### 6.9 Counts and critical path

62 tasks in 7 waves (49 mission tasks plus the addendum's L1-L10 and N1-N3): wave 0 has 3 (merged), wave 1 has 10, wave 2 has 20, wave 3 has 11, wave 4 has 4, wave 5 has 11, wave 6 has 3. By tier: 30 opus, 30 sonnet, 2 haiku. The addendum adds 8 opus (L1-L6, L10, N2) and 5 sonnet (L7-L9, N1, N3).

Critical path (7 tasks, one per wave): W0-1 -> W1-3 (spec cases) -> S3 (Swift reducer) -> S7 (Swift runner) -> I3 (iOS integration) -> E2 (MAVLink journeys) -> F1. The Android chain (W1-3 -> K3 -> K7 -> A3) and the link chain (W0-3 -> W1-7 -> S4 -> S7) run beside it with the same length. The diagnostics chain (W0-1 -> L1 -> L4 -> L6 -> L10, which also waits for PR8 in wave 4, -> F1; L9 sits beside it in wave 4) is no longer, so the critical path does not grow. The longest single tasks on it are W1-3 and S7; start them first in their waves.

## 7. Risks, field-test checklist, open questions

### 7.1 Risks

| # | Risk | Mitigation |
|---|---|---|
| H1 | Start, hold and resume sequences differ by autopilot and firmware (ArduCopter 4.7 renames, `autopilot.py:238-243`; PX4 has no `RTL_ALT`). | K8 and S8 prove each sequence on ArduCopter 4.6.3, 4.7.3 and PX4 1.17.0 SIH before integration; unknown autopilots are refused; transcripts pin the result. |
| H2 | ArduPilot's battery percentage counts mAh since boot, so a partly used pack reads 100 % (`autopilot.py:382-384`), and the return floor fires late. | The ported check requires `BATT_ARM_VOLT`; a missing or stale reading counts as the floor (rule R5); the checklist requires full packs. |
| H3 | Wi-Fi reality: bridge range, Android routing drone traffic to cellular, iOS local-network consent, and (ASSUMPTION) apps on an iOS Personal Hotspot host reaching its clients. | A1 binds sockets to the Wi-Fi network; the GCS failsafe returns drones on loss; checklist steps 8, 13 and 15 test it; a travel router is the fallback. |
| H4 | iOS suspends a backgrounded app, which stops heartbeats: MAVLink drones return and the Tello lands. Safe, but it ends the mission. | Idle timer off and a one-line hint while flying; J46 and checklist step 16 prove the safe outcome. |
| H5 | Two implementations drift. | One spec, the same vector files, the same transcripts and scenarios, and `check_phone_boundaries.py` in every gate. |
| H6 | Hand-authored cases (W1-3, W0-3) are the only spec for the new rules, and the one review comes at the end. | Opus authors; a Python test enforces rule coverage; the final review reads `docs/design/phone-mission/spec.md` and the case files first. |
| H7 | Many cameras offer RTSP only; v1 receives RTP over UDP. | Documented in the drone profile hint; Fly needs one live video; RTSP is the first follow-up. |
| H8 | E2E tooling is missing on the Mac (no `maestro`, `adb` or `emulator` found on 2026-11-27; `xcodegen` and an "iPhone 17" simulator are present). Apple Silicon runs arm64 emulator images locally while CI uses x86_64. The apps have never run on a device. | PR8 installs pinned Maestro; the Android SDK is installed once by the owner or W0-2's README steps; nightly filing starts off (E2E plan section 7). |
| H9 | Several MAVLink drones take off at zone points tens of metres apart (`fleet_scale.py:125-137`), which is work for one operator. | Placement guidance and the home-offset check; fly one drone first; Q3. |
| H10 | Another GCS (a laptop or RC with telemetry) on the same vehicle confuses the GCS failsafe and modes. | The checklist forbids a second GCS; unexpected mode changes become `EXTERNAL` (rule R8 of section 2.2). |
| H11 | Autopilot fence and failsafe parameters are read, never written. | The Check screen names each wrong parameter and the needed value; the owner sets them once with QGroundControl or Mission Planner. |
| H12 | `MainActivity.kt` (1086 lines) and `ContentView.swift` are choke points. | Screens are built apart (A2, I2 in `MissionUI`); A3 and I3 only wire; one owner per wave. |

### 7.2 Field-test checklist (owner only; no agent flies)

Before the field:

1. F1 is green, including the SITL live runs on all three autopilots.
2. Install a release-configuration build (no test hooks; the release-clean check passed) on one Android and one iOS phone.
3. On each MAVLink drone, with QGroundControl or Mission Planner, set and then confirm on the Check screen: fence on (circle and maximum altitude, action return or land) with a radius covering the plan; low and critical battery actions; RC-loss action; GCS failsafe set to return with its timeout; the GCS system id 255; return altitude at or below the drone's slot. ArduPilot: `FENCE_*`, `BATT_FS_LOW_ACT`, `BATT_FS_CRT_ACT`, `BATT_ARM_VOLT`, `FS_THR_ENABLE`, `FS_GCS_ENABLE`, `FS_GCS_TIMEOUT`, `RTL_ALT` or `RTL_ALT_M`. PX4: `GF_*`, `COM_LOW_BAT_ACT`, `NAV_RCL_ACT`, `NAV_DLL_ACT`, `COM_DL_LOSS_T`, `RTL_RETURN_ALT`.
4. Point each drone's video at the phone: RTP/H.264 to `<phone IP>:5600` (drone 1), 5601 (drone 2).
5. Fully charged packs. Airspace authorisation and site permission in hand; a visual observer present. No other GCS connected to the drones.

At the field (repeat on Android, then iOS):

6. Tello, sheltered space: Add, Connect, Plan (default area), Check, Fly. Pass: lanes flown, the Tello returns to its takeoff point and lands.
7. During a Tello mission, tap Land all. Pass: it lands within 3 s, and the result line names it.
8. During a Tello mission, turn the phone's Wi-Fi off. Pass: it lands by itself within about 15 s.
9. One MAVLink drone, open field, Height 10 m, area 30 x 30 m: every Check row green (8 or more satellites, home set); Fly. Pass: live video, lanes flown, return home and landing at home.
10. Match flow with a consenting volunteer as the target: alert, the drone holds, Not them resumes; a second alert, Found, every drone returns. The exported log has the location and no image.
11. During lanes: Land all. Pass: it lands where it is. Next flight, during lanes: End. Pass: it returns home.
12. On the Check screen, raise the return floor (no confirmation needed) to about 10 points below the current charge, then fly. Pass: the drone returns home when its charge reaches the floor. Set the floor back; lowering asks for a confirmation and refuses 15 % or less.
13. During lanes: turn the phone's Wi-Fi off. Pass: the drone returns after the GCS failsafe timeout; reconnecting shows its mode and the phone does not resume the mission.
14. With the cap on, try a Height whose ceiling exceeds 120 m. Pass: refused. Turn the cap off only if you fly outside FAA jurisdiction.
15. Two MAVLink drones after steps 9 to 13 pass: follow the placement guidance; both fly their zones and land at their own homes.
16. iOS only: press Home while a MAVLink drone flies. Pass: it returns by the GCS failsafe; reopening shows it.
17. Export each mission log and attach it, with notes, to `docs/phone-mission-verification.md`.
18. On the drone Wi-Fi (no internet) with mobile data on: a mission runs, and at the same time a test error from the debug owner screen reaches Sentry (and Grafana if enabled). Pass on both phones; if iOS sends nothing, note it for 8.7.
19. Diagnostics: on a fresh install the notice shows the share line (or the choice in the EU, EEA or UK); after opting out in Settings, no new events reach Sentry; the Sentry events hold no image, token or Wi-Fi password, and their location matches the setting.

### 7.3 Open questions (work proceeds on the defaults)

1. **Q1. What happens on "Found"?** Default: the search is complete; every drone returns home, and the find's location is logged with a map link. The registry's `find.on_find_policy` default `land_all` (`table.py:591`) is not used in phone-only mode, because landing in place strands drones in the field.
2. **Q2. Turning the cap off for a MAVLink drone needs a known airframe maximum** (Python refuses otherwise, `altitude.py:82`). Default: the acknowledgement sheet asks for that maximum (10 to 600 m, the `envelope.max_altitude_cm` bounds) and stores it in the drone's profile; the acknowledgement itself lasts one mission only.
3. **Q3. Network for several MAVLink drones.** Default: their Wi-Fi bridges join the phone's hotspot or a travel router, each addressed once by `host:port`; v1 allows up to 4, and the field test goes one drone first, then two.

## 8. Addendum: in-app logging with shared upload, and dual networking

Added after wave 0 merged (`bf7d7bb` on `feature/phone-standalone-mission`). New tasks L1-L10 and N1-N3 sit in waves 1-5 of section 6. Claude-in-app is out of scope.

### 8.1 Requirements

| ID | Requirement |
|---|---|
| LG-1 | Three levels, debug, info and error, on both apps. Debug shows the code run for each user action: action start and end with a correlation id, handler entry and exit, reducer transitions, every drone command and its reply, timers, retries, network changes, and errors with stacks. Info and error are subsets. Formatting is lazy; volume is capped. |
| LG-2 | Logs are shared with the FlightRisk team. Default on, with an opt-out in Settings; EU, EEA and UK users get a first-launch choice instead; when the region is unclear the app asks. The consent text is versioned. Opting out stops uploads at once and purges the upload queue. Local logs stay on the device and stay exportable. |
| LG-3 | Location in logs: Full (default while sharing is on), Coarse (about 1 km) or None. |
| LG-4 | Never logged, locally or remotely: images, frames, face data, target photos, embeddings, API keys and tokens (edge token, DSN secrets), Wi-Fi passwords, keystore data. A scrubber enforces it, and tests fail on any leak. |
| LG-5 | Pluggable sinks: Sentry (default), Firebase Crashlytics (switchable), Grafana Loki (additional). Chosen by build config, with an owner-only override in debug builds. Uploads are batched, compressed, rate-limited, retried with backoff, held in a capped disk ring, and never block or slow a mission. |
| LG-6 | Sentry DSN and Firebase config files come from Gradle properties or the environment, and from Xcode build settings; never committed. The owner's Grafana admin token (`glc_`, env `GRAFANA_API_KEY`) is never embedded or committed; one task uses it from the shell to create a separate write-only logs token. |
| LG-7 | Privacy policy, store compliance doc, Play Data safety and Apple App Privacy answers, first-launch notice and Settings text are updated (short text only). |
| NET-1 | On a drone Wi-Fi without internet, drone traffic stays on the Wi-Fi and everything else (log upload included) uses mobile data. One-line setup hints. Tests use fakes only. |
| LG-8 | Unit tests for levels, scrubber, consent and region, sink switching and the rate limiter; E2E journeys for the consent prompt, the opt-out and the location setting on both apps. |

### 8.2 Diagnostics core (one spec, two implementations)

Lives beside the mission core: Kotlin `KM/diag/` in `mobile/mission` (pure JVM), Swift `SP/MissionCore/Diag/`. Sinks that need a vendor SDK live in the apps (8.3); the Loki sink is plain HTTPS and lives in the core.

- **API.** `Diag.d/i/e(event, fields)` where `fields` is a closure (Kotlin `inline` lambda, Swift `@autoclosure`) evaluated only when the level is on, so a disabled debug call costs one level check. `Diag.action(name) { ... }` opens a correlation id (64 random bits, hex) carried in a coroutine context element or a Swift `TaskLocal`, logs `ui.action` start and end with duration and outcome, and stamps every record inside it. Reducer events carry the id of the action that caused them.
- **Record.** `{"v":1,"ts":ms,"lvl":"d|i|e","ev":name,"cid":id|null,"seq":n,"sess":id,"app":ver,"plat":"android|ios","f":{...}}`. Session id per launch; diagnostics id per install (random; rotated on opt-out and on "delete local data"); no account, no hardware or advertising id, no IP set by the app.
- **Debug instrumentation points** (event names fixed in `tests/fixtures/diag/events.json`, each with its allowed field names): `ui.action`, `fn.enter`/`fn.exit` (via `Diag.trace`), `machine.transition` (event kind, from, to, command count; logged by the runner so the reducer stays pure), `drone.tx`/`drone.rx` (drone, protocol, command or message name, sequence, latency, result; never payload bytes), `timer.start/fire/cancel`, `retry`, `net.change` (interfaces, validated, bound), `error` (type, scrubbed message, up to 30 app frames). Info: actions, mission states, preflight results, alerts (score and place only), Land all, link lost and restored, upload summaries. Error: errors, refusals, failsafe triggers.
- **Volume.** Record cap 4 KB (fields truncated); per-level token buckets (debug 100/s burst 500, info 20/s, error 10/s; drops counted and reported once a minute as `diag.dropped`); local ring 8 MB in rotated files; upload queue ring 4 MB; daily upload cap 10 MB per install. Numbers are defaults in one constants file (ASSUMPTION until field data).
- **Levels.** Release default Normal (info); debug builds default Detailed (debug); the user may pick Detailed, which reverts to Normal after 24 h. Upload follows the local level.
- **Uploader.** Batches of at most 200 records, 256 KB or 30 s, gzip, one batch per 10 s per sink, exponential backoff from 5 s to 15 min with jitter, `Retry-After` honoured on 429 and 503. Runs on a background, low-priority executor, never on the mission runner. While the mission is `FLYING` only error records upload; the rest wait for the mission to end. Opt-out cancels in-flight requests, purges the queue files and calls each sink's `disable(purge = true)`.
- **Local logs and export.** The mission log export (2.7) gains an option to include the diagnostics ring for the mission's time window, scrubbed. Local logs ignore the sharing switch.

### 8.3 Sinks

Interface `LogSink { accept(batch); flush(); disable(purge) }`; crash capture is installed by the sink when enabled. `FLIGHTRISK_LOG_SINKS` (Gradle property or env into `BuildConfig`; Xcode build setting into Info.plist) lists sinks, default `sentry`; `firebase` replaces or joins it; `grafana` is additional. A debug-only owner screen (debug source set and `#if DEBUG`, removed by the release-clean check) switches sinks and level at run time.

- **Sentry** (sentry-java, MIT; sentry-cocoa, MIT). Structured logs need Android SDK 8.12.0 or later with `logs.enabled` and `Sentry.logger()` (https://docs.sentry.io/platforms/android/logs), and Cocoa 8.55.0 or later with `enableLogs` (stable in 9.0.0, https://docs.sentry.io/platforms/apple/guides/ios/logs). Auto-init off; init only after consent. `sendDefaultPii` false, screenshots, view hierarchy and session replay off (screens can show the target photo), and `beforeSend`, `beforeSendLog` and `beforeBreadcrumb` run the scrubber again. Tests assert each of those options.
- **Firebase Crashlytics** (Apache-2.0). Collection disabled in the manifest and Info.plist, enabled at run time after consent; `log()` lines and custom keys travel with the next crash or recorded error only, so it is the lower-visibility option. No Analytics dependency. The Gradle and Xcode steps run only when the config file is present, so builds without it still pass.
- **Grafana Loki** push (`<hlInstanceUrl>/loki/api/v1/push`, Basic auth with the Loki instance id and a `logs:write` token, https://grafana.com/docs/grafana-cloud/send-data/logs/authenticate-to-query-logs/). JSON body, gzip. Labels stay low-cardinality (`app`, `plat`, `lvl`, `build`); everything else is in the line.

### 8.4 Consent, region and location

- **Region verdict** (pure core function, vectors in `tests/fixtures/diag/region_cases.json`): signals are the locale region, the SIM country and network country (Android `TelephonyManager`, no permission needed), and the time-zone id mapped through tz `zone1970.tab` to countries. iOS gets no usable SIM country (CoreTelephony carrier data is deprecated and returns placeholders since iOS 16; ASSUMPTION verified by L8), so it uses locale and time zone. Any signal in the EU, EEA or UK gives `consent_required`; all available signals outside and at least two of them give `default_on`; anything else gives `ask`. ASSUMPTION: EEA countries count with the EU, since the GDPR applies there.
- **Records.** `{choice: on|off, source: default|prompt|settings, text_version, at}`. `default_on`: the first-launch notice states in one line that logs are shared and acknowledging it writes `source: default`. `consent_required` or `ask`: the notice offers Share or Don't share, and nothing is queued for upload before the answer. A new `text_version` marked material re-asks EU, EEA and UK users and re-shows the notice to others. Settings can change the choice at any time; off takes effect at once (8.2 uploader).
- **Location precision** applies to every record that can leave the device: Full keeps 6 decimals; Coarse rounds latitude and longitude to 0.01 degree (about 1.1 km of latitude); None removes them. Fields are found by schema (`events.json` marks location fields), not by guessing. ASSUMPTION: the user's own mission log export (2.7) keeps full precision, since the find location is its purpose.

### 8.5 Never-log and the scrubber

Three layers, the same on both platforms, run before the local ring and again in each sink hook:

1. **Allowlist.** Each event's fields come from `events.json`; an unknown key is dropped and counted.
2. **Deny list.** Key names matching the deny list (images, frames, jpeg, png, bitmap, thumbnail, snapshot, crop, photo, face, embedding, vector, reid, api key, token, edge_token, secret, dsn, password, psk, passphrase, keystore, keychain, authorization, cookie, credential) are replaced with `[redacted:<rule>]` at any depth.
3. **Value patterns** on every string, messages and stack text included: Bearer and Basic credentials and URL user info (reusing `flightrisk/obs_redact.py:68-106` and `ground/Redact.kt:22-53`), `glc_` tokens, `sk-` keys, Sentry DSN keys, JWTs, data URIs, base64 image headers (`/9j/`, `iVBORw0KGgo`), base64 runs over 200 characters, numeric arrays over 32 items, `WIFI:` strings, and email addresses.

Expected outputs in `tests/fixtures/diag/scrub_cases.json` come from a Python reference built on `obs_redact.py`. A leak test plants a random secret under every deny-list key, nested in maps, lists, messages and exception text, and fails if the serialized record, ring file or sink payload contains it. A second test feeds the bytes of the E2E target fixture and a random embedding and fails if any base64 or float run of them appears.

### 8.6 Secrets and owner accounts

| Value | Android source | iOS source | Committed? |
|---|---|---|---|
| Sentry DSN | `flightrisk.sentryDsn` in `mobile/secrets.properties` (gitignored) or env `FLIGHTRISK_SENTRY_DSN` | `FLIGHTRISK_SENTRY_DSN` in `ios/Config/Secrets.local.xcconfig` (gitignored) | never |
| Firebase config | `mobile/app/google-services.json` (gitignored) | `ios/Config/GoogleService-Info.plist` (gitignored), copied by a build phase only if present | never |
| Loki URL, user, write token | `flightrisk.lokiUrl`, `.lokiUser`, `.lokiToken` in `mobile/secrets.properties` | same keys in `Secrets.local.xcconfig` | never |
| Sink list | `flightrisk.logSinks` (default `sentry`) | `FLIGHTRISK_LOG_SINKS` | default only |
| Grafana admin token | env `GRAFANA_API_KEY` in the owner's shell, read only by the L2 script | never in the app | never |

A build without the values builds and runs with that sink off. `tests/test_no_committed_secrets.py` fails on any tracked file holding a `glc_` token, a Sentry DSN with a key, or a Firebase config file. The release-clean check also fails if a built APK or app contains the value of `GRAFANA_API_KEY`, compared without printing it.

The write-only logs token is in the app binary and can be extracted; the policy limits it to `logs:write` on one stack, and the owner rotates it yearly (it is created with an expiry).

**Owner creates (L9 writes this into `docs/diagnostics-setup.md`):**

- Sentry: one organisation (data region chosen by the owner; EU suggested), projects `flightrisk-android` (Android) and `flightrisk-ios` (Apple iOS). In each project turn on "Prevent Storing of IP Addresses" and the server-side data scrubber with the deny-list words as additional sensitive fields, and keep Session Replay off. Paste each project's DSN into the Android and iOS places above.
- Firebase (only if switching): a project `flightrisk` with Google Analytics off; an Android app `com.flightrisk.app` (download `google-services.json` to `mobile/app/`) and an iOS app `com.flightrisk.app` (download `GoogleService-Info.plist` to `ios/Config/`); open Crashlytics in the console once.
- Grafana: nothing by hand if the admin token has the scopes below; L2 does the rest.

**L2, the Grafana task.** `scripts/grafana_logs_token.py` reads `GRAFANA_API_KEY` from the environment only (it never reads `~/.zshrc`, never prints, logs or writes the admin token, and never passes it on a command line). `--dry-run` makes read-only calls: list stacks (`GET https://grafana.com/api/instances`, or `/api/orgs/<org>/instances`), then print the stack slug, region, `hlInstanceId` and `hlInstanceUrl` (https://grafana.com/docs/grafana-cloud/developer-resources/api-reference/cloud-api/). `--apply` creates access policy `flightrisk-app-logs-write` with scopes `["logs:write"]` and a `stack` realm for that stack (`POST https://www.grafana.com/api/v1/accesspolicies?region=<region>`), then a token `flightrisk-apps-<yyyymm>` with a one-year `expiresAt` (`POST .../api/v1/tokens?region=<region>`). It writes the Loki URL, user and new token to the two gitignored files with mode 600, after `git check-ignore` confirms both. On 401 or 403 it stops and names the scope to add to the admin token's policy: `stacks:read` for the stack list, and `accesspolicies:read` plus `accesspolicies:write` for the policy and token (https://grafana.com/docs/grafana-cloud/security-and-account-management/authentication-and-permissions/access-policies/; ASSUMPTION: token creation needs no further scope). `--apply` changes the owner's Grafana account, so the orchestrator runs it only after the owner says go in the session.

### 8.7 Dual networking

- **Android.** N2's `AndroidDroneNetwork` asks for the drone Wi-Fi with `requestNetwork(TRANSPORT_WIFI)`, with the internet capability removed from the request so a Wi-Fi with no internet qualifies, and binds every drone socket to it with `Network.bindSocket` through the N1 seam. While the Wi-Fi is not validated, it binds the process to a validated cellular network (`bindProcessToNetwork`), so uploads and every other connection use mobile data; explicitly bound drone sockets stay on the Wi-Fi. It unbinds when the last drone disconnects. Adds `CHANGE_NETWORK_STATE` (a normal permission) and updates `ManifestPermissionTest.kt:34`.
- **iOS.** N1 builds drone `NWParameters` with `requiredInterfaceType = .wifi` and cellular prohibited. Uploads use `URLSession` on the default route; when an `NWPathMonitor` reports that the default path has no internet but cellular is available, N3's small HTTPS poster on `NWConnection` with `requiredInterfaceType = .cellular` carries the batch (reusing the TLS `NWConnection` pattern of `GroundTransport.swift`). ASSUMPTION: iOS keeps routing default traffic over a no-internet Wi-Fi unless Wi-Fi Assist moves it; field checklist step 18 checks this.
- **Hints** (one line each, on the Drones screen and in `docs/phone-mission.md`): "Turn on mobile data before joining the drone Wi-Fi." "If asked, keep the drone Wi-Fi without internet." "Samsung: turn off Switch to mobile data in Intelligent Wi-Fi." "iPhone: keep Wi-Fi Assist on." ASSUMPTION: the Samsung menu name varies by One UI version.
- **Tests.** Fake `ConnectivityManager` and `Network` objects on Android, and a fake path monitor and poster on iOS; no real network is ever joined.

### 8.8 Docs and store forms (drafts for the owner to confirm)

- **Play Data safety.** Collected: Crash logs and Diagnostics; Precise or Approximate location (by the setting); Device or other IDs (the random diagnostics id, and the Firebase installation id when Firebase is on). Optional (users can turn it off), purposes App functionality and Analytics, encrypted in transit, not shared: Sentry, Google (Firebase) and Grafana process data for FlightRisk as service providers, which Play does not count as sharing (https://support.google.com/googleplay/android-developer/answer/10787469). Deletion on request, with the diagnostics id shown in Settings.
- **Apple App Privacy.** Diagnostics (Crash Data, Performance Data, Other Diagnostic Data), Location (Precise or Coarse), Identifiers (Device ID, for the random id): Not Linked to You, not used for tracking (no ATT prompt), purposes App Functionality and Analytics. Today's draft says Diagnostics "No" (`docs/app-store-compliance.md:97`). `PrivacyInfo.xcprivacy` gains the matching `NSPrivacyCollectedDataTypes` entries; the Sentry and Firebase SDKs ship their own manifests.
- **Docs.** `docs/privacy-policy.md` gets a diagnostics section (what, why, processors Sentry, Google and Grafana, retention, region rule, opt-out, location setting, deletion) and updates sections 8 and 10. `docs/app-store-compliance.md` updates its network destination lists (`:76-83`, `:211`) and both store answers. `docs/first-launch-notice.md` and the notice code gain the share line or the EU, EEA and UK choice.
- **Short texts.** Notice (default on): "We share app logs to fix problems. No photos. Change in Settings." Prompt: "Share app logs?", "Logs help us fix problems. No photos or video.", buttons Share and Don't share. Settings: "Share logs", "Log location: Full, about 1 km, Off", "Log detail: Errors, Normal, Detailed", "Diagnostics ID" (copy), "Export logs".

### 8.9 Testing

- Unit (both platforms against `tests/fixtures/diag/*.json`): level filtering and lazy closures not invoked when off; correlation ids across coroutines or tasks; scrubber layers and the leak tests; region verdicts; consent transitions (default, prompt, opt-out purge, text-version bump); location precision; sink selection from config and the debug override; Sentry and Crashlytics option assertions; rate limiter, caps, batching, backoff and `Retry-After` with a fake clock; uploader paused while flying; Android network binding and iOS path fallback with fakes.
- E2E (both apps, fake receivers in `e2e/harness/fake_log_sink.py` for Loki pushes and Sentry envelopes; debug hooks `e2e.region`, `e2e.timezone`, `e2e.sentryDsn`, `e2e.lokiUrl`):
  - J47 EU, EEA or UK region: the first-launch prompt appears; Don't share means the fake sink receives nothing.
  - J48 Default-on region: the notice shows sharing; a batch arrives; then opt out in Settings, and nothing more arrives and the queue file is empty.
  - J49 Location setting Full, Coarse, None: the fake sink sees 6 decimals, 2 decimals and no coordinates.
  - J50 Unclear region (signals disagree): the prompt appears. Every journey also asserts that no deny-list value or fixture image bytes reach the fake sink, and failures are kind `privacy`, priority critical.
