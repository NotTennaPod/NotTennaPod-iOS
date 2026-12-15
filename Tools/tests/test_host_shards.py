"""Drive the host runner with a stand-in SwiftPM. Check the selection each process actually receives."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]

SWIFT = r'''#!/usr/bin/env python3
from pathlib import Path
import os, re, sys
args = sys.argv[1:]
build = Path(args[args.index("--build-path") + 1])
tests = ["NotTennaPodCoreTests." + s for s in (
                                              "ServerBoundedCutoverTests/aCatalogRevealIsFlatInTheExistingLibrary()",
                                              "ServerBoundedCutoverTests/other()", "ServerSaveWorkTests/save()","One/a()", "One/b()", "Two/c()", "Three/d(x:)",
                                              "PCMRealTimeStarvationTests/e()", "ParityLatencyTests/f()",
                                              "HeardPlaybackRateTests/g()", "NativePresentationLoadingTests/h()",
                                              "PCMPresentationLoadingTests/i()", "HostileFeedCorpusTests/j()")]
if "list" in args and "--skip-build" not in args:
    build.mkdir(exist_ok=True)
    (build / "tests").touch()
    with open("builds", "a") as log:
        print("built", file=log)
if "list" in args:
    print(*tests, sep="\n")
else:
    assert "--no-parallel" in args and "--skip-build" in args and (build / "tests").exists()
    filters = [args[i+1] for i,a in enumerate(args) if a == "--filter"]
    matched = [s.split(".", 1)[1] for s in tests if any(re.search(f, s + "/Suite.swift:10:2") for f in filters)]
    with open("ran", "a") as log:
        print(*matched, file=log)
    if "CHECK_ORACLE" in os.environ:
        for test in matched:
            assert ("NTP_CHANGE_ORACLE" in os.environ) == (test == "ServerBoundedCutoverTests/other()"), test
    count = len(matched) - int("DROP" in os.environ and "One/a()" in matched)
    print(f"Test run with {count} tests in 1 suite passed after 1.0 seconds.")
'''


class HostShards(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        (self.root / "Tools").mkdir()
        (self.root / ".work").mkdir()
        shutil.copy(ROOT / "Tools/host-shards.py", self.root / "Tools")
        shutil.copy(ROOT / "Tools/check_selection.py", self.root / "Tools")
        stub = self.root / "xcrun"
        stub.write_text(SWIFT)
        stub.chmod(0o755)

    def invoke(self, *args, **env):
        return subprocess.run(["python3", "Tools/host-shards.py", "--shards", "3", *args], cwd=self.root,
                              env={**os.environ, "PATH": str(self.root) + ":" + os.environ["PATH"], **env},
                              capture_output=True, text=True, timeout=15)

    def test_release_shard_can_import_internals(self):
        # Exercise SwiftPM itself. The scale suites import the optimized module with @testable.
        (self.root / "Package.swift").write_text("""// swift-tools-version: 6.4
import PackageDescription
let package = Package(name: "NotTennaPodCore", platforms: [.macOS("27.0")], targets: [
    .target(name: "NotTennaPodCore"),
    .testTarget(name: "NotTennaPodCoreTests", dependencies: ["NotTennaPodCore"])
])
""")
        for folder, source in (("Sources/NotTennaPodCore", "func value() -> Int { 1 }"),
                               ("Tests/NotTennaPodCoreTests", """import Testing
@testable import NotTennaPodCore
struct ScaleTests {
    @Test func reads() { #expect(value() == 1) }
}
""")):
            (self.root / folder).mkdir(parents=True)
            (self.root / folder / "Sample.swift").write_text(source)
        result = subprocess.run(["python3", "Tools/host-shards.py", "--shards", "1", "-c", "release",
                                 "--filter", "ScaleTests/"], cwd=self.root, capture_output=True, text=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)

    def test_one_build_whole_suites_and_quiet_last(self):
        # Even when the timing suites are the longest they must stay out of the worker queue.
        (self.root / ".work/host-times.json").write_text(
            '{"HeardPlaybackRateTests": 180, "NativePresentationLoadingTests": 100, "PCMPresentationLoadingTests": 20, "HostileFeedCorpusTests": 37}')
        result = self.invoke("--skip", "Server")
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertEqual((self.root / "builds").read_text().splitlines(), ["built"])
        groups = (self.root / "ran").read_text().splitlines()
        quiet = {"PCMRealTimeStarvationTests/e()", "ParityLatencyTests/f()", "HeardPlaybackRateTests/g()",
                 "NativePresentationLoadingTests/h()", "PCMPresentationLoadingTests/i()", "HostileFeedCorpusTests/j()"}
        self.assertEqual(set(groups[-len(quiet):]), quiet)
        self.assertCountEqual(" ".join(groups[:-len(quiet)]).split(), ["One/a()", "One/b()", "Two/c()", "Three/d(x:)"])
        self.assertTrue(any("One/a()" in line and "One/b()" in line for line in groups))

    def test_overlapping_filters_and_a_partial_skip(self):
        result = self.invoke("--filter", "One|Three", "--filter", "One/a", "--skip", "One/b")
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertCountEqual((self.root / "ran").read_text().split(), ["One/a()", "Three/d(x:)"])

    def test_each_method_runs_once_with_the_oracle_outside_work_measurements(self):
        result = self.invoke("--oracle-for", r"\.Server", "--filter", "Server|One/", CHECK_ORACLE="1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertCountEqual((self.root / "ran").read_text().split(), [
            "ServerBoundedCutoverTests/aCatalogRevealIsFlatInTheExistingLibrary()",
            "ServerBoundedCutoverTests/other()", "ServerSaveWorkTests/save()", "One/a()", "One/b()"])

    def test_empty_and_incomplete_runs_fail(self):
        self.assertNotEqual(self.invoke("--filter", "Missing").returncode, 0)
        self.assertNotEqual(self.invoke("--filter", "One", DROP="1").returncode, 0)
