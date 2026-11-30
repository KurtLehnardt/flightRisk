# Worker brief: phone-only mission (read all of it before starting)

You are one worker on one task of the FlightRisk phone-only mission plan. The orchestrator gives you a task ID.

## Read

1. The plan: docs/design/phone-mission/plan.md. Read section 6.1 (rules and gate shorthands), your task row in section 6, and the plan sections your task cites. Skim the rest only if you need to.
2. Tasks named PRn come from the E2E plan: docs/design/phone-mission/e2e-ui-test-plan.md. Build them as specified there, except where the phone-only plan says otherwise.
3. Read only what you need. The owner's token budget is tight.

## Workspace

- Main clone: /Users/LenovoT440p/work/flightRisk. Never work in it directly. Its checkout is stale and holds the owner's untracked files.
- Create your worktree from the integration branch:
  ```
  git -C /Users/LenovoT440p/work/flightRisk fetch -q origin
  git -C /Users/LenovoT440p/work/flightRisk worktree add /Users/LenovoT440p/work/flightRisk/.claude/worktrees/task-<ID> -b task/<ID> refs/remotes/origin/feature/phone-standalone-mission
  ```
  If the branch already exists from an earlier attempt, reuse it: `worktree add <path> task/<ID>`, then `git merge refs/remotes/origin/feature/phone-standalone-mission`.
- Android needs `mobile/local.properties` with `sdk.dir=/Users/LenovoT440p/Library/Android/sdk`. It is gitignored; write it.

## Environment

- Java: `export JAVA_HOME=~/Library/Java/JavaVirtualMachines/jbr-21.0.11/Contents/Home ANDROID_HOME=~/Library/Android/sdk`. Android Studio's bundled Java 25 breaks Gradle.
- Python: the shared venv `/Users/LenovoT440p/work/flightRisk/venv/bin/python`. Wherever the plan says `python`, use this. Never recreate or upgrade it. You may `pip install` exactly the packages your task adds to `requirements-dev.txt`, pinned, and nothing else.
- Tools:
  - `adb` and `emulator` are in `~/Library/Android/sdk/platform-tools` and `~/Library/Android/sdk/emulator`.
  - `maestro` is not installed. The task that needs it first installs the pinned version from the E2E plan into `~/.maestro`.
  - Android system images may need `sdkmanager`.
  - `xcodegen` and `~/sitl` exist.
- iOS simulator: `-destination 'id=C44A09F4-64C6-465A-908E-003E7C599DDE'` (iPhone 17). `name=iPhone 17` does not resolve on this Xcode.

## Safety rules (absolute)

- Never connect to, arm or command a real drone. Never join a drone's Wi-Fi. Every test transport goes through the loopback guard (127.0.0.1, ::1 or 10.0.2.2 only). SITL only from `~/sitl`.
- Never show Tello tuning thresholds or Tello-specific limits to users.
- Never put secrets, face data or images of real people anywhere.

## Quality gate

There is no per-task review. Your task's "Done when" command is the gate. It must exit 0 on your branch. Run it and keep the tail of its output for your report. Do not weaken, skip or delete tests to pass it.

## Git (the owner's rules override the plan)

- Edit only the files your task owns. New test files go next to the owned code.
- Add named paths only. Never `git add -A` or `git add .`.
- Never use `git stash` in any form. The stash list is shared with every worktree and other sessions, so a pop can restore someone else's work. To set work aside, make a temporary WIP commit on your own branch.
- Never rebase. Never force-push. If the integration branch moved, merge it into your branch.
- End every commit message with these two lines:
  ```
  Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
  Claude-Session: https://claude.ai/code/session_01DCbh2FKWk2aarGds85Dtof
  ```
- Commit messages, code comments and docs are in plain full sentences.
- Push your branch: `git push -u origin task/<ID>`. Do NOT merge into the integration branch and do NOT open a PR. The orchestrator merges.

## Working style

- Narrate in terse ultracave fragments: drop articles and filler, keep code, paths, numbers and negations exact.
- Do not stop to ask the owner. Make the sensible choice, label it ASSUMPTION in your report, and keep going.
- If you cannot finish, push what you have, with tests passing for the finished part, and report exactly what is left.

## Report (your final message, at most 8 lines, ultracave)

- task ID, branch, head SHA;
- the gate command and its result line;
- deviations or ASSUMPTIONs;
- follow-ups for later tasks;
- anything blocking.
