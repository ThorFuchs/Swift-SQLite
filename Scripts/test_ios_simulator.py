#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run the test suite on an iPhone simulator and build it for iOS devices.

Usage: Scripts/test_ios_simulator.py --output DIR [--trait IsolatedEngine|SQLiteVector]

Needs a Mac whose selected Xcode has an iPhone simulator for its own SDK. xcodebuild
can't switch on a package's traits, so the script tests a copy of the committed files
in which the requested trait is on by default. Tests run one at a time: a simulator that
has just booted stalls for seconds when hundreds start at once, and then every test with
a deadline fails. A failed run doesn't stop the later ones. DIR receives the logs, the capability
report of each run and summary.json.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
SCHEME = "Swift-SQLite-Package"
NO_TRAITS = ".default(enabledTraits: [])"
# A test that only exists with the trait. Its name in the log proves the trait was on.
TRAIT_TEST = {
    "IsolatedEngine": "SQLiteSwift runs the vendored engine through prefixed symbols",
    "SQLiteVector": "Exact and filtered top-k match a reference on the writer and on readers",
}


class RunFailed(Exception):
    """One run failed; the others still go ahead."""


def require(condition, message):
    if not condition:
        raise RunFailed(message)


def output(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True).stdout


def logged(log, command, cwd, env=None):
    """Run a long command with its output in a file; show the end of it on failure."""
    print("==", log.stem, flush=True)
    with log.open("w") as stream:
        status = subprocess.run(command, cwd=cwd, env=env, stdout=stream, stderr=subprocess.STDOUT).returncode
    text = log.read_text(errors="replace")
    if status:
        lines = text.splitlines()
        marked = [line for line in lines if re.search(r"error:|✘|recorded an issue|Fatal|crash", line)]
        print("\n".join(marked[:60] + ["…"] + lines[-60:]))
        raise RunFailed(f"{log.stem} failed with status {status}")
    return text


def simulator():
    """An available iPhone whose iOS version matches the selected Xcode's SDK."""
    sdk = output("xcrun", "--sdk", "iphonesimulator", "--show-sdk-version").strip()
    devices = json.loads(output("xcrun", "simctl", "list", "devices", "available", "-j"))["devices"]
    for runtime, entries in devices.items():
        match = re.search(r"\.iOS-(\d+)-(\d+)", runtime)
        if match and list(match.groups()) == sdk.split(".")[:2]:
            for device in entries:
                if device["name"].startswith("iPhone"):
                    return device["udid"], f"{device['name']}, iOS {'.'.join(match.groups())}"
    sys.exit(f"error: no iPhone simulator for iOS {sdk}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--trait", choices=sorted(TRAIT_TEST))
    args = parser.parse_args()
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)

    udid, device = simulator()
    header = (ROOT / "Sources/CSQLiteSwift/include/sqlite3.h").read_text()
    vendored = re.search(r'#define SQLITE_VERSION\s+"([^"]+)"', header).group(1)
    summary = {
        "commit": output("git", "-C", str(ROOT), "rev-parse", "HEAD").strip(),
        "trait": args.trait, "simulator": device,
        "xcode": " ".join(output("xcodebuild", "-version").split()),
        "swift": output("xcrun", "swift", "--version").splitlines()[0], "runs": {}, "failures": [],
    }
    failures = summary["failures"]

    with tempfile.TemporaryDirectory(prefix="swift-sqlite-ios.") as work:
        # The directory's name doesn't matter; the scheme comes from the package's name.
        package = Path(work) / "package"
        package.mkdir()
        archive = subprocess.run(["git", "-C", str(ROOT), "archive", "HEAD"], check=True, capture_output=True).stdout
        subprocess.run(["tar", "-x", "-C", str(package)], input=archive, check=True)
        if args.trait:
            manifest = (package / "Package.swift").read_text()
            require(manifest.count(NO_TRAITS) == 1, "Package.swift no longer has an empty default trait list")
            (package / "Package.swift").write_text(
                manifest.replace(NO_TRAITS, f'.default(enabledTraits: ["{args.trait}"])'))

        base = ["xcodebuild", "-scheme", SCHEME, "-derivedDataPath", f"{work}/derived", "CODE_SIGNING_ALLOWED=NO"]

        def simulator_run(configuration):
            name = f"simulator-{configuration.lower()}"
            result, report = f"{work}/{name}.xcresult", out / f"capabilities-{configuration.lower()}.json"
            # xcodebuild hands TEST_RUNNER_* variables to the test process without the prefix.
            text = logged(out / f"{name}.log", base + [
                "-configuration", configuration, "-destination", f"platform=iOS Simulator,id={udid}",
                "-resultBundlePath", result, "-parallel-testing-enabled", "NO", "ENABLE_TESTABILITY=YES", "test",
            ], package, {**os.environ, "TEST_RUNNER_SQLITE_PROFILE_REPORT": str(report),
                         "TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH": "1"})
            tests = json.loads(output("xcrun", "xcresulttool", "get", "test-results", "summary", "--path", result))
            counts = {key: tests[key] for key in ("totalTestCount", "passedTests", "failedTests", "skippedTests")}
            require(counts["passedTests"] > 0 and counts["passedTests"] == counts["totalTestCount"],
                    f"{name}: not every test passed: {counts}")
            engine = json.loads(report.read_text())
            require(engine["build"]["environment"] == "simulator", f"{name}: the report isn't from the simulator")
            version = engine["engine"]["version"]
            if args.trait:
                require(TRAIT_TEST[args.trait] in text, f"{name}: the {args.trait} tests didn't run")
                require(version == vendored, f"{name}: SQLite {version} instead of the vendored {vendored}")
            summary["runs"][name] = {
                "tests": counts["totalTestCount"], "sqlite": version,
                "operational": engine["profiles"]["operational"], "missing": engine["summary"]["missing"],
            }

        def device_build():
            logged(out / "device-release.log", base + [
                "-configuration", "Release", "-destination", "generic/platform=iOS", "build",
            ], package)
            summary["runs"]["device-release"] = "built, not run"

        # Booting takes most of the machine; start the tests once it is over.
        subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], check=True, stdout=subprocess.DEVNULL)
        for step in (lambda: simulator_run("Debug"), lambda: simulator_run("Release"), device_build):
            try:
                step()
            except RunFailed as error:
                print(f"error: {error}", flush=True)
                failures.append(str(error))

    (out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(json.dumps(summary, indent=2))
    if failures:
        sys.exit(f"error: {len(failures)} of 3 runs failed")


if __name__ == "__main__":
    main()
