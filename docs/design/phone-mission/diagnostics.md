# Phone diagnostics: spec

This is the persisted spec of the in-app logging of the phone-only mission (plan section 8). One
spec, two implementations: Kotlin in `mobile/mission` (package `com.flightrisk.mission.diag`, pure
JVM) and Swift in `ios/FlightRiskGround/Sources/MissionCore/Diag`. The executable form of this spec
is the Python reference in `scripts/diag_reference/`, and its outputs are the vectors in
`tests/fixtures/diag/`. When this text and a vector disagree, the vector wins and this text is fixed.

| Piece | Where | Task |
|---|---|---|
| Facade, record, sink and poster interfaces, in-memory pipeline | `Diag.kt`, `Diag.swift` | L1 |
| Vectors, reference, this spec, secrets test, gitignore | `scripts/diag_reference/`, `tests/fixtures/diag/`, `tests/test_no_committed_secrets.py` | L1 |
| Pipeline: scrubber, precision, rate limiter, rings, consent and region logic, uploader, Loki sink | `KM/diag/**`, `SP/MissionCore/Diag/**` | L3, L4 |
| Sentry and Crashlytics sinks, sink factory, owner override, E2E hooks | apps | L5, L6 |
| Settings, notice, region signals | apps | L7, L8 |
| Docs and store forms | `docs/` | L9 |
| Journeys J47-J50 | `e2e/` | L10 |

## 1. Facade

Core and app code log only through `Diag` (plan 6.1). A call whose level is off costs one level
check: Kotlin fields are an `inline` lambda, Swift fields an `@autoclosure`. Before `install`, every
call is a no-op and nothing is evaluated. The facade never throws and never blocks.

| | Kotlin | Swift |
|---|---|---|
| Install | `Diag.install(pipeline, DiagConfig(app, plat, session), threshold, clock, random)` | `Diag.install(pipeline:config:threshold:clock:random:)` |
| Log | `Diag.d/i/e(event) { mapOf(...) }` | `Diag.d/i/e(event, [...])` |
| Error | `Diag.e(throwable) { extra }` | `Diag.e(error: err, extra)` |
| Action | `suspend Diag.action(name) { }`, `Diag.actionBlocking(name) { }` | `await Diag.action(name) { }`, `Diag.actionSync(name) { }` |
| Trace | `Diag.trace(fn) { }` | `Diag.trace(fn) { }` |
| Detail | `Diag.setThreshold(DiagDetail.NORMAL.threshold)` | `Diag.setThreshold(DiagDetail.normal.threshold)` |
| Current id | `Diag.currentCid()` | `Diag.currentCid` |
| Event names | `DiagEvent.DRONE_TX` | `DiagEvent.droneTx` |
| Test pipeline | `InMemoryDiagPipeline` | `InMemoryDiagPipeline` |

- **Record.** `{"v":1,"ts":ms,"lvl":"d|i|e","ev":name,"cid":id|null,"seq":n,"sess":id,"app":ver,"plat":"android|ios","f":{...}}`.
  `seq` counts from 1 per install of the facade (per launch). `sess` is random per launch. There is
  no account, hardware, advertising or install id in a record; the diagnostics id (random per
  install, rotated on opt-out and on "delete local data") travels on the batch (`DiagBatch.diagnosticsId`), so a sink can
  attach it once. `toJson()` / `json()` give compact JSON with sorted keys.
- **Field values.** Strings, integers, doubles, booleans, null, lists and string-keyed maps. Byte
  arrays (`ByteArray`, `DiagValue.bytes`) and unknown types serialize as `[redacted:binary]`;
  non-finite doubles as null.
