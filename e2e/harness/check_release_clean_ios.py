#!/usr/bin/env python3
"""Fails when an iOS Release app contains a debug-only E2E launch hook.

Usage: check_release_clean_ios.py --app path/to/FlightRisk.app [--build]

With --build, builds the Release configuration for the iOS simulator first (without models;
this is a check build, never a store build) and checks the product it names. The check reads
the main binary as bytes and fails on any hook type name or `e2e.` launch-argument key.
"""
import argparse
import glob
import os
import subprocess
import sys

HOOK_STRINGS = [
    b"E2ELaunchHooks",
    b"e2e.telloHost", b"e2e.mavlinkHosts", b"e2e.videoPortBase", b"e2e.heading",
    b"e2e.injectMatch", b"e2e.mode", b"e2e.groundUrl", b"e2e.groundKey",
    b"e2e.targetFixture", b"e2e.onboardingComplete",
]
REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def build(derived: str) -> str:
    subprocess.run(
        ["xcodebuild", "build", "-project", os.path.join(REPO, "ios/FlightRisk.xcodeproj"),
         "-scheme", "FlightRisk", "-configuration", "Release", "-sdk", "iphonesimulator",
         "-destination", "id=C44A09F4-64C6-465A-908E-003E7C599DDE",
         "-derivedDataPath", derived, "FLIGHTRISK_ALLOW_RELEASE_WITHOUT_MODELS=YES",
         "CODE_SIGNING_ALLOWED=NO"],
        check=True)
    return os.path.join(derived, "Build/Products/Release-iphonesimulator/FlightRisk.app")


def scan(app: str) -> list:
    if not os.path.isdir(app):
        raise SystemExit(f"not an app folder: {app}")
    found = []
    files = [p for p in glob.glob(os.path.join(app, "**"), recursive=True) if os.path.isfile(p)]
    for path in files:
        if path.endswith((".png", ".car", ".mlmodelc", ".bin")):
            continue
        with open(path, "rb") as handle:
            data = handle.read()
        for needle in HOOK_STRINGS:
            if needle in data:
                found.append((os.path.relpath(path, app), needle.decode()))
    return found


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--app")
    parser.add_argument("--build", metavar="DERIVED_DATA_DIR")
    args = parser.parse_args()
    app = build(args.build) if args.build else args.app
    if not app:
        parser.error("give --app or --build")
    hits = scan(app)
    for path, needle in hits:
        print(f"FAIL: {needle} found in {path}")
    if hits:
        return 1
    print(f"release-clean: no E2E hook strings in {app}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
