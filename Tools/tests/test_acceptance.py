"""Tools/acceptance.sh's refusals, on a stand-in checkout whose test commands are stubs: nothing is built and no
Simulator starts. Run with `python3 -m unittest discover -s Tools/tests`."""

import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Tools/acceptance.sh"

# The selections a stand-in docs/TESTING.md defines, as the real page's shell blocks do.
SELECTIONS = {
    "medium_journeys": "(AJourneyTests BJourneyTests)",
    "quiet": "$(python3 Tools/host-shards.py --quiet-filter all)",
    "sync_server": "'\\.Server'",
    "engine_only": "(EngineTests)",
    "media": "(MediaTests)",
    "network": "(NetworkTests)",
    "foundation": "(FoundationTests)",
    "device": "(DeviceTests)",
    "ios_boundary_host": "(MediaTests DeviceTests)",
}
JOURNEYS = [f"{letter}JourneyTests" for letter in "ABCDEFGH"]

STUB_HOST = """#!/bin/zsh
print -r -- "test-host $* NTP_SEEDS=${NTP_SEEDS-unset} NTP_CHANGESET_SEEDS=${NTP_CHANGESET_SEEDS-unset}" >> .work/stub-calls
print -r -- "test-host NTP_SEEDS=${NTP_SEEDS-unset} NTP_CHANGESET_SEEDS=${NTP_CHANGESET_SEEDS-unset}"
if [[ " $* " == *" --build-only "* ]]; then exit ${BUILD_EXIT:-0}; fi
if [[ ${FAIL_GROUP:-} == 1 && " $* " == *" --shards "* ]]; then
  exit 1
fi
print -r -- "${STUB_OUTPUT-✔ Test run with 1 tests in 1 suite passed after 0.1 seconds.}"
"""
STUB_XCODEBUILD = """#!/bin/zsh
print -r -- "xcodebuild $* TEST_RUNNER_NTP_SEEDS=${TEST_RUNNER_NTP_SEEDS-unset} TEST_RUNNER_NTP_FIXTURE_RUN=${TEST_RUNNER_NTP_FIXTURE_RUN-unset}" >> .work/stub-calls
if [[ $1 == build-for-testing ]]; then exit 0; fi
if [[ ${TEST_RUNNER_NTP_FIXTURE_LANE:-} == 2 && ${STUB_EMPTY_LANE:-} == 2 ]]; then
  print "Executed 0 tests"
  exit 0
fi
print -r -- "xcodebuild TEST_RUNNER_NTP_SEEDS=${TEST_RUNNER_NTP_SEEDS-unset}"
print -r -- "${STUB_OUTPUT-	 Executed 1 test, with 0 failures (0 unexpected) in 0.1 (0.1) seconds}"
# Xcode may print build and result details after the last suite.
for n in {1..24}; do print "result detail $n"; done
"""
STUB_CANDIDATE = """#!/bin/zsh
print -r -- "candidate $*" >> .work/stub-calls
exit 1
"""