- **Actions.** `action(name)` opens a correlation id (64 random bits, 16 lowercase hex), logs
  `ui.action` at info with `phase` `start` and `end`, `dur_ms`, `outcome` (`ok`, `error`,
  `cancelled`), `error_type`, and `parent_cid` when nested, and stamps every record inside. Kotlin
  carries the id in a `ThreadContextElement` (`DiagCorrelation`), so plain functions and child
  coroutines of scopes opened inside the action see it; a coroutine launched in an outer scope
  (a `viewModelScope` captured earlier) does not, so pass `coroutineContext[DiagCorrelation]`
  along. Swift carries it in a `TaskLocal` (`DiagContext.cid`), inherited by `async let`, task
  groups and `Task {}`, not by `Task.detached`. The runner logs `machine.transition` inside the
  action that fed the event, so reducer events carry the id of the action that caused them.
- **Errors.** `type`, `msg` and `stack`. Kotlin: the exception class, the message plus up to three
  causes (`msg | caused by T: m`), and up to 30 frames whose class starts with `com.flightrisk.`
  (the first 3 frames when none does), as `Class.method:line`. Swift errors carry no stack, so
  Swift records up to 30 frames of the log site whose module is `FlightRisk`, `MissionCore`,
  `DroneLinks` or `MissionUI`. The scrubber runs over all of it.
- **Call-site rules.** Use names from `events.json` and only the fields listed for the event (others
  are dropped). Never log payload bytes, images, frames, embeddings, keys or text the user typed.
  Coordinates go only in fields marked as location; never format them into `msg` or other strings,
  because location precision finds fields by schema.

### Sinks and poster

```kotlin
interface LogSink { val name: String; suspend fun accept(batch: DiagBatch): SinkResult; suspend fun flush(); suspend fun disable(purge: Boolean); suspend fun enable() {} }
sealed interface SinkResult { Accepted; Retry(status: Int?, retryAfter: String?); Rejected(status: Int) }
fun interface DiagPoster { suspend fun post(request: DiagPostRequest): DiagPostResponse }  // throws IOException on network errors
```

Swift has the same shapes (`LogSink`, `SinkResult`, `DiagPoster`, `DiagPostRequest`, `DiagPostResponse`,
all `Sendable`, async). A sink that wraps a vendor SDK returns `Accepted` once the SDK has the
batch. The Loki sink (L3, L4) posts through a `DiagPoster`: on Android a plain HTTPS client, on iOS
N3's route choice between `URLSession` and the cellular-only `NWConnection` poster. `Retry` carries
the raw `Retry-After` header; the uploader parses it (section 6). `enable()` runs after consent and
`disable(purge = true)` on opt-out. Crash capture is installed by a sink when it is enabled.

## 2. Pipeline order

1. Facade builds the record (level already checked).
2. Rate limiter (section 5). Dropped records are counted, never built further.
3. Scrubber, all three layers, with location precision `full` (section 3, 4), then the caps.
4. Local ring (8 MB in rotated files). Local logs ignore the sharing switch and stay exportable.
5. If sharing is `on`: the record enters each enabled sink's upload queue with the user's location
   precision applied.
6. At send time the uploader applies the precision setting again (it may have been lowered since),
   and each sink hook (`beforeSend`, `beforeSendLog`, `beforeBreadcrumb` for Sentry) runs the
   scrubber again. Scrubbing is idempotent: running it on its own output changes nothing (a vector
   test checks this on every case).

The pipeline runs on a background, low-priority executor, never on the mission runner.

## 3. Scrubber

Vectors: `deny_list.json` (the rules), `scrub_cases.json` (text, key, field and record cases).

1. **Allowlist.** A top-level field of `f` not listed for its event in `events.json` is dropped and
   counted (`diag.dropped.fields`). An event name not in the catalogue keeps no fields; a name that
   does not match `event_name_pattern` or is over 64 characters becomes `invalid`. The meta field
   `_truncated` is allowed on every event.
2. **Deny list.** At any depth, a key is split into tokens by `key_token_pattern`
   (`[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+`, lowercased), so `faceEmbedding`, `EDGE_TOKEN`, `x-api-key`
   and `reID` all split. The first rule in `words` whose tokens appear consecutively names the
   rule; the last token may carry `s` or `es`. The value becomes `[redacted:<rule>]`, whatever its
   type, except booleans and null, which are kept. Words: the plan's list (images, frames, jpeg,
   png, bitmap, thumbnail, snapshot, crop, photo, face, embedding, vector, reid, api key, token,
   edge_token, secret, dsn, password, psk, passphrase, keystore, keychain, authorization, cookie,
   credential) plus jpg, passwd, pwd, auth, private key, access key and session key from
   `obs_redact.py`.
