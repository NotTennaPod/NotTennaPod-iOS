"""Tools/acceptance.sh's refusals, on a stand-in checkout whose test commands are stubs: nothing is built and no
Simulator starts. Run with `python3 -m unittest discover -s Tools/tests`."""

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
    "core": "'\\.(CoreA|CoreB)Tests/'",
    "short": "'\\.(ShortA)Tests/'",
    "short_views": "(ViewATests ViewBTests)",
    "short_journey": "AJourneyTests/testOne",
    "medium_journeys": "(AJourneyTests BJourneyTests)",
    "library": "'\\.Library'",
    "sync_server": "'\\.Server'",
    "playback": "'\\.Playback'",
    "engine_only": "(EngineTests)",
    "media": "(MediaTests)",
    "network": "(NetworkTests)",
    "foundation": "(FoundationTests)",
    "device": "(DeviceTests)",
}
JOURNEYS = [f"{letter}JourneyTests" for letter in "ABCDEFGH"]

STUB_HOST = """#!/bin/zsh
print -r -- "test-host $* NTP_SEEDS=${NTP_SEEDS-unset} NTP_CHANGESET_SEEDS=${NTP_CHANGESET_SEEDS-unset}" >> .work/stub-calls
print -r -- "test-host NTP_SEEDS=${NTP_SEEDS-unset} NTP_CHANGESET_SEEDS=${NTP_CHANGESET_SEEDS-unset}"
print -r -- "${STUB_OUTPUT-✔ Test run with 1 tests in 1 suite passed after 0.1 seconds.}"
"""
STUB_XCODEBUILD = """#!/bin/zsh
print -r -- "xcodebuild $* TEST_RUNNER_NTP_SEEDS=${TEST_RUNNER_NTP_SEEDS-unset} TEST_RUNNER_NTP_FIXTURE_RUN=${TEST_RUNNER_NTP_FIXTURE_RUN-unset}" >> .work/stub-calls
print -r -- "xcodebuild TEST_RUNNER_NTP_SEEDS=${TEST_RUNNER_NTP_SEEDS-unset}"
print -r -- "${STUB_OUTPUT-	 Executed 1 test, with 0 failures (0 unexpected) in 0.1 (0.1) seconds}"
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
        (self.root / ".work").mkdir()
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
        lines += [f"journeys{i + 1}=({' '.join(batch)})" for i, batch in enumerate(self.batches)]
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

    def test_the_repositorys_own_selections_are_accepted(self):
        for phase in ("short", "medium", "full", "A"):
            with self.subTest(phase=phase):
                result = subprocess.run(["zsh", "Tools/acceptance.sh", phase, "--list"], cwd=ROOT,
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(result.stdout.strip())

    def test_only_refuses_an_empty_unknown_or_mixed_list_before_preparing_anything(self):
        for listed, message in (("", "--only names no row"), (",", "--only names no row"),
                                ("not-a-row", "--only names not-a-row, which is no row of full"),
                                ("host-1,not-a-row", "--only names not-a-row, which is no row of full")):
            with self.subTest(listed=listed):
                self.assertRefused(self.run_script("full", "--only", listed, "--run", "refused"), message)
                self.assertFalse((self.root / ".work/acceptance/refused").exists())
                self.assertEqual(self.calls(), [])
        # A row of another phase is unknown here.
        self.assertRefused(self.run_script("short", "--only", "host-1"), "which is no row of short")

    def test_the_summary_names_no_machine_zone_or_local_path(self):
        """Summaries are copied into reports: times in UTC without a zone name, no host name, no checkout path."""
        result = self.run_script("short", "--only", "audio", "--run", "private",
                                 env={"TZ": "America/Los_Angeles"})
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = self.summary("private")
        self.assertIn("Started (UTC):", summary)
        host = socket.gethostname().split(".")[0]
        for leak in (host, "PST", "PDT", str(self.root), str(Path.home())):
            self.assertNotIn(leak, summary)

    def test_only_runs_the_rows_it_names(self):
        result = self.run_script("short", "--only", "audio", "--run", "only")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.calls()), 1)
        self.assertIn("PCMRealTimeStarvationTests", self.calls()[0])
        summary = self.summary("only")
        self.assertIn("| host |", summary)
        self.assertIn("not selected (--only)", summary)
        self.assertRegex(summary, r"\| audio \|.*\| pass \|")
        # FULL without acceptance A's rows prepares no candidate.
        result = self.run_script("full", "--only", "host-1", "--run", "full-host")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(call.startswith("candidate") for call in self.calls()))

    def test_a_test_row_that_runs_no_test_fails(self):
        for row, output in (("audio", "No matching test cases were run"),
                            ("iphone", "\t Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds")):
            with self.subTest(row=row):
                result = self.run_script("short", "--only", row, "--run", f"none-{row}", env={"STUB_OUTPUT": output})
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("it ran no test", self.summary(f"none-{row}"))

    def test_full_runs_every_seed_and_size_whatever_the_environment(self):
        short = {"NTP_SEEDS": "short", "TEST_RUNNER_NTP_SEEDS": "short", "NTP_CHANGESET_SEEDS": "2"}
        result = self.run_script("full", "--only", "host-1,iphone-host", "--run", "full", env=short)
        self.assertEqual(result.returncode, 0, result.stderr)
        host, views = self.calls()
        self.assertIn("NTP_SEEDS=unset NTP_CHANGESET_SEEDS=unset", host)
        self.assertIn("TEST_RUNNER_NTP_SEEDS=unset", views)
        self.assertIn("Cleared for every seed and size: NTP_SEEDS TEST_RUNNER_NTP_SEEDS NTP_CHANGESET_SEEDS",
                      self.summary("full"))
        # SHORT and MEDIUM keep their own short settings.
        (self.root / ".work/stub-calls").unlink()
        self.assertEqual(self.run_script("short", "--only", "host", "--run", "short").returncode, 0)
        self.assertEqual(self.run_script("medium", "--only", "iphone-host", "--run", "medium").returncode, 0)
        host, views = self.calls()
        self.assertIn("NTP_SEEDS=short", host)
        self.assertIn("TEST_RUNNER_NTP_SEEDS=short", views)

    def test_every_journey_invocation_names_a_run_of_its_own(self):
        # The scheme's pre-action and the UI test bundle admit a journey run only with its own TEST_RUNNER_NTP_FIXTURE_RUN.
        runs = []
        for attempt in ("first", "second"):
            self.assertEqual(self.run_script("short", "--only", "journey", "--run", f"journey-{attempt}").returncode, 0)
            (journey,) = self.calls()
            runs.append(journey.rsplit("TEST_RUNNER_NTP_FIXTURE_RUN=", 1)[1])
            (self.root / ".work/stub-calls").unlink()
        for run in runs:
            self.assertRegex(run, r"^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$")
        self.assertNotEqual(runs[0], runs[1])

    def test_the_journey_selections_match_the_journey_classes_both_ways(self):
        cases = []
        def case(message, batches=None, **selections):
            cases.append((message, batches, selections))
        case("name TypoJourneyTests, which is no journey class", batches=[[j] for j in JOURNEYS[:7]] + [["HJourneyTests", "TypoJourneyTests"]])
        case("a journey class is in two batches", batches=[[j] for j in JOURNEYS[:7]] + [["HJourneyTests", "AJourneyTests"]])
        case("selects the journey TypoJourneyTests/testOne, but TypoJourneyTests is no journey class", short_journey="TypoJourneyTests/testOne")
        case("selects the journey AJourneyTests/testMissing, but AJourneyTests has no test testMissing", short_journey="AJourneyTests/testMissing")
        case("selects the journey TypoJourneyTests, but TypoJourneyTests is no journey class", medium_journeys="(AJourneyTests TypoJourneyTests)")
        case("docs/TESTING.md defines no short_views", short_views="()")
        for message, batches, selections in cases:
            with self.subTest(message=message):
                self.selections = dict(SELECTIONS, **selections)
                self.batches = batches or [[journey] for journey in JOURNEYS]
                self.write_docs()
                self.assertRefused(self.run_script("short", "--list"), message)
        self.selections, self.batches = dict(SELECTIONS), [[journey] for journey in JOURNEYS]
        self.write_docs()
        self.assertEqual(self.run_script("short", "--list").returncode, 0)
        # A journey class no batch names.
        self.write("AppUITests/IJourneyTests.swift", "import XCTest\n\nfinal class IJourneyTests: XCTestCase {}\n")
        self.assertRefused(self.run_script("short", "--list"), "no journey batch in docs/TESTING.md names IJourneyTests")

    def test_every_journey_class_is_found_however_its_header_is_written(self):
        self.assertEqual(self.run_script("short", "--list").returncode, 0)
        unbatched = {
            # The header across lines, an attribute before it, and a class built on another journey class.
            "NewJourneyTests": "final class NewJourneyTests:\n    XCTestCase {\n    func testNewJourney() {}\n}\n",
            "ObjcJourneyTests": "@objc final class ObjcJourneyTests: XCTestCase {\n    func testOne() {}\n}\n",
            "DerivedJourneyTests": "final class DerivedJourneyTests: AJourneyTests {\n    func testTwo() {}\n}\n",
        }
        for name, declaration in unbatched.items():
            with self.subTest(name=name):
                self.write(f"AppUITests/{name}.swift", "import XCTest\n\n" + declaration)
                self.assertRefused(self.run_script("short", "--list"), f"no journey batch in docs/TESTING.md names {name}")
                (self.root / f"AppUITests/{name}.swift").unlink()
        # Text that only looks like a declaration, in comments and strings, is no class.
        self.write("AppUITests/Helpers.swift", 'import XCTest\n\n// final class CommentJourneyTests: XCTestCase {}\n'
                   'let text = "final class StringJourneyTests: XCTestCase { \\(1) }"\n'
                   'private final class Helper { func testLooksLikeOne() {} }\n')
        self.assertEqual(self.run_script("short", "--list").returncode, 0)
        # A header it cannot read fails rather than being missed.
        self.write("AppUITests/GenericJourneyTests.swift", "import XCTest\n\nfinal class GenericJourneyTests<T>: XCTestCase {}\n")
        self.assertRefused(self.run_script("short", "--list"), "cannot read the class header of GenericJourneyTests")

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
                self.selections = dict(SELECTIONS, short_journey=journey)
                self.write_docs()
                self.assertRefused(self.run_script("short", "--list"), message)
        for journey in ("AJourneyTests/testOne", "AJourneyTests/testFromExtension", "BJourneyTests/testOnlyB", "AJourneyTests"):
            with self.subTest(journey=journey):
                self.selections = dict(SELECTIONS, short_journey=journey)
                self.write_docs()
                self.assertEqual(self.run_script("short", "--list").returncode, 0)
        # Two declarations of one journey class leave the owner of a method unknown.
        self.write("AppUITests/Again.swift", "import XCTest\n\nfinal class BJourneyTests: XCTestCase {\n    func testOnlyB() {}\n}\n")
        self.assertRefused(self.run_script("short", "--list"), "the journey class BJourneyTests is declared more than once")

if __name__ == "__main__":
    unittest.main()
