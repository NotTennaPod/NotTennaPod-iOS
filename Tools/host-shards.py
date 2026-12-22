#!/usr/bin/env python3
"""Build once, then run the Swift suites in several processes, the longest first by each test's time in the last runs.

Each process is the runner `swift test` itself starts, called directly: SwiftPM allows one `swift test` a build folder.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import math
import os
from pathlib import Path
import queue
import re
import shlex
import signal
import subprocess
import sys
import tempfile
import time

# Suites that measure real time. Each runs alone, after the others, and only when it is asked for by --quiet.
QUIET = ("HeardPlaybackRateTests", "NativePresentationLoadingTests", "PCMPresentationLoadingTests", "PCMRealTimeStarvationTests",
         "SyncLoadStarvationTests")
# Suites that wait for a real player or for shortened network limits. They start last, when the busiest work is done.
LAST = ("AVPlayer", "Authenticated", "HLS", "LocalPlaybackAsset", "MediaStreaming", "NativeSampleBuffer", "NativeStreaming", "PCM",
        "PlaybackRequest", "PlaybackRetry", "PlaybackVideo", "PlaybackVolume", "Prefixed", "Progressive", "ProxyStreaming", "Streamed",
        "Streaming", "UnknownDuration")
SWIFT = ["xcrun", "swift"]
WORK = Path(".work")


def groups_for(suites, times, workers):
    """Groups of tests ({suite: tests}) about a third of a worker's time each, longest first and LAST after the others, in
    groups of half that, so the workers end together. Suites stay whole, except those longer than a group."""
    def estimate(suite, test):
        # Before a run has recorded a test's time, the ones against the real server count as long.
        return times.get(f"{suite}/{test}", 1 if suite.startswith("Server") else 0.1)

    total = sum(estimate(suite, test) for suite, tests in suites.items() for test in tests)
    share = min(30, total / (workers * 3))
    pieces = []
    for suite, tests in suites.items():
        cost = sum(estimate(suite, test) for test in tests)
        limit = share / 2 if suite.startswith(LAST) else share
        parts = [[0, []] for _ in range(max(1, min(len(tests), math.ceil(cost / limit))))]
        for test in sorted(tests, key=lambda test: -estimate(suite, test)):
            part = min(parts, key=lambda part: part[0])
            part[0] += estimate(suite, test)
            part[1].append(test)
        pieces += [(not suite.startswith(LAST), seconds, suite, chosen) for seconds, chosen in parts]
    # A process starts in about a second, so short suites share one; the pattern that selects them has a length limit.
    group, load = {}, 0
    for early, seconds, suite, chosen in sorted(pieces, reverse=True):
        if suite in group or group and not early and not next(iter(group)).startswith(LAST):
            yield group
            group, load = {}, 0
        group[suite] = chosen
        load += seconds
        if load >= (share if early else share / 2) or len(group) >= 60:
            yield group
            group, load = {}, 0
    if group:
        yield group


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--shards", type=int, required=True)
    parser.add_argument("--quiet", action="store_true", help="the suites that measure real time, one after another")
    parser.add_argument("--filter", type=re.compile, action="append", default=[])
    parser.add_argument("--skip", type=re.compile, action="append", default=[])
    parser.add_argument("--build-path", type=Path, default=WORK / "host-build")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--no-parallel", action="store_true")
    args, passed = parser.parse_known_args()
    if args.shards < 1:
        parser.error("--shards needs a positive worker count")
    started = time.monotonic()
    build = args.build_path
    common = ["--package-path", ".", *passed]
    # SwiftPM's test command enables @testable imports in Release. Its list operation
    # builds the same test bundle the workers use and discovers the tests in one step.
    listing = subprocess.run([*SWIFT, "test", "list", *(["--skip-build"] if args.skip_build else []),
                              "--build-path", str(build), *common], stdout=subprocess.PIPE, text=True)
    if listing.returncode:
        return listing.returncode
    workers = min(args.shards, os.cpu_count() or 1)  # the tests wait more than they compute
    suites, sizes = {}, {}
    for test in listing.stdout.splitlines():
        if not test.strip():
            continue
        name, slash, method = test.strip().partition("/")
        if not slash or not name.startswith("NotTennaPodCoreTests."):
            sys.exit(f"host-shards: unknown test identifier: {test}")
        suite = name.split(".", 1)[1]
        sizes[suite] = sizes.get(suite, 0) + 1
        if (suite in QUIET) != args.quiet or args.filter and not any(f.search(test) for f in args.filter):
            continue
        if not any(f.search(test) for f in args.skip):
            suites.setdefault(suite, []).append(method)
    if not suites:
        parser.error("the selection matches no test")

    def selection(group):
        # Do not expand a method selection to its entire suite on a retry.
        patterns = []
        for suite, tests in group.items():
            pattern = re.escape(suite) + "/"
            if len(tests) != sizes[suite]:
                # The runner can append a source location to the listed method signature.
                pattern += "(" + "|".join(map(re.escape, tests)) + ")"
            patterns.append(pattern)
        return r"^NotTennaPodCoreTests\.(" + "|".join(patterns) + ")"

    times_path = WORK / "host-times.json"
    times = json.loads(times_path.read_text()) if times_path.exists() else {}
    groups = [{suite: tests} for suite, tests in suites.items()] if args.quiet else list(groups_for(suites, times, workers))
    workers = 1 if args.quiet else min(workers, len(groups))
    folder = WORK / "host-shards"
    folder.mkdir(parents=True, exist_ok=True)
    run = Path(tempfile.mkdtemp(prefix=time.strftime("%Y%m%dT%H%M%SZ-", time.gmtime()), dir=folder))
    print(f"host-shards: {len(groups)} groups on {workers} workers, logs in {run}", flush=True)
    work = queue.Queue()
    for number, group in enumerate(groups, 1):
        work.put((number, group))

    def stop(*_):
        # Stopped at a limit, with its test processes: no other group starts.
        while not work.empty():
            work.get_nowait()
        raise SystemExit(143)

    signal.signal(signal.SIGTERM, stop)

    def path(*command):
        return subprocess.check_output(command, text=True).strip()

    toolchain = Path(path("xcrun", "--find", "swift")).parents[1]
    platform = Path(path("xcrun", "--sdk", "macosx", "--show-sdk-platform-path")) / "Developer"
    bundle = max(build.resolve().rglob("NotTennaPodCoreTests.xctest"), key=lambda found: found.stat().st_mtime)
    binary = bundle / "Contents/MacOS/NotTennaPodCoreTests"
    runner = [toolchain / "libexec/swift/pm/swiftpm-testing-helper", "--test-bundle-path", binary, binary, "--testing-library", "swift-testing"]
    environment = {**os.environ, "DYLD_LIBRARY_PATH": f"{bundle.parent}:{platform}/usr/lib",
                   "DYLD_FRAMEWORK_PATH": f"{platform}/Library/Frameworks:{platform}/Library/PrivateFrameworks"}

    def run_group(number, group):
        log = run / f"group-{number:03d}.log"
        command = [*map(str, runner), "--no-parallel", "--filter", selection(group)]
        with log.open("w") as out:
            print("$", shlex.join(command), file=out, flush=True)
            code = subprocess.call(command, stdout=out, stderr=subprocess.STDOUT, env=environment)
        text = re.sub(r"\x1b\[[0-9;]*m", "", log.read_text(errors="replace"))
        ran = re.findall(r"Test run with (\d+) tests? in \d+ suites? (passed|failed)", text)
        count = int(ran[-1][0]) if ran else 0
        expected = sum(map(len, group.values()))
        failed = code != 0 or count != expected or ran[-1][1] != "passed"
        if failed:
            print(f"FAILED {log} (exit {code}, {count}/{expected} tests)", flush=True)
            for line in re.findall(r"^✘ Test (?!run|case).*", text, re.M)[:20]:
                print("  " + line[:400], flush=True)

        took = re.findall(r"^[✔✘] Test (\w+\(.*?\)) (?:with \d+ test cases? )?(?:passed|failed) after ([\d.]+) seconds", text, re.M)
        durations = [(f"{suite}/{test}", float(seconds)) for test, seconds in took for suite in group if test in group[suite]]
        return count, failed, durations

    def worker(_):
        done = []
        while True:
            try:
                number, group = work.get_nowait()
            except queue.Empty:
                return done
            done.append(run_group(number, group))

    results = []
    with ThreadPoolExecutor(workers) as pool:
        for completed in pool.map(worker, range(workers)):
            results.extend(completed)

    for _, _, durations in results:
        times.update(durations)
    times_path.write_text(json.dumps(times, sort_keys=True) + "\n")
    bad = any(failed for _, failed, _ in results)
    count = sum(n for n, _, _ in results)
    tests = [(float(seconds), name) for log in run.glob("*.log") for name, seconds in
             re.findall(r'^[✔✘] Test (?!run|case)"?(.+?)"? (?:with \d+ test cases? )?(?:passed|failed) after ([\d.]+) seconds', log.read_text(errors="replace"), re.M)]
    for seconds, name in sorted(tests, reverse=True)[:10]:
        print(f"  {seconds:6.1f} s  {name}")
    print(f"Test run with {count} tests in {len(suites)} suites {'failed' if bad else 'passed'} "
          f"after {time.monotonic() - started:.3f} seconds.")
    return int(bad)


if __name__ == "__main__":
    sys.exit(main())