3. **Value patterns.** Every string at any depth, messages, stack frames and list items included,
   is cut to `scrub_input_max_chars` (4096 code points), then rewritten by `value_rules` in order:
   data URIs, base64 image heads (`/9j/`, `iVBORw0KGgo`, GIF, WebP), Grafana tokens (`glc_`,
   `glsa_`), Sentry keys, the key shapes of `obs_redact.py` verbatim (Anthropic, OpenAI-style,
   GitHub, AWS, Google, Slack, JWT), URL user info, `Authorization` values, Bearer and Basic
   credentials, `key=value` and `"key": value` pairs whose key ends in a deny word, `WIFI:` strings,
   email addresses, runs of more than 32 numbers, and base64 runs over 200 characters. A match
   becomes the text of group `keep` (when not 0), then `[redacted:<rule>]`, then `suffix`. Patterns
   use only syntax that Python `re` with `ASCII`, `java.util.regex` and ICU read alike: explicit
   ASCII classes, fixed-width lookbehind, numbered groups. Compile them once.
4. **Structure and caps.** A list of more than 32 numbers becomes `[redacted:numeric_array]`.
   Containers nested deeper than 4 become `[truncated:depth]`. A longer list keeps 31 items and
   then `[truncated:<n>]`; a map with more than 32 keys keeps the first 31 in sorted order and
   `_truncated_keys: n`; keys are cut to 64 characters. Strings are capped after scrubbing to 500
   code points, the last 14 being `...[truncated]` (scrub first, then cut, so a secret across the
   cut is never half visible).
5. **Record cap.** The canonical size is the UTF-8 length of compact JSON with sorted keys, an
   unescaped `/`, raw non-ASCII and `allow_nan` off. Over 4096 bytes, `f._truncated` is set and the
   largest field value (ties to the smaller key) becomes `[truncated]` until the record fits; if
   every field is replaced and it still does not fit, `f` becomes `{"_truncated": true}`.

Known false positives are accepted (they only hide harmless text): `basic mode`, `surface=...`,
`input_tokens=...`, a long run of letters.

**Leak tests (L3, L4 repeat `tests/test_diag_vectors.py` on their platform).** Plant a random secret
under every deny key spelling (snake, camel, upper, prefixed, plural, hyphenated), nested in maps,
lists of maps, messages (`k=v`, `"k": "v"`, `k: v`) and exception text, plus Bearer, Basic, URL user
info, `sentry_key=`, `WIFI:` and email shapes; fail if the serialized record, the ring file or the
sink payload contains it. Feed the bytes of the E2E target fixture (and a synthetic JPEG) as
base64, URL-safe base64, hex, a data URI, a byte array and a number list, and a random 512-float
embedding as a list, JSON text, formatted text and base64 of its float32 bytes; fail if any
16-character window of the encodings or any two consecutive floats appear.

## 4. Location precision

Fields marked `"location": "lat"|"lon"` in `events.json` (alert, failsafe, mission.start home,
link.lost last position). `full` rounds to 6 decimals, `coarse` to 2 (about 1.1 km of latitude),
`none` removes them. A marked field that is not a finite number is removed. Rounding: `a = |x|·10^d`,
`r = floor(a)`, `r += 1` when `a − r ≥ 0.5`, result `sign(x)·r/10^d`, `0.0` when `r` is 0
(`location_cases.json`, compare as doubles). Local ring records use `full`; anything that can leave
the device uses the setting. ASSUMPTION: the user's own mission log export keeps full precision.

## 5. Volume

