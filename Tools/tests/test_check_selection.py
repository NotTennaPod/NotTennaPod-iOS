"""Exercise the public selection with real Git diffs in a disposable repository."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class CheckSelection(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "NTP_"))}
        for file in ["Tools/acceptance.sh", "Tools/check_selection.py", "Tools/test-host.sh", "Tools/host-shards.py",
                     "Tools/journey-seconds.txt", "docs/TESTING.md"]:
            (self.root / file).parent.mkdir(exist_ok=True)
            shutil.copy2(ROOT / file, self.root / file)
        shutil.copytree(ROOT / "AppUITests", self.root / "AppUITests")
        self.git("init", "-q")
        self.git("add", ".")
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")

    def git(self, *args):
        subprocess.run(["git", *args], check=True, cwd=self.root, env=self.env)

    def plan(self, *paths, release=False):
        for path in paths:
            file = self.root / path
            file.parent.mkdir(exist_ok=True, parents=True)
            file.touch()
        args = ["Tools/acceptance.sh", "release", "--since"] if release else ["Tools/test-host.sh", "--changed"]
        result = subprocess.run([*args, "HEAD", "--list"], cwd=self.root, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_narrow_release_keeps_the_candidate_and_explains_skips(self):
        result = self.plan("docs/guide.md", release=True)
        for item in ["testCleanLaunchAndRSSNavigation", "testDownloadedMP3ProcessingSeekAndRelaunch",
                     "ServerAcceptanceHubSmokeTests", "candidate:", "witness:", "release:"]:
            self.assertIn(item, result)
        for row in ["host", "iphone-host", "views", "scale-3", "scale-screens", "audio", "starvation"]:
            self.assertIn(row + ": skipped", result)

    def test_recorder_and_download_consumers(self):
        result = self.plan("Sources/NotTennaPodCore/Sync/Discovery/ServerDiscoveryRecording.swift")
        self.assertIn("aRefusedDraftChainEndsWithLocalRemoval", result)
        self.assertIn("core", result)
        self.assertNotIn("starvation:", result)
        result = self.plan("Sources/NotTennaPodCore/DownloadCoordinator.swift")
        for name in ["downloads_refresh", "SharedDownloadCancellationViewTests", "LibraryQueue"]:
            self.assertIn(name, result)

    def test_schema_widens_but_a_new_unclassified_file_runs_everything(self):
        result = self.plan("Sources/NotTennaPodCore/LibrarySQLite.swift", release=True)
        for name in ["library", "sync_server", "interchange", "IncrementalScreenViewTests"]:
            self.assertIn(name, result)
        self.assertNotIn("scale-3: skipped", result)
        self.assertIn("audio: skipped", result)
        self.assertNotIn(": skipped", self.plan("Sources/NewModule/Unknown.swift", release=True))

    def test_rename_checks_both_sides(self):
        old = "Sources/NotTennaPodCore/PCMPlaybackEngine.swift"
        self.plan(old)
        self.git("add", old)
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "engine")
        self.git("mv", old, "docs/example.md")
        result = self.plan(release=True)
        for name in ["audio", "starvation", "iphone-host"]:
            self.assertNotIn(name + ": skipped", result)
        self.assertIn("parser: skipped", result)

    def test_shared_rules_and_protocol_have_distinct_consumers(self):
        vectors = self.plan("Sources/NotTennaPodCore/Sync/QueueKey.swift", release=True)
        self.assertIn("E2 E3", vectors)
        self.assertIn("ServerQueueReplayAgreement", vectors)
        self.assertIn("starvation: skipped", vectors)
        sync = self.plan("Sources/NotTennaPodCore/Sync/Exchange/ServerSyncEngine+Apply.swift", release=True)
        self.assertIn("E1", sync)
        self.assertIn("ServerSynchronizationJourneyTests", sync)
        self.assertNotIn("starvation: skipped", sync)
        self.assertIn("audio: skipped", sync)

    def test_screen_journeys_stay_in_the_change_and_smoke_methods_run_once(self):
        with (self.root / "docs/TESTING.md").open("a") as page:
            page.write("\ncore_journey ApplicationPlaybackTests downloads_refresh\n"
                       "screen_journey PlayerShareTests Sources/*/DownloadCoordinator.swift\n")
        path = "Sources/NotTennaPodCore/DownloadCoordinator.swift"
        self.assertIn("PlayerShareTests", self.plan(path))
        release = self.plan(path, release=True)
        self.assertNotIn("PlayerShareTests", release)
        self.assertIn("ApplicationPlaybackTests", release)
        self.assertNotIn("ApplicationPlaybackTests/testDownloaded", release)

    def test_scale_reruns_keep_the_large_fixture_with_swift_signatures(self):
        cases = [
            ("release", "LibraryScreenOtherScreensTests/boundedPowerUserScreensStayEqualToAFreshRead()", "scale-screens"),
            ("full", "LibraryScreenModelEquivalenceTests/powerUserSequencesStayEqualToAFreshRead(episodes:feeds:)", "scale-long"),
        ]
        for phase, method, row in cases:
            result = subprocess.run(["Tools/acceptance.sh", phase, "--only", method, "--list"],
                                    cwd=self.root, env=self.env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn(row + ": skipped", result.stdout)
            self.assertIn("host: skipped", result.stdout)

    def test_every_host_suite_has_an_area(self):
        import re
        from Tools.check_selection import declarations
        docs = (ROOT / "docs/TESTING.md").read_text()
        areas = re.findall(r"^\| \*\*.*?\$(\w+)", docs, re.M)
        filters = dict(re.findall(r"^(\w+)='([^']+)'$", docs, re.M))
        suites = set().union(*(declarations(file) for file in (ROOT / "Tests").rglob("*.swift")))
        self.assertTrue(suites)
        self.assertEqual(sorted(s for s in suites if not any(
            re.search(filters[name], f"NotTennaPodCoreTests.{s}/test") for name in areas)), [])

    def test_playback_owns_clock_and_audio_and_video_also_checks_layout(self):
        for phase in (False, True):
            result = self.plan("Sources/NotTennaPodCore/NativeLocalAudioSource.swift", release=phase)
            for row in ("audio", "playback"):
                self.assertNotIn(row + ": skipped", result)
            self.assertIn("ApplicationPlaybackSourceTests", result)
            result = self.plan("Sources/NotTennaPodCore/PlaybackVideoDecoding.swift", release=phase)
            self.assertIn("Views (layout=1", result)
            self.assertIn("PlaybackVideoPresentationTests", result.split("iPhone host suites:")[0])

    def test_scene_configuration_and_server_exports(self):
        self.assertIn("Views (layout=1", self.plan("App/Info.plist", release=True))
        for file in ("ServerLibraryExport", "LibraryExportSource"):
            plan = self.plan(f"Sources/NotTennaPodCore/Libraries/{file}.swift", release=True)
            self.assertIn("DatabaseExportJourneyTests", plan)
            self.assertIn("LargeLibraryScale", plan)
            self.assertIn("ServerExport", plan)

    def test_helper_chain_and_fixture_keep_their_consumers_without_widening(self):
        tests = self.root / "Tests/NotTennaPodCoreTests"
        tests.mkdir(parents=True)
        (tests / "Harness.swift").write_text('enum World { let file = "Fixtures/Signals/input.wav" }')
        (tests / "Wrapper.swift").write_text("final class Wrapper { let world = World() }")
        (tests / "Audio.swift").write_text("struct PCMRealTimeStarvationTests { let wrapper = Wrapper() }")
        self.git("add", ".")
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "harness")
        for path in ["Fixtures/Signals/new.wav", "Harness.swift"]:
            if path.endswith(".swift"):
                (tests / "Fixtures/Signals/new.wav").unlink()
                (tests / path).write_text("enum World {}")
            plan = self.plan(f"Tests/NotTennaPodCoreTests/{path}", release=True)
            self.assertIn("PCMRealTimeStarvationTests", plan)
            self.assertNotIn("audio: skipped", plan)
            self.assertIn("parser: skipped", plan)
        self.assertIn("Unmapped", self.plan("TestSupport/Data/no-consumer.json", release=True))