class AcceptanceRefusals(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="acceptance-test-"))
        self.addCleanup(shutil.rmtree, self.root)
        (self.root / "Tools").mkdir()
        shutil.copy2(SCRIPT, self.root / "Tools/acceptance.sh")
        if (ROOT / "Tools/simulator-failures.py").exists():
            shutil.copy2(ROOT / "Tools/simulator-failures.py", self.root / "Tools")
        for name in ("test-simulators.sh", "journey-lanes.py", "host-shards.py", "check_selection.py"):
            shutil.copy2(ROOT / "Tools" / name, self.root / "Tools")
        (self.root / ".work/sim-build").mkdir(parents=True)
        for name, body in (("test-host.sh", STUB_HOST), ("ntp-server.sh", STUB_CANDIDATE),
                           ("test-fixtures.sh", "#!/bin/zsh\nexit 0\n")):
            self.stub(self.root / "Tools" / name, body)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.stub(self.bin / "xcodebuild", STUB_XCODEBUILD)
        (self.root / "AppUITests").mkdir()
        for journey in JOURNEYS:
            self.write(f"AppUITests/{journey}.swift",
                       f"import XCTest\n\nfinal class {journey}: XCTestCase {{\n    func testOne() {{}}\n}}\n")
        self.selections = dict(SELECTIONS)
        self.batches = [[journey] for journey in JOURNEYS]
        self.write_docs()
        (self.root / ".gitignore").write_text(".work/\n")
        # An inherited GIT_DIR, GIT_WORK_TREE or GIT_INDEX_FILE would point these commands at another repository:
        # run them on the stand-in alone.
        git = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        git["GIT_CEILING_DIRECTORIES"] = str(self.root.parent)
        subprocess.run(["git", "init", "-q"], cwd=self.root, env=git, check=True)
        top = subprocess.run(["git", "rev-parse", "--show-toplevel"], cwd=self.root, env=git, check=True,
                             capture_output=True, text=True).stdout.strip()
        self.assertEqual(Path(top).resolve(), self.root.resolve())
        for command in (["add", "-A"], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "stand-in"]):
            subprocess.run(["git", *command], cwd=self.root, env=git, check=True)

    def stub(self, path, body):
        path.write_text(body)
        path.chmod(0o755)

    def write(self, relative, text):
        (self.root / relative).write_text(text)

    def write_docs(self):
        lines = [f"{name}={value}" for name, value in self.selections.items()]
        self.write("Tools/journey-seconds.txt", "".join(f"{name} 5\n" for group in self.batches for name in group))
        (self.root / "docs").mkdir(exist_ok=True)
        self.write("docs/TESTING.md", "# Testing\n\n```sh\n" + "\n".join(lines) + "\n```\n")

    def run_script(self, *args, env=None):
        environment = {k: v for k, v in os.environ.items() if not k.startswith(("NTP_", "TEST_RUNNER_", "GIT_"))}
        environment["PATH"] = f"{self.bin}:{environment['PATH']}"
        environment.update(env or {})
        return subprocess.run(["zsh", "Tools/acceptance.sh", *args], cwd=self.root, env=environment,
                              capture_output=True, text=True, timeout=60)

    def calls(self):
        path = self.root / ".work/stub-calls"
        return path.read_text().splitlines() if path.exists() else []

    def summary(self, run):
        return (self.root / f".work/acceptance/{run}/summary.md").read_text()

    def assertRefused(self, result, message):
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn(message, result.stderr)

    def test_release_includes_witnesses_and_a_change_keeps_short_seeds(self):
        for phase, mode in (("release", "release"), ("change", "short")):
            result = self.run_script(phase, "--only", "host", "--run", phase, env={"NTP_SEEDS": "short"})
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"NTP_SEEDS={mode}", self.calls()[-1])

    def test_the_repositorys_own_selections_are_accepted(self):
        for phase in ("medium", "full", "A"):
            with self.subTest(phase=phase):
                result = subprocess.run(["zsh", "Tools/acceptance.sh", phase, "--list"], cwd=ROOT,
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(result.stdout.strip())

    def test_only_refuses_an_empty_unknown_or_mixed_list_before_preparing_anything(self):
        for listed, message in (("", "--only names no row"), (",", "--only names no row"),
                                ("not-a-row", "--only names not-a-row, which is no row of full"),
                                ("host,not-a-row", "--only names not-a-row, which is no row of full")):
            with self.subTest(listed=listed):
                self.assertRefused(self.run_script("full", "--only", listed, "--run", "refused"), message)
                self.assertFalse((self.root / ".work/acceptance/refused").exists())
                self.assertEqual(self.calls(), [])
        # A row of another phase is unknown here.
        self.assertRefused(self.run_script("medium", "--only", "scale-1"), "which is no row of medium")

    def test_merge_and_release_selections(self):
        self.assertEqual(self.run_script("short", "--list").returncode, 2)
        def names(*args):
            result = self.run_script(*args, "--list")
            self.assertEqual(result.returncode, 0, result.stderr)
            return [line.split(":")[0] for line in result.stdout.splitlines()]
        self.assertEqual(names("A"), ["candidate", "hub", "witness"])
        merge = names("medium")
        self.assertIn("release", merge)
        self.assertNotIn("iphone-host", merge)
        self.assertNotIn("audio", merge)
        extended = names("medium", "--layout", "--playback")
        for row in ("iphone-host", "ipad-views", "duo-views", "audio"):
            self.assertIn(row, extended)
        release = names("full")
        self.assertEqual(release.count("host"), 1)
        self.assertLess(release.index("candidate"), release.index("host"))
        self.assertNotIn("change-oracle", release)
        self.assertIn("scale-screens", release)
        self.assertLess(release.index("scale-3"), release.index("views"))
        self.assertLess(release.index("journeys"), release.index("witness"))
        self.assertIn("scale-long", release)

    def runner(self):
        runner = self.bin / "runner.py"
        self.stub(runner, """import os, sys
if os.environ.get("RUNNING"):
    sys.exit("nested runner")
os.environ["RUNNING"] = "1"
cut = sys.argv.index("--")
with open(".work/locks", "a") as log:
    print(*sys.argv[1:cut], file=log)
os.execvp(sys.argv[cut+1], sys.argv[cut+1:])
""")
        return str(runner)

    def test_hub_fixtures_and_host_do_not_compete_for_the_checkout(self):
        # Model a launcher with a bounded wait. A second row arriving while
        # the first has the checkout would consume its budget waiting for it.
        runner = self.bin / "checkout.py"
        self.stub(runner, """import os, socket
with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as lease:
    try:
        lease.bind(".work/lease")
    except OSError:
        lease.sendto(b"waiting", ".work/lease")
        raise
    lease.settimeout(0.5)
    try:
        lease.recv(1)
        raise RuntimeError("competing for checkout")
    except TimeoutError:
        pass
    os.unlink(".work/lease")
print("Executed 1 test")
""")
        result = self.run_script("release", "--only", "hub,host", "--run", "shared",
                                 env={"NTP_RUNNER": str(runner)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for row in ("hub", "host"):
            self.assertTrue((self.root / f".work/acceptance/shared/{row}.log").exists())

    def test_playback_timing_leaves_the_shards_and_runs_alone_in_both_checks(self):
        for phase in ("medium", "full"):
            with self.subTest(phase=phase):
                result = self.run_script(phase, "--run", phase, "--only", "host,playback",
                                         env={"NTP_RUNNER": self.runner()})
                self.assertEqual(result.returncode, 0, result.stderr)
                host, _, playback = self.calls()[-3:]
                skip = host.split("--skip ")[1].split()[0]
                selected = playback.split("--filter ")[1].split()[0]
                for suite in ("HeardPlaybackRate", "NativePresentationLoading", "PCMPresentationLoading",
                              "AVPlayerPlaybackEngine", "NativeStreamingRelay", "AuthenticatedPlayback",
                              "NativeSampleBufferTransport", "PlaybackVideoPresentation"):
                    test = f"NotTennaPodCoreTests.{suite}Tests/example()"
                    self.assertRegex(test, skip)
                    self.assertRegex(test, selected)
                self.assertNotRegex("NotTennaPodCoreTests.PCMRealTimeStarvationTests/example()", selected)
                lock = (self.root / ".work/locks").read_text().splitlines()[-1]
                self.assertIn("--quiet", lock)

    def test_quiet_rows_share_a_build_outside_the_test_limits(self):
        result = self.run_script("full", "--run", "timed", "--only", "playback,audio,parser,starvation",
                                 env={"NTP_RUNNER": self.runner()})
        self.assertEqual(result.returncode, 0, result.stderr)
        build, *tests = self.calls()
        self.assertIn("--build-only", build)
        self.assertEqual(len(tests), 4)
        for call in tests:
            self.assertIn("--skip-build", call)
        budget, *quiet = (self.root / ".work/locks").read_text().splitlines()
        self.assertNotIn("--quiet", budget)
        self.assertEqual(len(quiet), len(tests))
        for row in quiet:
            self.assertIn("--quiet", row)

    def test_failed_quiet_build_never_runs_a_stale_bundle(self):
        result = self.run_script("full", "--only", "audio,parser", "--run", "stale", env={"BUILD_EXIT": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(self.calls()), 1)
        self.assertIn("--build-only", self.calls()[0])

    def test_hostile_feeds_run_only_in_a_quiet_window_in_both_checks(self):
        for phase in ("medium", "full"):
            with self.subTest(phase=phase):
                result = self.run_script(phase, "--run", phase, "--only", "host,corpus",
                                         env={"NTP_RUNNER": self.runner()})
                self.assertEqual(result.returncode, 0, result.stderr)
                host, _, corpus = self.calls()[-3:]
                case = "NotTennaPodCoreTests.HostileFeedCorpusTests/hugeFeedsParseInSeconds()"
                self.assertRegex(case, host.split("--skip ")[1].split()[0])
                self.assertRegex(case, corpus.split("--filter ")[1].split()[0])
                self.assertIn("--quiet", (self.root / ".work/locks").read_text().splitlines()[-1])

    def test_release_rows_share_the_runner_and_reserve_quiet_windows(self):
        runner = self.runner()
        rows = "host,scale-screens,scale-optimized,scale-3,iphone-host,release,journeys,audio,parser,starvation"
        result = self.run_script("full", "--run", "trial", "--only", rows, env={"NTP_RUNNER": str(runner)})
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        locks = {line.split()[0]: line.split()[1:] for line in (self.root / ".work/locks").read_text().splitlines()}
        self.assertEqual(len(locks), len(rows.split(",")) + 1)  # Includes the quiet build.
        devices = [args for args in locks.values() if "--sim" in args]
        self.assertEqual(len(devices), 2)
        self.assertEqual(sorted(args.count("--sim") for args in devices), [1, 4])
        self.assertEqual(sum("--journeys" in args for args in devices), 1)
        for row in ("audio", "parser", "starvation"):
            self.assertIn("--quiet", locks["trial-" + row])
        for row in ("host", "scale-3"):
            self.assertIn("--cpu", locks["trial-" + row])
        calls = self.calls()
        self.assertEqual(sum("test-without-building" in call for call in calls), 5)
        host = next(c for c in calls if "--oracle-for" in c)
        self.assertIn("--skip", host)
        optimized = [c for c in calls if "-c release" in c]
        self.assertEqual(len(optimized), 1)
        self.assertIn("LibraryMemoryBudgetTests", optimized[0])
        self.assertIn("DerivedScaleTests", optimized[0])
        self.assertNotIn("ServerChangeSetScaleTests", optimized[0])
        self.assertIn("PCMRealTimeStarvationTests", calls[-3])
        self.assertIn("ParityLatencyTests", calls[-2])
        self.assertIn("SyncLoadStarvationTests", calls[-1])
        for call in calls:
            if call.startswith("xcodebuild test-without-building "):
                self.assertIn("-maximum-test-execution-time-allowance 900", call)
                self.assertIn("-test-timeouts-enabled YES", call)

        # A smaller allocation needs more wall time for the same tests.
        result = self.run_script("full", "--run", "single", "--only", "host",
                                 env={"NTP_RUNNER": str(runner), "NTP_SHARDS": "1"})
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        single = (self.root / ".work/locks").read_text().splitlines()[-1].split()
        def value(args, flag):
            return int(args[args.index(flag) + 1])

        self.assertEqual(value(single, "--cpu"), 1)
        if value(locks["trial-host"], "--cpu") > 1:
            self.assertGreater(value(single, "--limit"), value(locks["trial-host"], "--limit"))

    def test_a_failed_group_stands_and_a_method_can_run_alone(self):
        result = self.run_script("release", "--only", "host", "--run", "failure", env={"FAIL_GROUP": "1"})
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(self.calls()), 1)
        self.assertIn("FAILED", self.summary("failure"))
        result = self.run_script("release", "--only", "ServerDiscoveryTests/record", "--seed", "123")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.calls()), 2)
        self.assertIn(r"--filter \.ServerDiscoveryTests/record\(", self.calls()[-1])
        self.assertIn("--oracle-for", self.calls()[-1])

    def test_method_rerun_uses_the_original_runner(self):
        result = self.run_script("release", "--only", "AJourneyTests/testOne", "--run", "single")
        self.assertEqual(result.returncode, 0, result.stderr)
        _, journey = self.calls()
        self.assertIn("NotTennaPodUITests/AJourneyTests/testOne", journey)
        self.assertNotIn("BJourneyTests", journey)
        result = self.run_script("release", "--only", "PCMRealTimeStarvationTests/starves",
                                 "--run", "timed", env={"NTP_RUNNER": self.runner()})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(r"--filter \.PCMRealTimeStarvationTests/starves\(", self.calls()[-1])
        self.assertIn("--quiet", (self.root / ".work/locks").read_text().splitlines()[-1])

    def test_the_summary_names_no_machine_zone_or_local_path(self):
        """Summaries are copied into reports: times in UTC without a zone name, no host name, no checkout path."""
        result = self.run_script("full", "--only", "audio", "--run", "private",
                                 env={"TZ": "America/Los_Angeles"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary("private")
        self.assertIn("Started (UTC):", summary)
        host = socket.gethostname().split(".")[0]
        for leak in (host, "PST", "PDT", str(self.root), str(Path.home())):
            self.assertNotIn(leak, summary)

    def test_only_runs_the_rows_it_names(self):
        result = self.run_script("full", "--only", "audio", "--run", "only")
        self.assertEqual(result.returncode, 0, result.stderr)
        build, audio = self.calls()
        self.assertIn("--build-only", build)
        self.assertIn("PCMRealTimeStarvationTests", audio)
        summary = self.summary("only")
        self.assertIn("| host |", summary)
        self.assertIn("not selected (--only)", summary)
        self.assertRegex(summary, r"\| audio \|.*\| pass \|")
        # FULL without acceptance A's rows prepares no candidate.
        result = self.run_script("full", "--only", "host", "--run", "full-host")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(call.startswith("candidate") for call in self.calls()))

    def test_a_test_row_that_runs_no_test_fails(self):
        for row, output in (("audio", "No matching test cases were run"),
                            ("iphone-host", "\t Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds")):
            with self.subTest(row=row):
                result = self.run_script("full", "--only", row, "--run", f"none-{row}", env={"STUB_OUTPUT": output})
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("it ran no test", self.summary(f"none-{row}"))
                self.assertEqual(sum("build-for-testing" not in c and "--build-only" not in c for c in self.calls()), 1)
                (self.root / ".work/stub-calls").unlink()

    def test_full_runs_every_seed_and_size_whatever_the_environment(self):
        short = {"NTP_SEEDS": "short", "TEST_RUNNER_NTP_SEEDS": "short", "NTP_CHANGESET_SEEDS": "2"}
        result = self.run_script("full", "--only", "host,iphone-host", "--run", "full", env=short)
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls()
        host = next(c for c in calls if c.startswith("test-host "))
        views = next(c for c in calls if "test-without-building" in c)
        self.assertIn("NTP_SEEDS=unset NTP_CHANGESET_SEEDS=unset", host)
        self.assertIn("TEST_RUNNER_NTP_SEEDS=short", views)
        self.assertIn("NotTennaPodViewTests/MediaTests", views)
        self.assertNotIn("NotTennaPodViewTests/EngineTests", views)
        self.assertIn("Cleared overrides: NTP_SEEDS TEST_RUNNER_NTP_SEEDS NTP_CHANGESET_SEEDS",
                      self.summary("full"))
        # MEDIUM explicitly selects short seeds.
        (self.root / ".work/stub-calls").unlink()
        self.assertEqual(self.run_script("medium", "--only", "host", "--run", "medium-host").returncode, 0)
        self.assertEqual(self.run_script("medium", "--only", "iphone-views", "--run", "medium").returncode, 0)
        host, _, views = self.calls()
        self.assertIn("NTP_SEEDS=short", host)
        self.assertIn("TEST_RUNNER_NTP_SEEDS=short", views)

    def test_every_journey_invocation_names_a_run_of_its_own(self):
        # The scheme's pre-action and the UI test bundle admit a journey run only with its own TEST_RUNNER_NTP_FIXTURE_RUN.
        runs = []
        for attempt in ("first", "second"):
            self.assertEqual(self.run_script("medium", "--only", "journeys", "--run", f"journey-{attempt}").returncode, 0)
            _, journey = self.calls()
            runs.append(journey.rsplit("TEST_RUNNER_NTP_FIXTURE_RUN=", 1)[1])
            (self.root / ".work/stub-calls").unlink()
        for run in runs:
            self.assertRegex(run, r"^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$")
        self.assertNotEqual(runs[0], runs[1])

    def test_an_empty_lane_fails_without_repeating_its_journeys(self):
        result = self.run_script("full", "--only", "journeys", "--run", "lanes",
                                 env={"NTP_RUNNER": self.runner(), "NTP_JOURNEY_LANES": "4", "STUB_EMPTY_LANE": "2"})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FAILED", self.summary("lanes"))
        self.assertEqual(len((self.root / ".work/locks").read_text().splitlines()), 1)
        runs = [command for command in self.calls() if "test-without-building" in command]
        self.assertEqual(len(runs), 4)
        self.assertEqual(len({line.rsplit("TEST_RUNNER_NTP_FIXTURE_RUN=", 1)[1] for line in runs}), 4)
        for index in range(1, 5):
            self.assertEqual(sum(f"name=NTP iPhone {index} " in line for line in runs), 1)
        for name in JOURNEYS:
            self.assertEqual(sum(line.count(f"NotTennaPodUITests/{name}") for line in runs), 1)

    def test_a_release_runs_the_same_view_selection_on_all_three_devices(self):
        self.stub(self.bin / "xcrun", '#!/bin/zsh\nprint -r -- "$STUB_RESULTS"\n')
        devices = [{"device": {"deviceName": name}, "passedTests": 1}
                   for name in ("NTP iPhone 1", "NTP iPad", "NTP Duo")]

        def run_views(label):
            return self.run_script("full", "--only", "views", "--run", label, env={
                "STUB_OUTPUT": "Testing passed on 'NTP iPad'",
                "STUB_RESULTS": json.dumps({"devicesAndConfigurations": devices})})

        result = run_views("views")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        build, run = self.calls()
        self.assertIn("build-for-testing", build)
        self.assertIn("test-without-building", run)
        for name in ("NTP iPhone 1", "NTP iPad", "NTP Duo"):
            self.assertIn(f"-destination platform=iOS Simulator,name={name} ", run)

        devices[-1]["passedTests"] = 0
        self.assertEqual(run_views("empty-duo").returncode, 1)
        devices.pop()
        self.assertEqual(run_views("missing-duo").returncode, 1)

    def test_the_journey_selections_match_the_journey_classes_both_ways(self):
        cases = []
        def case(message, batches=None, **selections):
            cases.append((message, batches, selections))
        case("names TypoJourneyTests, which is no journey class", batches=[[j] for j in JOURNEYS[:7]] + [["HJourneyTests", "TypoJourneyTests"]])
        case("duplicate class in Tools/journey-seconds.txt", batches=[[j] for j in JOURNEYS[:7]] + [["HJourneyTests", "AJourneyTests"]])
        case("selects the journey TypoJourneyTests/testOne, but TypoJourneyTests is no journey class", medium_journeys="TypoJourneyTests/testOne")
        case("selects the journey AJourneyTests/testMissing, but AJourneyTests has no test testMissing", medium_journeys="AJourneyTests/testMissing")
        case("selects the journey TypoJourneyTests, but TypoJourneyTests is no journey class", medium_journeys="(AJourneyTests TypoJourneyTests)")
        case("docs/TESTING.md defines no medium_journeys", medium_journeys="()")
        for message, batches, selections in cases:
            with self.subTest(message=message):
                self.selections = dict(SELECTIONS, **selections)
                self.batches = batches or [[journey] for journey in JOURNEYS]
                self.write_docs()
                self.assertRefused(self.run_script("medium", "--list"), message)
        self.selections, self.batches = dict(SELECTIONS), [[journey] for journey in JOURNEYS]
        self.write_docs()
        self.assertEqual(self.run_script("medium", "--list").returncode, 0)
        # A journey class without a duration.
        self.write("AppUITests/IJourneyTests.swift", "import XCTest\n\nfinal class IJourneyTests: XCTestCase {}\n")
        self.assertRefused(self.run_script("medium", "--list"), "no duration in Tools/journey-seconds.txt for IJourneyTests")

    def test_every_journey_class_is_found_however_its_header_is_written(self):
        self.assertEqual(self.run_script("medium", "--list").returncode, 0)
        unbatched = {
            # The header across lines, an attribute before it, and a class built on another journey class.
            "NewJourneyTests": "final class NewJourneyTests:\n    XCTestCase {\n    func testNewJourney() {}\n}\n",
            "ObjcJourneyTests": "@objc final class ObjcJourneyTests: XCTestCase {\n    func testOne() {}\n}\n",
            "DerivedJourneyTests": "final class DerivedJourneyTests: AJourneyTests {\n    func testTwo() {}\n}\n",
        }
        for name, declaration in unbatched.items():
            with self.subTest(name=name):
                self.write(f"AppUITests/{name}.swift", "import XCTest\n\n" + declaration)
                self.assertRefused(self.run_script("medium", "--list"), f"no duration in Tools/journey-seconds.txt for {name}")
                (self.root / f"AppUITests/{name}.swift").unlink()
        # Text that only looks like a declaration, in comments and strings, is no class.
        self.write("AppUITests/Helpers.swift", 'import XCTest\n\n// final class CommentJourneyTests: XCTestCase {}\n'
                   'let text = "final class StringJourneyTests: XCTestCase { \\(1) }"\n'
                   'private final class Helper { func testLooksLikeOne() {} }\n')
        self.assertEqual(self.run_script("medium", "--list").returncode, 0)
        # A header it cannot read fails rather than being missed.
        self.write("AppUITests/GenericJourneyTests.swift", "import XCTest\n\nfinal class GenericJourneyTests<T>: XCTestCase {}\n")
        self.assertRefused(self.run_script("medium", "--list"), "cannot read the class header of GenericJourneyTests")

    def test_a_method_selector_names_that_classs_own_method_literally(self):
        # BJourneyTests sits beside AJourneyTests in one file, with a method AJourneyTests does not have.
        (self.root / "AppUITests/BJourneyTests.swift").unlink()
        self.write("AppUITests/AJourneyTests.swift", "import XCTest\n\nfinal class AJourneyTests: XCTestCase {\n    func testOne() {}\n}\n"
                   "final class BJourneyTests: XCTestCase {\n    func testOnlyB() {}\n}\nextension AJourneyTests {\n    func testFromExtension() {}\n}\n")
        for journey, message in (("AJourneyTests/testOnlyB", "but AJourneyTests has no test testOnlyB"),
                                 ("AJourneyTests/testOn.", "which is no class or class/method name"),
                                 ("AJourney.*/testOne", "which is no class or class/method name"),
                                 ("AJourneyTests/testOne/extra", "which is no class or class/method name")):
            with self.subTest(journey=journey):
                self.selections = dict(SELECTIONS, medium_journeys=journey)
                self.write_docs()
                self.assertRefused(self.run_script("medium", "--list"), message)
        for journey in ("AJourneyTests/testOne", "AJourneyTests/testFromExtension", "BJourneyTests/testOnlyB", "AJourneyTests"):
            with self.subTest(journey=journey):
                self.selections = dict(SELECTIONS, medium_journeys=journey)
                self.write_docs()
                self.assertEqual(self.run_script("medium", "--list").returncode, 0)
        # Two declarations of one journey class leave the owner of a method unknown.
        self.write("AppUITests/Again.swift", "import XCTest\n\nfinal class BJourneyTests: XCTestCase {\n    func testOnlyB() {}\n}\n")
        self.assertRefused(self.run_script("medium", "--list"), "the journey class BJourneyTests is declared more than once")

if __name__ == "__main__":
    unittest.main()
