#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compare the platform's default engine with the IsolatedEngine trait (issue #64).

Builds the benchmark package once per engine and configuration from an empty scratch
directory, records build time and stripped executable size, then runs the release
benchmarks alternately and records latency and peak memory. Prints Markdown tables and
writes comparison.json to the output directory.

    python3 Scripts/compare_engines.py --output DIR [--runs 3]

Compare numbers from one run of this script only: they depend on the machine.
"""
import argparse
import json
import os
import pathlib
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
ENGINES = ["default", "isolated"]
PRODUCT = "SQLiteSwiftBenchmarks"


def environment(engine):
    return {**os.environ, "SQLITESWIFT_BENCHMARK_ENGINE": engine}


def build(engine, configuration, scratch):
    command = ["swift", "build", "-c", configuration, "--product", PRODUCT, "--scratch-path", str(scratch)]
    # Fetching or resolving is not part of the build time; the package has no remote dependency.
    start = time.monotonic()
    done = subprocess.run(command, cwd=ROOT / "Benchmarks", env=environment(engine), text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    seconds = time.monotonic() - start
    if done.returncode:
        sys.exit(f"{engine} {configuration} build failed:\n{done.stdout}")
    shown = subprocess.run([*command, "--show-bin-path"], cwd=ROOT / "Benchmarks", env=environment(engine),
                           text=True, capture_output=True, check=True)
    executable = pathlib.Path(shown.stdout.strip()) / PRODUCT
    stripped = scratch / "stripped"
    shutil.copy2(executable, stripped)
    subprocess.run(["strip", str(stripped)], check=True, stderr=subprocess.DEVNULL)
    return executable, {"buildSeconds": round(seconds, 1), "strippedBytes": stripped.stat().st_size}


def run(executable):
    with tempfile.TemporaryFile() as output:
        child = subprocess.Popen([str(executable)], stdout=output, stderr=subprocess.DEVNULL)
        _, status, usage = os.wait4(child.pid, 0)
        child.returncode = os.waitstatus_to_exitcode(status)
        if child.returncode:
            sys.exit(f"{executable} exited with {child.returncode}")
        output.seek(0)
        results = json.load(output)
    peak = usage.ru_maxrss * (1 if sys.platform == "darwin" else 1024)
    return {item["name"]: item["medianMilliseconds"] for item in results}, peak


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--output", type=pathlib.Path, required=True)
    parser.add_argument("--runs", type=int, default=3)
    options = parser.parse_args()
    options.output.mkdir(parents=True, exist_ok=True)

    report = {"platform": platform.platform(), "machine": platform.machine(), "cpus": os.cpu_count(),
              "swift": subprocess.run(["swift", "--version"], text=True, capture_output=True, check=True)
              .stdout.splitlines()[0], "runs": options.runs, "engines": {}}
    with tempfile.TemporaryDirectory(prefix="compare-engines-") as temporary:
        executables = {}
        build("default", "debug", pathlib.Path(temporary) / "warm-up")  # fills the compiler's caches, not measured
        for engine in ENGINES:
            report["engines"][engine] = {}
            for configuration in ["debug", "release"]:
                scratch = pathlib.Path(temporary) / f"{engine}-{configuration}"
                executables[engine], measured = build(engine, configuration, scratch)
                report["engines"][engine][configuration] = measured
        samples = {engine: [] for engine in ENGINES}
        for index in range(options.runs):  # alternate, and swap the order every time
            for engine in ENGINES if index % 2 == 0 else reversed(ENGINES):
                samples[engine].append(run(executables[engine]))
    for engine in ENGINES:
        runs = samples[engine]
        report["engines"][engine]["peakMemoryBytes"] = round(statistics.median(peak for _, peak in runs))
        report["engines"][engine]["milliseconds"] = {
            name: [round(times[name], 3) for times, _ in runs] for name in runs[0][0]}

    (options.output / "comparison.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    default, isolated = (report["engines"][engine] for engine in ENGINES)
    print(f"{report['swift']}, {report['platform']}, {report['cpus']} CPUs\n")
    print("| | default engine | `IsolatedEngine` |\n| --- | --- | --- |")
    for configuration in ["debug", "release"]:
        print(f"| Clean {configuration} build | {default[configuration]['buildSeconds']} s "
              f"| {isolated[configuration]['buildSeconds']} s |")
        print(f"| Stripped {configuration} executable | {default[configuration]['strippedBytes'] / 2**20:.2f} MiB "
              f"| {isolated[configuration]['strippedBytes'] / 2**20:.2f} MiB |")
    print(f"| Peak memory of the benchmarks | {default['peakMemoryBytes'] / 2**20:.1f} MiB "
          f"| {isolated['peakMemoryBytes'] / 2**20:.1f} MiB |")
    for name, times in default["milliseconds"].items():
        cells = [f"{statistics.median(t):.1f} ms ({min(t):.1f}–{max(t):.1f})"
                 for t in (times, isolated["milliseconds"][name])]
        print(f"| {name} | {cells[0]} | {cells[1]} |")


if __name__ == "__main__":
    main()
