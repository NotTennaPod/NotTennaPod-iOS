#!/usr/bin/env python3
"""Build once, then run whole Swift suites on private clones of the build tree.

SwiftPM locks each build path. Each worker keeps its clone for the run and takes
the longest remaining group first. Timing suites run alone after all workers finish.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import queue
import re
import shlex
import subprocess
import sys
import tempfile
import time

from check_selection import QUIET_ROWS

QUIET = tuple(suite for row in QUIET_ROWS.values() for suite in row)
# The oracle reads every visible row inside the transaction. Leave it off where
# the work meter counts those same reads, including two methods of a mixed suite.
ORACLE_SKIP = re.compile(
    r"\.(ServerChangeSetBudgetTests|ServerDirectUnitCostTests|ServerSaveWorkTests)/"
    r"|ServerBoundedCutoverTests/(aStagedCatalogsTransactionsDoNotGrowWithTheCatalog|aCatalogRevealIsFlatInTheExistingLibrary)"
)
SWIFT = ["xcrun", "swift"]
WORK = Path(".work")


def groups_for(suites, times, workers):
    # On the first run, start the long media, library and server suites early.
    # Actual suite times from this checkout replace these rough estimates.
    def estimate(name):
        # Ordinary timings underestimate a 100k library. Give each scale suite its own worker job.
        if os.environ.get("NTP_SCALE"):
            return 30
        if name in times:
            return times[name]
        if name.startswith(("ServerExchange", "ServerRecovery", "ServerChangeSet", "ServerPlayback",
                            "ServerStaged", "LibraryScreen", "HLSRoute", "NativeMP3Playback", "PCMRemoteRouting")):
            return 30
        return max(0.5, len(suites[name]) * 0.25)

    ordered = sorted((s for s in suites if s not in QUIET), key=estimate, reverse=True)
    # Amortize SwiftPM startup over short suites without leaving small selections on one worker.
    share = min(30, sum(map(estimate, ordered)) / (workers * 3))
    pending, load = [], 0
    for suite in ordered:
        pending.append(suite)
        load += estimate(suite)
        if load >= share or len(pending) >= 60:
            yield pending
            pending, load = [], 0
    if pending:
        yield pending


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--shards", type=int)
    mode.add_argument("--build-only", action="store_true")
    mode.add_argument("--quiet-filter", choices=["all", *QUIET_ROWS])
    parser.add_argument("--oracle-for", type=re.compile)
    parser.add_argument("--filter", type=re.compile, action="append", default=[])
    parser.add_argument("--skip", type=re.compile, action="append", default=[])
    parser.add_argument("--build-path", type=Path, default=WORK / "host-build")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--no-parallel", action="store_true")
    args, passed = parser.parse_known_args()
    if args.quiet_filter:
        names = QUIET if args.quiet_filter == "all" else QUIET_ROWS[args.quiet_filter]
        print(r"\.(" + "|".join(names) + ")/")
        return 0
    if args.build_only and args.skip_build:
        parser.error("--build-only cannot skip the build")
    if args.shards is not None and args.shards < 1:
        parser.error("--shards needs a positive worker count")
    started = time.monotonic()
    build = args.build_path
    common = ["--package-path", ".", "-Xswiftc", "-DNTP_TEST_SEAMS", *passed]
    # SwiftPM's test command enables @testable imports in Release. Its list operation
    # builds the same test bundle the workers use and discovers the tests in one step.
    listing = subprocess.run([*SWIFT, "test", "list", *(["--skip-build"] if args.skip_build else []),
                              "--build-path", str(build), *common], stdout=subprocess.PIPE, text=True)
    if listing.returncode or args.build_only:
        return listing.returncode
    workers = min(args.shards, max(1, (os.cpu_count() or 2) // 2))
    suites, sizes = {}, {}
    for test in listing.stdout.splitlines():
        if not test.strip():
            continue
        name, slash, method = test.strip().partition("/")
        if not slash or not name.startswith("NotTennaPodCoreTests."):
            sys.exit(f"host-shards: unknown test identifier: {test}")
        suite = name.split(".", 1)[1]
        sizes[suite] = sizes.get(suite, 0) + 1
        if args.filter and not any(f.search(test) for f in args.filter):
            continue
        if not any(f.search(test) for f in args.skip):
            suites.setdefault(suite, []).append(method)
    if not suites:
        parser.error("the selection matches no test")

    def partition(names):
        # Split only the methods needing a different process environment.
        parts = {}
        for suite in names:
            for method in suites[suite]:
                test = f"NotTennaPodCoreTests.{suite}/{method}"
                oracle = bool(args.oracle_for and args.oracle_for.search(test) and not ORACLE_SKIP.search(test))
                parts.setdefault(oracle, {}).setdefault(suite, []).append(method)
        return parts.items()

    def selection(group):
        # Do not expand a method selection to its entire suite on a retry.
        patterns = []
        for suite in group:
            pattern = re.escape(suite) + "/"
            if len(group[suite]) != sizes[suite]:
                # The runner can append a source location to the listed method signature.
                pattern += "(" + "|".join(map(re.escape, group[suite])) + ")"
            patterns.append(pattern)
        return r"^NotTennaPodCoreTests\.(" + "|".join(patterns) + ")"

    times_path = WORK / "host-times.json"
    times = json.loads(times_path.read_text()) if times_path.exists() else {}
    groups = [part for names in groups_for(suites, times, workers) for part in partition(names)]
    workers = min(workers, len(groups))
    folder = WORK / "host-shards"
    folder.mkdir(parents=True, exist_ok=True)
    run = Path(tempfile.mkdtemp(prefix=time.strftime("%Y%m%dT%H%M%SZ-", time.gmtime()), dir=folder))
    print(f"host-shards: {len(groups)} groups on {workers} workers, logs in {run}", flush=True)
    # Nested validation tools must inherit the checkout lock around this entire run.
    lock = os.environ.get("NTP_VALIDATION_LOCK_FD")
    work = queue.Queue()
    for number, group in enumerate(groups, 1):
        work.put((number, group))

    def run_group(number, part, clone):
        oracle, group = part
        env = os.environ.copy()
        if args.oracle_for:
            env.pop("NTP_CHANGE_ORACLE", None)
        if oracle:
            env["NTP_CHANGE_ORACLE"] = "1"
        log = run / f"group-{number:03d}.log"
        pattern = selection(group)
        command = [*SWIFT, "test", "--skip-build", "--build-path", str(clone), *common, "--no-parallel", "--filter", pattern]
        with log.open("w") as out:
            print("$", "NTP_CHANGE_ORACLE=1" if oracle else "", shlex.join(command), file=out, flush=True)
            code = subprocess.call(command, env=env, stdout=out, stderr=subprocess.STDOUT, pass_fds=(int(lock),) if lock else ())
        text = re.sub(r"\x1b\[[0-9;]*m", "", log.read_text(errors="replace"))
        ran = re.findall(r"Test run with (\d+) tests? in \d+ suites? (passed|failed)", text)
        count = int(ran[-1][0]) if ran else 0
        expected = sum(map(len, group.values()))
        failed = code != 0 or count != expected or ran[-1][1] != "passed"
        if failed:
            print(f"host-shards: {log} FAILED (exit {code}, {count}/{expected} tests)", flush=True)

        durations = re.findall(r'Suite "?([^"\n]+?)"? (?:passed|failed) after ([\d.]+) seconds', text)
        return count, failed, durations

    def worker(index):
        results = []
        with tempfile.TemporaryDirectory(dir=build.parent, prefix="shard-") as folder:
            clone = Path(folder)
            # --skip-build needs the package state and built products. Cloning thousands
            # of compiler intermediates and index records costs more than a small test run.
            entries = [p for p in build.iterdir() if p.name not in (".lock", "out")]
            subprocess.run(["cp", "-c", "-R", *entries, clone], check=True)
            if (build / "out/Products").exists():
                (clone / "out").mkdir()
                subprocess.run(["cp", "-c", "-R", build / "out/Products", clone / "out"], check=True)
            while True:
                try:
                    number, group = work.get_nowait()
                except queue.Empty:
                    return results
                results.append(run_group(number, group, clone))

    results = []
    if workers:
        with ThreadPoolExecutor(workers) as pool:
            for completed in pool.map(worker, range(workers)):
                results.extend(completed)
    for suite in QUIET:
        if suite in suites:
            for part in partition([suite]):
                results.append(run_group(len(results) + 1, part, build))

    for _, _, durations in results:
        for name, seconds in durations:
            if not os.environ.get("NTP_SCALE") and name in suites and len(suites[name]) == sizes[name]:
                times[name] = float(seconds)
    times_path.write_text(json.dumps(times, sort_keys=True) + "\n")
    bad = any(failed for _, failed, _ in results)
    count = sum(n for n, _, _ in results)
    print(f"Test run with {count} tests in {len(suites)} suites {'failed' if bad else 'passed'} "
          f"after {time.monotonic() - started:.3f} seconds.")
    return int(bad)


if __name__ == "__main__":
    sys.exit(main())
