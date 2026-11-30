# FlightRisk end-to-end UI test suite: plan

Scope: plan only. Every code citation is pinned to commit a3e5b0e unless it is marked @7b6e196. Drift note: while this plan was being researched, PR #263 (Android: phone camera frame source removed, UI text shortened) merged as 7b6e196, and iOS PR #264 is about to merge. Both apps now start a search only with a connected drone, and there are no phone-camera search journeys. Files that #263 changed (MainActivity.kt, SearchScreen.kt, SettingsScreen.kt, TargetPickerScreen.kt, FlightControlsOverlay.kt, FlightRiskNavHost.kt, AndroidManifest.xml, build.gradle.kts) must be re-read by each worker before editing.

## 1. Tool choice

| Option | Cross-platform | Setup in CI | Selector model | Verdict |
|---|---|---|---|---|
| Maestro CLI (open source; 2.12.0 is the latest release found, https://github.com/mobile-dev-inc/maestro/releases) | One YAML flow per journey runs on the Android emulator and the iOS simulator | One pinned binary plus Java 17; no server and no drivers | `id:` matches a Compose `testTag` (when `testTagsAsResourceId` is on) and an iOS `accessibilityIdentifier` | Recommended for scripted journeys |
| Espresso or Compose UI tests plus XCUITest | No: two codebases, one per app | Already available (androidTest, FlightRiskUITests) | Native, the most precise | Used only for the exploration crawlers |
| Appium 3 (https://appium.io/docs/en/3.0/blog/2025/08/07/-appium-3/) | Yes, through the UiAutomator2 and XCUITest drivers | Node server, two drivers, a client language, the most moving parts | WebDriver locators | Rejected: the heaviest setup and the slowest runs for no gain here |

Recommendation: Maestro for all scripted journeys, plus native crawlers for the exploration pass.
- One flow file per journey covers both apps. The two apps already share identifier names, for example `ground.landAll` and `onboarding.tryDemo` (Android GroundConsoleScreen.kt:307 and OnboardingScreen.kt:259; iOS ContentView.swift and DemoUITests.swift:46-52).
- `launchApp` takes `arguments` (intent extras on Android, launch arguments read through UserDefaults on iOS) and `permissions` (https://docs.maestro.dev/api-reference/commands/launchapp). Those are the hooks for the fixtures and for the permission dialogs.
- `--format junit`, `--test-output-dir` and `--debug-output` write a JUnit report, `commands-*.json` with one entry per executed step, a screenshot of the failing step and `maestro.log` (https://docs.maestro.dev/cli/test-output-directory, https://docs.maestro.dev/troubleshooting/debug-output). Those files feed the report normaliser.
- It runs with no tokens and no cloud account. Maestro Cloud is never used.
- Exploration: Maestro has no crawl mode (ASSUMPTION: none is documented), and starting the CLI for every step is slow. So the crawler is native. It is a UiAutomator test in `mobile/app/src/androidTest` (next to DemoLayoutTest.kt and GroundConsoleScreenTest.kt) and an XCUITest in `ios/FlightRiskUITests` (next to DemoUITests.swift). Android also gets a nightly `adb shell monkey -s <seed>` pass, which costs almost nothing.

## 2. Journey inventory

### 2.1 Selector rule and tag gaps
- Flows select only by `id:`. A lint script (`e2e/harness/check_ids.py`) rejects any `text:` selector or bare-string `tapOn`. The only exception is the system UI subflows (the photo picker and permission prompts), which are listed in `e2e/ids.yaml`.
- Identifier convention: `<screen>.<element>[.<id>]`, identical on both apps. Examples: `nav.search`, `privacy.acknowledge`, `onboarding.continue`, `onboarding.later`, `onboarding.call`, `target.pick`, `target.quality.status`, `search.connectDrone`, `search.start`, `drone.takeoff`, `drone.emergency`, `settings.ground.host`, `error.dialog`, `progress.<name>`.
- `e2e/ids.yaml` is the registry of every identifier, the platforms that carry it and the source file. `check_ids.py --platform android|ios` greps the sources and fails when a flow uses an identifier that is missing.
- Android: there is no `testTagsAsResourceId` anywhere in the app (repo-wide grep), so Maestro and UiAutomator cannot see the 72 existing `testTag`s yet. Set it once on the root of `setContent` (MainActivity.kt:290 @7b6e196).
- Android files with controls but no tags: SettingsScreen.kt (about 38 controls), FlightControlsOverlay.kt (17), GroundLinkSection.kt (10), OnboardingScreen.kt (1 tag for 11 controls), SearchScreen.kt (1 for 11), ByoDetectorSection.kt (6), TargetPickerScreen.kt (5), PrivacyDataSection.kt (4), LicencesSection.kt (3), PrivacyNoticeScreen.kt (2), CloudConsentDialog.kt (2), and the navigation items in FlightRiskNavHost.kt:198-209. The ground cards are already well tagged.
- iOS files with controls but few identifiers: SettingsView.swift (1 for about 30), GroundSettingsSection.swift (1 for 16), CustomDetectorView.swift (3 for 15), GroundTopBar.swift (3 for 12), DroneStatusCardView.swift (3 for 10), TargetPickerView.swift (0 for 8), GroundMatchAlertView.swift (1 for 7), OnboardingView.swift (1 for 5), MatchAlertCardView.swift (0 for 4), SearchView.swift (0 for 3), and the four tab items in ContentView.swift:31-71.
- DemoUITests.swift:54 asserts the visible label "LAND ALL (demo)". That breaks under the text-shortening PRs. Replace it with an identifier plus an `accessibilityValue` check.

### 2.2 Screens
Android (routes in FlightRiskNavHost.kt:63-96; the start destination is `search`, :217):
- A1 Privacy notice. A2 Onboarding: emergency callout (ACTION_DIAL tel:911, OnboardingScreen.kt:147), "my child is missing", photo selection, quality check and the move to Search (OnboardingScreen.kt:71-90); `onboarding.tryDemo`.
- A3 Search: drone connect and disconnect, start and stop, pattern selector, flight controls (takeoff, land, up and down, d-pad, rotate, emergency), match alert card (navigate, "not my child", dismiss), no-target banner (SearchScreen.kt:338).
- A4 Target: system photo picker (TargetPickerScreen.kt:125), system camera capture for the target photo (TakePicture, still present at :153 @7b6e196), quality report, demo placeholder (`target.demoPlaceholder`).
- A5 Ground console: connection card, status pill, LAND ALL and its result, retry and dismiss, per-drone cards (land and resume), alerts, profiles, video tiles, ceiling, reasoning, plan canvas, stale and connection banners.
- A6 Settings sections: sensitivity (SettingsScreen.kt:259), LLM backend with the Claude key and the local model card (:376), drone (:802), matching algorithms (:923), advanced thresholds (:1211), ground link, BYO detector, privacy data, licences, demo (`settings.demo.switch`).
- A7 Dialogs: demo confirm and cancel, DemoBlockedDialog, DemoDisconnectDialog, CloudConsentDialog, the no-dialer dialog. External intents: maps (`geo:`, FlightRiskNavHost.kt:236-247), dialer, privacy policy URL.

iOS (tabs in ContentView.swift:31-71: Search 0, Target 1, Settings 2, Ground 3):
- I1 Privacy notice and OnboardingView (launch arguments `-flightrisk_onboarding_complete` and `-flightrisk_privacy_notice_acknowledged`, DemoUITests.swift:21-30). I2 SearchView with HUD, match banner and match card. I3 TargetPickerView (PhotosPicker :65) and PhotoPreviewView. I4 SettingsView sections (SettingsView.swift:48-55): sensitivity, AI reasoning, ground settings, demo, matching algorithms, custom detector, advanced, about with model licences; delete and cloud consent alerts (:63-76). I5 GroundView: top bar, drone cards, match alert, plan grid, video tiles, ceiling, profiles, reasoning. I6 Demo banner and exit (`demo.banner`, `demo.exit`), demo tab placeholders (`demo.search`, `demo.target`).
- ASSUMPTION: ios/FlightRisk has Tello constants (FlightRiskConfig.swift:71-74) but no drone client at a3e5b0e, so after #264 the iOS Search tab only shows a "connect a drone" state, which J09 covers. If #264 adds a drone link, J10-J13 extend to iOS.

### 2.3 Journeys (24 shared; Android has 6 more, so Android 30 and iOS 24)
Every flow starts with `launchApp` with `clearState: true` and explicit permissions, and ends with the `assert_no_error_ui` subflow. Tags: S = smoke (runs on pull requests), F = full (runs nightly).

| ID | Journey | Apps | Steps (by identifier) | Oracle | Tag |
|---|---|---|---|---|---|
| J01 | First launch, set up later | both | privacy.acknowledge, onboarding.continue x2, onboarding.later, nav bar visible | tab shell shown | S |
| J02 | Onboarding with a photo | both | acknowledge, continue, target.pick, system picker (first fixture), target.quality.status=pass, onboarding.start | the Search tab shows a target | F |
| J03 | Quality reject, then retry | both | pick the non-person fixture, quality.status=reject, target.retry, pick the passing fixture, pass | reject, then pass | F |
| J04 | Emergency callout | both | onboarding.call; on Android the dialer opens, then back; on iOS the tel: fallback | the app is in the foreground again with no crash | F |
| J05 | Permissions denied | both | launch with `permissions: {all: deny}`, open each tab | guidance shown, no crash | F |
| J06 | Tab navigation | both | nav.search, nav.target, nav.ground, nav.settings, back, re-select | state kept per tab | S |
| J07 | Target pick and replace | both | target.pick (fixture A), the quality report, target.replace (fixture B) | the report updates | F |
| J09 | Search blocked without a drone | both | nav.search, search.start disabled, search.noTargetBanner, target set-up navigates | the right tab and no start | S |
| J14 | Demo match alert | both | start the demo, wait for match.card, match.navigate (external, then back), match.notMine, match.dismiss | the alert clears | F |
| J15 | Demo LAND ALL from onboarding | both | onboarding.tryDemo, ground.landAll hittable, tap, ground.landAllResult, ground.landAllAgain, ground.landAllDismiss, demo.exit | every demo drone shows landing (in-app oracle) | S |
| J16 | Demo from Settings | both | settings.demo.switch, demo.cancel, switch, demo.confirm, the demo placeholders on Search and Target, demo.exit | the tabs restore | F |
| J17 | Demo while connected | both | connect to the fleet (J18 subflow), settings.demo.switch, the blocked or disconnect dialog, both buttons | the ground link is kept or dropped as chosen | F |
| J18 | Connect to the fake fleet | both | settings.ground.host, .key, .test, .save, nav.ground, ground.card.drone-1..3, ground.plan, ground.video.tile.* | 3 live cards within 30 s | F |
| J19 | LAND ALL against the fleet | both | J18 subflow, ground.landAll, the result | every edge log has `emergency_land_all` within 5 s | S |
| J20 | Land one drone, then resume | both | ground.card.drone-2.land, then .resume | only drone-2 got the land command | F |
| J21 | Ground lost, then retry | both | J18, the harness kills the ground, ground.connectionBanner and staleBanner, the harness restarts it, ground.retry | the cards are live again | F |
| J22 | Bad ground settings | both | wrong key, then .test shows an error; a public IP is refused (LanAddressPolicy.swift:122); .removeKey | the expected error UI only | F |
| J23 | A drone dies mid-search | both | J18 with `--drive --kill-drone drone-3`, alerts row, the plan re-tasks | no crash; drone-3 marked lost | F |
| J24 | Detection settings | both | each sensitivity pill, each signal switch and weight slider, each threshold slider | values persist after a relaunch | F |
| J25 | AI reasoning settings | both | provider picker, cloud toggle, consent cancel, then allow, dummy key save and remove, local model card (download is cancel-only) | no network call is required | F |
| J26 | Custom detector | both | customDetector.choose, then cancel; customDetector.attest | no crash | F |
| J27 | Delete local data | both | privacy delete, cancel; delete, confirm | onboarding returns | F |
| J28 | About and licences | both | settings.modelLicences, scroll, close | no crash | F |
| J29 | Layout stress | both | J15 and J18 at the largest accessibility text size; Android also in landscape | LAND ALL hittable and never overlapped | F |
| J08 | Target photo by camera | Android | target.takePhoto, the system camera app (emulated camera), back | the app returns, no crash | F |
| J10 | Connect and fly a drone | Android | search.connectDrone, drone.takeoff, up and down, d-pad x4, rotate x2, drone.land, search.disconnect | the fake Tello command log matches the order | F |
| J11 | Search start and stop | Android | target fixture, connect, search.pattern, search.start, video frames shown, search.stop, land | video live; the stop is received | F |
| J12 | Emergency stop | Android | connect, takeoff, drone.emergency | the fake Tello receives `emergency` within 2 s | S |
| J13 | Drone link lost | Android | connect, the harness silences the fake Tello, the drone alert, dismiss | the alert is shown, no crash | F |
| J30 | Lifecycle | Android | during J18 and J10: home and resume, `am kill`, relaunch | state restored and the drone is safe | F |

## 3. Fixtures
- In-app demo (no infrastructure): the ground demo flies simulated drones in each app (MainActivity.kt demo state; DemoScenario.kt; iOS `GroundProtocol/Demo`). It serves J14-J16 and J29.
- Python ground plus fake fleet (reused as is): `scripts/demo_fake_fleet.py --n 3 --log-dir e2e-out/fleet` starts the dashboard on 127.0.0.1:5555 and N `edge_device --source fake` processes with a per-run token (demo_fake_fleet.py:1-25, :52, :366). `--drive --kill-drone` serves J23 (:361-365). Fake frames are a uniform grey image with no people (flightrisk/drone/fake.py:247). The Android emulator reaches it at 10.0.2.2:5555 and the simulator at 127.0.0.1:5555. Both are allowed by the in-app private-range rule (LanAddressPolicy.swift:122,150; network_security_config.xml), so no app change is needed for the address.
- Land-all oracle: `e2e/harness/oracles.py` tails each edge log for the line "emergency_land_all received from ground" (flightrisk/transport.py:634) and passes only when every drone logged it within 5 s of the tap.
- Fake Tello for the Android Search tab: `e2e/harness/fake_tello.py` is a UDP shim on 127.0.0.1:8889. It applies SDK verbs to the fleet's simulated Tello, `FakeTelloController` (used at flightrisk/edge_device.py:2476-2479), answers `ok`, sends state to :8890 at 10 Hz, streams a looped synthetic H.264 clip to :11111 (ports from FlightRiskConfig.kt:240-243), and writes every received command to `commands.jsonl` (the J10-J12 oracle). `adb emu redir add udp:8890:8890` and `udp:11111:11111` forward state and video into the emulator. ASSUMPTION: after #263, Search still uses the direct Tello link (TelloFrameSource.kt). If it now routes through the ground link, J10-J13 use the fleet above and the shim is dropped.
- Debug-only launch hooks (Android `src/debug` source set with a no-op twin in `src/release`; iOS `#if DEBUG`), read from Maestro `arguments`: `e2e.telloHost` (with the Tello Wi-Fi gateway check at TelloWifiChecker.kt:22,66 skipped only when this is set), `e2e.groundUrl`, `e2e.groundKey`, `e2e.targetFixture` (loads a bundled synthetic image), and `e2e.onboardingComplete`. iOS already accepts UserDefaults launch arguments (DemoUITests.swift:23-26). A release check fails the build if a hook symbol is in the release APK or the release app.
- Synthetic images: `e2e/fixtures/make_fixtures.py` writes procedural PNGs with no photographs: a rendered mannequin silhouette meant to pass the person check, a landscape with no figure meant to be rejected, and a blurred variant. `MANIFEST.json` lists their SHA-256 hashes. The harness pushes only manifest files to the gallery (`adb push` plus a media scan; `xcrun simctl addmedia`) and refuses to run if any other file is present. ASSUMPTION: the mannequin passes the person check (TargetPhotoCheck.kt, PersonVisibility.kt). Task PR3 verifies this, and if it fails the pass path uses `e2e.targetFixture` with a debug-only quality override, while the real detector still covers the reject path.
- Synthetic video: an FFmpeg `testsrc2` pattern encoded once to `e2e/fixtures/tello_testsrc2.h264` (about 200 KB), committed together with its generator command.
- Device setup: emulator options `-camera-back emulated -camera-front none` (never a webcam), `adb emu geo fix` and `xcrun simctl location set` for a fixed location, `xcrun simctl status_bar override`, animations off, location pre-granted (the only runtime permission left on Android, AndroidManifest.xml:4-9 @7b6e196). J05 runs with everything denied.

## 4. Error detection
Each check runs after every journey step that is a checkpoint and after every crawler step. A per-journey `expect_errors:` list exempts error UI that a negative journey asserts on purpose (J22, J21).

| Kind | Android detection | iOS detection | Evidence captured |
|---|---|---|---|
| crash | `logcat -b crash` "FATAL EXCEPTION" for the app's pid; app not in the foreground | `~/Library/Logs/DiagnosticReports/FlightRisk-*.ips`; `app.state != runningForeground` | the stack, the last 200 log lines, a screenshot |
| anr_or_hang | "ANR in com.flightrisk.app" in the system buffer; `/data/anr/*` pulled through `adb root` (google_apis image); a Maestro command timeout | XCUITest "failed to get snapshot" or "app not idle" for more than 30 s; a Maestro command timeout | traces, a screenshot |
| uncaught_exception | `E AndroidRuntime` or a logged `Throwable` with `com.flightrisk` frames and no crash | `log stream` lines at fault level from the FlightRisk process | the exception and its frames |
| error_ui | an `error.*` identifier, `ground.ceiling.loadError`, `ground.demoProblem` or an unexpected dialog visible | the same identifiers; an unexpected `alerts` element | a screenshot and the hierarchy |
| assertion | a Maestro step fails (from `commands-*.json`) | the same | the step, the selector, a screenshot |
| timeout_or_stuck | a `progress.*` identifier still visible after 20 s; a wait times out | the same | a screenshot series |
| safety | the land-all oracle, the emergency oracle, or LAND ALL not hittable or overlapped | the same | fleet or fake Tello logs, a screenshot |
| cosmetic | overlapping or clipped elements (J29 geometry checks); an untagged control found by the crawler (one rollup only) | the same | a screenshot |

Crawler: the seed comes from `E2E_SEED` (nightly: the date as yyyymmdd; local: `--seed`). The state signature is the hash of the sorted visible identifiers. At each step the crawler taps an untried control in the current state, chosen by the seeded random generator. Text fields get `e2e-<seed>`. When the app is left (maps, dialer, browser), it presses back or relaunches and records the exit. The budget is 400 steps or 20 minutes. A deny-list (`e2e/crawler/denylist.json`) skips the model download, the real cloud reasoning call and data deletion. Deletion is covered by J27, so the crawl is not reset. Each step is written to `steps.jsonl`. Every finding gets a generated Maestro replay flow (`repro/<fingerprint>.yaml`); untagged controls are replayed by `point:`.

## 5. Report schema
`e2e/harness/collect.py` normalises the Maestro output, the crawler output and the monkey output into one file, `e2e-out/<platform>/report.json`, schema `flightrisk-e2e-report/1`:

```json
{
  "schema": "flightrisk-e2e-report/1",
  "run": {"run_id": "nightly-20261128-1", "trigger": "schedule", "git_sha": "7b6e196...",
          "workflow_run_url": "https://github.com/KurtLehnardt/flightRisk/actions/runs/123",
          "started_at": "2026-11-28T07:17:02Z", "maestro_version": "2.12.0", "seed": 20261128},
  "device": {"platform": "android", "os_version": "15", "api_level": 35,
             "model": "sdk_gphone64_x86_64 (pixel_6)", "image": "android-35;google_apis;x86_64"},
  "app": {"id": "com.flightrisk.app", "version_name": "0.1.0", "build": "1", "variant": "debug"},
  "summary": {"journeys": 30, "passed": 28, "failed": 1, "flaky": 1, "explore_steps": 400},
  "findings": [{
    "fingerprint": "3f9a1c07b2d4", "kind": "safety", "journey": "J19", "source": "journey",
    "attempts": 3, "failures": 3, "classification": "consistent",
    "timestamp": "2026-11-28T07:41:19Z",
    "error": {"message": "land-all oracle: drone-3 did not log emergency_land_all within 5 s",
              "exception_class": null, "top_frames": []},
    "steps": [
      {"n": 1, "action": "launchApp", "args": {"e2e.groundUrl": "http://10.0.2.2:5555", "e2e.groundKey": "<redacted>"}},
      {"n": 2, "action": "tapOn", "target": "nav.ground"},
      {"n": 3, "action": "tapOn", "target": "ground.landAll"},
      {"n": 4, "action": "assertVisible", "target": "ground.landAllResult", "result": "passed"},
      {"n": 5, "action": "oracle", "target": "fleet.land_all", "result": "failed"}],
    "repro": {"command": "python e2e/harness/run_e2e.py --platform android --journey J19 --sha 7b6e196",
              "flow": "e2e/maestro/flows/J19-ground-land-all.yaml", "seed": null},
    "evidence": {"screenshot": "android/J19/a3/failure.png", "log_excerpt": "android/J19/a3/logcat.txt",
                 "fleet_logs": "android/J19/a3/fleet/", "log_tail": ["I GroundConsoleVM: land all sent to 3"]}
  }]
}
```
iOS fills `os_version` (for example 26.1), sets `api_level` to null and puts the simulator device type in `model`. Versions come from `dumpsys package` on Android and from the built app's Info.plist on iOS (CFBundleShortVersionString and CFBundleVersion, project.yml:28,131-132). The git SHA comes from the checkout.

## 6. Issue filing, dedupe and triage
- Fingerprint: the first 12 hex digits of the SHA-256 of `platform|kind|journey-or-explore|signature`. The signature is: for a crash or exception, the exception class plus the top 3 `com.flightrisk` or `FlightRisk` frames, with line numbers, lambda indexes and addresses stripped; for an assertion, the flow file plus the failing step's selector; for a timeout, the screen signature plus the awaited identifier; for error UI, the identifier plus the screen; for safety, the oracle name. The fingerprint goes in the title suffix `[e2e:<fp>]` and in a hidden body line `<!-- e2e-fingerprint: <fp> -->`.
- Dedupe: one `gh issue list --label "source: e2e" --state all --limit 1000 --json number,state,stateReason,title,body` call per run, matched locally (the search index can lag). If an open issue matches, the filer comments with the run link, SHA and repro rate, at most once per issue per day and never twice for the same SHA. If a closed issue completed as fixed matches, it reopens the issue and comments "reproduced on <sha>". If a closed issue marked not planned matches, it only counts the finding in the job summary. Otherwise it creates a new issue.
- Rate limit per run: at most 5 new issues and 10 comments, filed in priority order (critical first). The rest are listed in the job summary and picked up by the next run.
- Filing happens only from the nightly run (and a manual dispatch) on `main`, with `permissions: issues: write` and `GH_TOKEN: ${{ github.token }}`. Pull request runs never file. They fail or annotate the check and upload the report. Local runs never file unless `--file` is given.
- New labels (proposed, created by the owner with `e2e/harness/ensure_labels.sh`): `platform: android`, `platform: ios`, `source: e2e`, `e2e: flaky`. They follow the existing `priority:` and `area:` naming style.
- Triage rules (`e2e/triage.yml`, first match wins). Every rule adds `bug`, `source: e2e` and the platform label:

| Condition | Priority | Extra |
|---|---|---|
| kind = safety, or any failure in J12, J15, J19 or J20 | critical | none |
| crash or ANR (any journey or the crawler) | high | none |
| assertion or timeout in J01, J02, J09, J18 or J21-J23 (the core paths) | high | none |
| uncaught_exception, error_ui, other assertions or timeouts | medium | none |
| a finding that only appears in the release-build smoke run | as above | `area: release` |
| the crawler left the app and could not return, or an unclassified dialog | medium | `needs decision` |
| cosmetic, or the rollup of untagged controls | low | none |
| classification = flaky (see section 7) | low | `e2e: flaky` |

- Issue body: summary; numbered steps from `steps`; the repro command; the replay flow in a collapsed block; an environment table (app version and build, SHA, platform, OS and API level, device, timestamp, seed); the error and its frames; a redacted log excerpt of at most 60 lines; links to the screenshot and the artifacts; the repro rate; the hidden fingerprint.
- Privacy: issues never contain images. Screenshots stay in the run artifacts (30-day retention) and are only linked. Every image an app can show in CI is synthetic: manifest-checked gallery fixtures, the grey fake-fleet frames, the `testsrc2` video, an emulated camera with no webcam, and no camera on the simulator. `--file` refuses to run on a physical device or when the AVD's `hw.camera.back` is a webcam. `redact.py` replaces the per-run edge token, the dashboard key and the dummy Claude key by literal value, and also masks bearer and `sk-` patterns and email addresses, before any text leaves the runner.

## 7. CI workflows
- `.github/workflows/e2e-pr.yml`: runs on `pull_request` with a paths filter (`mobile/**`, `ios/**`, `e2e/**`, `flightrisk/dashboard/**`, `flightrisk/transport.py`, `scripts/demo_fake_fleet.py`) and `permissions: contents: read`. It has the jobs `android-smoke` and `ios-smoke` (suite S: 6 Android journeys and 5 iOS journeys) and uses the same concurrency pattern as tests.yml:9-12.
- `.github/workflows/e2e-nightly.yml`: runs on `schedule` (`17 7 * * *`) and `workflow_dispatch` (inputs: `seed`, `suite`, `file_issues`, default false until the owner enables it). Jobs: `android-journeys`, `android-explore` (crawler plus `monkey -p com.flightrisk.app -s $SEED --throttle 200 --pct-syskeys 0 5000`), `android-release-smoke` (minified build, J01, J06 and J15, no hooks), `ios-journeys`, `ios-explore` and `file-issues`. The `file-issues` job needs all the others, runs on ubuntu, downloads the reports and has `issues: write`.
- Android setup: `reactivecircus/android-emulator-runner@v2` (v2.37.0 or v2.38.0, pinned by SHA when implemented; https://github.com/ReactiveCircus/android-emulator-runner) with api-level 35, google_apis, x86_64, the pixel_6 profile, `disable-animations: true`, AVD snapshot caching, and a KVM udev step (https://github.blog/changelog/2024-04-02-github-actions-hardware-accelerated-android-virtualization-now-available/). A weekly API 26 smoke run covers minSdk (build.gradle.kts:107). It reuses tests.yml:96-114 (temurin 17, Gradle cache) and the Linux Python install at tests.yml:52-56 for the fleet.
- iOS setup: `macos-15` pinned, with `xcode-select` to a pinned Xcode. It runs `xcodebuild -project ios/FlightRisk.xcodeproj -scheme FlightRisk -sdk iphonesimulator -derivedDataPath build/ios build`, boots the first available iPhone (found with `xcrun simctl list -j`), then `simctl install`, `addmedia`, `privacy grant location` and `status_bar override`. It captures `log stream --predicate 'process == "FlightRisk"'`. The fleet uses the locked macOS install from tests.yml:58-63. The crawler runs with `xcodebuild test -only-testing:FlightRiskUITests/CrawlerUITests`, and its JSON is pulled from the `.xcresult` with `xcrun xcresulttool export attachments` (ASSUMPTION: Xcode 16 or later).
- Maestro install: the pinned release zip from GitHub, with its SHA-256 checked. The install never pipes curl to a shell.
- Permission dialogs: pre-granted through Maestro `permissions`, `pm grant` and `simctl privacy`. J05 runs denied. The system photo picker is driven only in the `pick_first_photo.{android,ios}.yaml` subflows. Every other journey uses `e2e.targetFixture`.
- Flakiness: each failing journey is retried up to 2 more times from a clean state. A crash, an ANR or a safety failure counts as real even once (the retries only measure the repro rate). Other kinds need 2 failures out of 3 to be "consistent". With 1 out of 3 they are "flaky" and appear in the summary. A flaky finding is filed (low, `e2e: flaky`) only after 3 flaky nightly runs; the count is read from the comments on its issue, so no extra store is needed. `e2e/quarantine.yml` (journey, issue, expiry date) keeps a journey running and reporting without gating pull requests. The filer comments on the quarantine issue instead of filing.
- Cadence and cost (runner minutes are free on this public repo; the estimates are ASSUMPTIONS until the first runs): on each pull request touching the paths above, Android smoke takes about 20 Linux minutes and iOS smoke about 25 macOS minutes. Nightly: Android journeys about 45, explore about 35, release smoke about 20; iOS journeys about 50, explore about 40; filing about 3. That is about 195 minutes a night, about 5,900 a month. Nightly jobs run in parallel, so they finish in about 50 minutes.
- Rollout: the app has never run on a device or emulator (mobile/README.md:100 @7b6e196), so the first nightly runs use `file_issues=false`. The owner reads the summary and enables filing after that.

## 8. Phased tasks (16 small PRs)
Every PR runs the existing tests.yml. The harness unit tests live in `tests/test_e2e_harness_*.py` so the existing pytest job collects them (pytest.ini:2). They must not use the `e2e` marker, which already means dashboard tests (pytest.ini:8).

| PR | Phase | Task | Files | Done when | Tier | Needs |
|---|---|---|---|---|---|---|
| 1 | 1 | Scaffold e2e/ (labels, triage, quarantine, ids registry, README) | `e2e/labels.yml`, `e2e/harness/ensure_labels.sh`, `e2e/triage.yml`, `e2e/quarantine.yml`, `e2e/ids.yaml`, `e2e/README.md` | `python -c "import yaml;[yaml.safe_load(open(f)) for f in ['e2e/triage.yml','e2e/quarantine.yml','e2e/ids.yaml','e2e/labels.yml']]"` | haiku | none |
| 2 | 1 | Harness core: schema, fingerprint, redact, triage engine, filer (dry run, gh mocked), check_ids lint | `e2e/harness/{schema,fingerprint,redact,triage,file_issues,check_ids}.py`, `tests/test_e2e_harness_core.py` | `python -m pytest -q tests/test_e2e_harness_core.py` | sonnet | 1 |
| 3 | 1 | Fixtures: synthetic images and manifest, testsrc2 clip, fake Tello shim, fleet wrapper, oracles | `e2e/fixtures/*`, `e2e/harness/{fake_tello,fleet,oracles}.py`, `tests/test_e2e_harness_fixtures.py` | `python -m pytest -q tests/test_e2e_harness_fixtures.py && python e2e/harness/fake_tello.py --self-test` | sonnet | 1 |
| 4 | 2 | Android tags: `testTagsAsResourceId` at the root plus tags on every untagged control (section 2.1) | the Android ui/** files listed, MainActivity.kt, `e2e/ids.yaml` | `cd mobile && ./gradlew :app:testDebugUnitTest :app:assembleDebug && cd .. && python e2e/harness/check_ids.py --platform android` | sonnet | 1 |
| 5 | 2 | iOS identifiers on every control and tab, and replace the label assertion at DemoUITests.swift:54 | ios/FlightRisk/UI/**, DemoUITests.swift, `e2e/ids.yaml` | `xcodebuild build-for-testing -project ios/FlightRisk.xcodeproj -scheme FlightRisk -destination 'generic/platform=iOS Simulator' && python e2e/harness/check_ids.py --platform ios` | sonnet | 1, #264 merged |
| 6 | 2 | Android debug-only launch hooks plus a release-clean check | `mobile/app/src/debug/.../e2e/E2ELaunchHooks.kt`, `src/release/...` (no-op twin), MainActivity.kt, TelloConnection or WifiChecker seam, `e2e/harness/check_release_clean.py` | `cd mobile && ./gradlew :app:testDebugUnitTest :app:assembleRelease && cd .. && python e2e/harness/check_release_clean.py --apk mobile/app/build/outputs/apk/release/*.apk` | opus | 4 |
| 7 | 2 | iOS `#if DEBUG` launch hooks (ground URL and key, target fixture) plus a release check | `ios/FlightRisk/FlightRiskApp.swift`, `ios/FlightRisk/Config/E2ELaunchHooks.swift`, `ios/FlightRiskTests/E2ELaunchHooksTests.swift` | `xcodebuild test -project ios/FlightRisk.xcodeproj -scheme FlightRisk -only-testing:FlightRiskTests/E2ELaunchHooksTests -destination 'platform=iOS Simulator,name=iPhone 17'` | sonnet | 5 |
| 8 | 3 | Maestro runner (retries, log capture, collect.py) and smoke flows J01, J06, J09, J15 | `e2e/harness/{run_e2e,collect,devices}.py`, `e2e/maestro/{config.yaml,flows/J01..,subflows/*}` | `python e2e/harness/run_e2e.py --platform android --suite smoke --no-file` exits 0 on a local emulator | sonnet | 2, 4, 6 |
| 9 | 3 | The pull request workflow (both jobs) | `.github/workflows/e2e-pr.yml` | `actionlint .github/workflows/e2e-pr.yml` and both jobs green on the PR | sonnet | 8, 7 |
| 10 | 3 | Journeys batch A: J02-J07, J24-J28 | `e2e/maestro/flows/*` | `python e2e/harness/run_e2e.py --platform android --journey J02-J07,J24-J28 --no-file` and the same for ios | sonnet | 8 |
| 11 | 3 | Journeys batch B (ground, fleet, safety): J14-J23, J29 | `e2e/maestro/flows/*`, oracle wiring | `python e2e/harness/run_e2e.py --platform ios --journey J14-J23,J29 --no-file` and the same for android | opus | 3, 8 |
| 12 | 3 | Journeys batch C (Android drone): J08, J10-J13, J30 | `e2e/maestro/flows/*`, the redirect setup in devices.py | `python e2e/harness/run_e2e.py --platform android --journey J08,J10-J13,J30 --no-file` | sonnet | 3, 6, 8 |
| 13 | 4 | Android crawler (UiAutomator) plus the monkey step | `mobile/app/src/androidTest/.../e2e/CrawlerTest.kt`, build.gradle.kts (the `androidx.test.uiautomator` dependency, absent today: :526-534), `e2e/crawler/denylist.json` | `python e2e/harness/run_e2e.py --platform android --explore --seed 1 --steps 50 --no-file` | opus | 4, 6 |
| 14 | 4 | iOS crawler (XCUITest) | `ios/FlightRiskUITests/CrawlerUITests.swift`, `ios/project.yml` if needed | `python e2e/harness/run_e2e.py --platform ios --explore --seed 1 --steps 50 --no-file` | opus | 5, 7 |
| 15 | 4 | Replay-flow generator plus the untagged-control rollup | `e2e/harness/replay.py`, `tests/test_e2e_harness_replay.py` | `python -m pytest -q tests/test_e2e_harness_replay.py` | sonnet | 13 |
| 16 | 5 | The nightly workflow, release smoke, filing job, rate limit and job summary | `.github/workflows/e2e-nightly.yml`, `e2e/harness/file_issues.py` (live mode) | `actionlint .github/workflows/e2e-nightly.yml` and a `workflow_dispatch` run with `file_issues=false` that is green and has a summary | sonnet (opus critic for the token permissions) | 9-15 |

Parallel lanes: PRs 2 and 3 run together. PRs 4-7 run together; 4 is unblocked now that #263 has merged, and 5 waits for #264. PRs 10-12 and 13-14 run together after 8.

## 9. Risks and open questions
Risks:
- The iOS PhotosPicker and the Android system photo picker run out of process. Their automation can break between OS versions, so they are limited to one subflow each, and the rest use `e2e.targetFixture`.
- SwiftUI `tabItem` identifiers may not reach the accessibility tree. PR 5 spikes this first; the fallback is the tab bar button index in one iOS-only subflow.
- No synthetic image may pass the person check. The fallback is described in section 3.
- Emulator boot and KVM can be flaky on hosted runners. Mitigations: snapshot caching, one retry of the job setup, and quarantine.
- The edge fake source may pull ML models at startup on the runners (ASSUMPTION: it does not). If it does, cache them.
- The first runs will find many issues (no device run yet), hence the dry-run rollout and the rate limit.
- macOS runner images and Xcode change underneath the jobs, so the runner image and Xcode are pinned.

Open questions for the owner (defaults apply if there is no answer):
1. May the apps carry the debug-only test hooks in section 3? That includes bypassing the Tello Wi-Fi gateway check in debug builds, guarded by the release-clean check. Default: yes.
2. Should the pull request smoke job be a required check from the start, or advisory until it has been green for two weeks? Default: advisory.
3. Screenshots: should issues link to Actions artifacts (login required, 30-day expiry), or embed images through a dedicated `e2e-artifacts` branch? Default: artifact links only, which keeps every image out of the issues.