All numbers live in `constants.json` (from `scripts/diag_reference/constants.py`; ASSUMPTIONs until
field data). Token buckets per level in integer milli-tokens: capacity `burst·1000`, refill
`per_s` milli-tokens per elapsed millisecond, cost 1000, start full, no refill when the clock goes
back (debug 100/s burst 500, info 20/s burst 100, error 10/s burst 50; ASSUMPTION: the info and
error bursts are 5 s of rate, like debug's). Drop counts per level and unknown-field counts are
reported as `diag.dropped` at most once a minute: before each operation, when 60 s have passed
since the window opened, a report is emitted if any count is non-zero, the counts reset and a new
window opens (`rate_cases.json`). The report bypasses the buckets.

Detail: release builds default to Normal (info), debug builds to Detailed (debug). Detailed chosen
by the user reverts to the build default 24 h after it was chosen (`level_cases.json`). Upload
follows the local level.

## 6. Uploader

`uploader_cases.json` replays scripts of `submit`, `tick`, `response`, `network_error`, `share`
and `flying` steps with explicit times, and lists every output (`send`, `ok`, `retry_at`, `drop`,
`cancel`, `purge`, `disable`, `enable`). Implementations expose `tick(now)` and a fake clock for
it. A case may override constants (`constants`). Rules (also in the file's `doc`):

- Only sharing `on` queues records; records from while it was `pending` or `off` never upload.
- One queue per sink; a record costs its canonical bytes plus 1 (JSON Lines). Over
  `upload_queue_bytes`, the oldest records not in flight are evicted.
- A batch is at most 200 records and 256 KB (always at least one record). It is sent when full or
  when its oldest eligible record is 30 s old, at most one batch per 10 s per sink, nothing while
  today's (UTC) uploaded bytes are at or over 10 MB. While the mission is `FLYING` only error
  records are eligible; the rest wait.
- 2xx accepts; 429 and 503 retry after `Retry-After` (delta seconds, or an IMF-fixdate minus now,
  clamped to [0, 1 h]; other forms count as missing); 408, other 5xx and network errors retry with
  backoff; anything else drops the batch. Backoff for attempt n is
  `d = min(15 min, 5 s·2^min(n−1, 20))`, `delay = d/2 + floor(r·(d − d/2))`, `r` from the case.
- Opt-out cancels in-flight requests, purges every queue and calls `disable(purge = true)` on every
  sink. Gzip is applied by each sink to its own body and is not part of the vectors.

## 7. Consent, region and location setting

**Region verdict** (`regions.json`, `region_cases.json`). Signals: locale region, SIM country and
network country (Android `TelephonyManager`, no permission), and the time-zone id. iOS has no
usable SIM country (CoreTelephony carrier data is deprecated and returns placeholders since iOS
16; ASSUMPTION, L8 verifies), so it passes locale and time zone only. Each signal classifies as
`absent`, `in`, `out` or `unclear` by the rules in `regions.json`. Any `in` gives
`consent_required`; every available signal `out` with at least two available gives `default_on`;
anything else gives `ask`. The country set is the EU 27 with Åland and the outermost regions that
have their own codes (GF, GP, MF, MQ, RE, YT), the EEA (IS, LI, NO, with SJ), the UK (GB) with
Gibraltar and the Crown Dependencies (GI, GG, IM, JE), and the aliases EU, EZ, UK and EL. The
time-zone table maps every id a phone reports for those countries (IANA tz 2026f `zone.tab` and
`backward`). Canonical `zone1970.tab` zones that cover a listed country but whose principal country
is outside (Europe/Zurich, Europe/Belgrade, Africa/Abidjan, Africa/Nairobi, Asia/Dubai,
America/Puerto_Rico) are `unclear`, as are offset ids (UTC, GMT, CET, Etc/GMT-1, GMT+01:00). An
unlisted `Area/Location` id is `out`; any other id is `unclear`. A test cross-checks the table with
the system `zone.tab`. All of these choices only ever add prompts. Deviation from the plan text:
the plan says "mapped through zone1970.tab"; phones report per-country ids, and mapping through
`zone1970.tab` alone would flag every Swiss, Kenyan or Emirati phone as in the EU, so the table
uses the per-country ids and keeps the merged zones as `unclear`.

**Consent** (`consent_cases.json`). Record `{choice: on|off, source: default|prompt|settings,
text_version, at}`. `screen(record, verdict, text)` gives what to show and whether sharing is
`on`, `off` or `pending`:

1. No record: `default_on` shows the notice ("We share app logs to fix problems. No photos. Change
   in Settings."), others the prompt ("Share app logs?", Share, Don't share). Sharing is `pending`
   (nothing queued for upload) until the user acknowledges or answers.
2. Choice `off`: nothing shown, sharing off. An opt-out is never re-asked (ASSUMPTION).
3. Choice `on` from `default` while the verdict is `consent_required` or `ask`: the prompt. A
   default never counts as consent once the region needs consent.
4. Choice `on` older than a material text version: `consent_required` and `ask` re-ask; `default_on`
   re-shows the notice. Pending until answered.
5. Otherwise nothing shown, sharing on.

`apply(record, action, now, text)` gives the new record and effects. Any change to off has the
effects `cancel_uploads`, `purge_queue`, `disable_sinks`, `rotate_id`. "Delete local data" has
`cancel_uploads`, `purge_queue`, `clear_local_ring`, `rotate_id` and keeps the consent record
(ASSUMPTION: the choice is a setting, not data).

**Location setting.** Full (default while sharing is on), Coarse, None (section 4).

## 8. Secrets

| Value | Android | iOS |
|---|---|---|
| Sentry DSN | `flightrisk.sentryDsn` in `mobile/secrets.properties` or env `FLIGHTRISK_SENTRY_DSN` | `FLIGHTRISK_SENTRY_DSN` in `ios/Config/Secrets.local.xcconfig` |
| Firebase config | `mobile/app/google-services.json` | `ios/Config/GoogleService-Info.plist` |
| Loki URL, user, write token | `flightrisk.lokiUrl`, `.lokiUser`, `.lokiToken` in `mobile/secrets.properties` | same keys in `Secrets.local.xcconfig` |

All four files are gitignored (root `.gitignore` and `mobile/.gitignore`).
`tests/test_no_committed_secrets.py` fails when a tracked file holds a `glc_` token (32 or more
characters after the prefix), a Sentry DSN with a 32-hex key, or a Firebase config file (by name or
content), when one of the four paths stops being ignored, and, when `GRAFANA_API_KEY` is set, when
a tracked file contains its value (compared, never printed). Fake values in vectors stay shorter
than those shapes and contain `TESTONLY`. A build without the values builds and runs with that
sink off.

## 9. Vectors

| File | Content |
|---|---|
| `constants.json` | Every number of sections 3-6 |
| `events.json` | Event catalogue: level, allowed fields, types, location marks |
| `deny_list.json` | Deny words, key tokenizer, value rules, markers |
| `scrub_cases.json` | Text, key, field (with precision) and record (with cap) cases |
| `location_cases.json` | Rounding of single values |
| `rate_cases.json` | Token buckets and drop reports |
| `level_cases.json` | Effective detail and the level gate |
| `regions.json`, `region_cases.json` | Country and time-zone table, verdict cases |
| `consent_cases.json` | Screen and action cases |
| `uploader_cases.json` | Retry-After parsing, backoff, status classes and scripted runs |

Regenerate with `python scripts/make_diag_vectors.py --write`; `--check` (part of `G-VEC`) fails on
any drift. Kotlin tests find the files at `File(MissionFixtures.dir.parentFile, "diag")`; Swift
tests six directories up from a file in `Tests/MissionCoreTests/Diag/`. `:mission:test` declares
only `tests/fixtures/mission_core` as an input, so after changing a diag vector run Gradle with
`--rerun-tasks` (or touch a test) until W0-1's build file also declares `tests/fixtures/diag`.
L3 and L4 must pass every case of every file, the leak tests and the idempotence check.
