"""Tools/test-fixtures.sh shares only this checkout's own fixture servers: a listener it did not start is never taken
for one of its own, also with a stale run registry, and a shared hub must be the one this run asked for (its run
folder, when NTP_HUB_RUN_DIR is given, and always its candidate). The script runs with its own state folder and
servers (NTP_FIXTURE_STATE, NTP_FIXTURE_SERVERS) on free ports; the UI tests' fixtures are never touched."""

from __future__ import annotations

import json
import os
import plistlib
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import threading
import unittest
from pathlib import Path

from hub.candidate import ROOT, pinned

from .support import free_port

SCRIPT = ROOT / "Tools" / "test-fixtures.sh"
STUB = Path(__file__).with_name("stub_hub.py")


def running_for(pid: int) -> float:
    """How long process `pid` has run, from `ps`'s elapsed time ([[dd-]hh:]mm:ss)."""
    elapsed = subprocess.run(["ps", "-o", "etime=", "-p", str(pid)], capture_output=True, text=True, check=True).stdout.strip()
    days, _, clock = elapsed.rpartition("-")
    seconds = 0
    for part in clock.split(":"):
        seconds = seconds * 60 + int(part)
    return seconds + int(days or 0) * 86400


def accepting(port: int) -> bool:
    try:
        socket.create_connection(("127.0.0.1", port), timeout=1).close()
        return True
    except OSError:
        return False


class FixtureLauncherTests(unittest.TestCase):
    def setUp(self) -> None:
        (ROOT / ".work").mkdir(exist_ok=True)  # a fresh checkout has none yet
        self.state = Path(tempfile.mkdtemp(prefix="fixture-test-", dir=ROOT / ".work"))
        self.servers: list[str] = []
        self.addCleanup(self.clean)

    def clean(self) -> None:
        stopped = subprocess.run([sys.executable, str(ROOT / "Tools" / "fixture-process.py"), "stop", "--state",
                                  str(self.state)], capture_output=True, text=True, timeout=120)
        self.assertEqual(stopped.returncode, 0, stopped.stderr)
        shutil.rmtree(self.state)

    def script(self, action: str, run: str = "manual", hub_run: str | None = None,
               invocation: str | None = None, invoker: int | None = None) -> subprocess.CompletedProcess:
        environment = {key: value for key, value in os.environ.items()
                       if key not in ("NTP_HUB_RUN_DIR", "TARGET_DEVICE_IDENTIFIER", "NTP_FIXTURE_INVOCATION",
                                      "NTP_FIXTURE_INVOKER")}
        environment.update(NTP_FIXTURE_STATE=str(self.state), NTP_FIXTURE_SERVERS="\n".join(self.servers),
                           NTP_FIXTURE_NO_SEED="1")
        if hub_run:
            environment["NTP_HUB_RUN_DIR"] = hub_run
        if invocation:
            environment["NTP_FIXTURE_INVOCATION"] = invocation
        if invoker:
            environment["NTP_FIXTURE_INVOKER"] = str(invoker)
        # A run's registration is named by its device; these runs are named, with no Simulator to seed.
        inherited = environment.get("NTP_VALIDATION_LOCK_FD")
        descriptors = (int(inherited),) if inherited else ()
        return subprocess.run(["/bin/zsh", str(SCRIPT), action, run], capture_output=True, text=True, env=environment,
                              pass_fds=descriptors, timeout=120)

    def registered(self) -> list[str]:
        folder = self.state / "users.d"
        return sorted(path.name for path in folder.iterdir()) if folder.exists() else []

    def wait_closed(self, port: int) -> None:
        deadline = time.monotonic() + 20
        while accepting(port):
            self.assertLess(time.monotonic(), deadline, f"port {port} still accepts")
            threading.Event().wait(0.05)

    def test_a_foreign_listener_is_never_shared_also_with_a_stale_registry(self) -> None:
        foreign = socket.socket()
        foreign.bind(("127.0.0.1", 0))
        foreign.listen()
        self.addCleanup(foreign.close)
        port = foreign.getsockname()[1]
        self.servers = [f"foreign|{port}|{sys.executable} -m http.server {port} --bind 127.0.0.1"]
        (self.state / "users.d").mkdir(parents=True)
        (self.state / "users.d" / "stale-run").touch()  # left by an interrupted run of this checkout
        result = self.script("start", "new-run")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("not by this checkout's fixtures", result.stderr)
        self.assertNotIn("new-run", self.registered())

    def receipt(self, run: str) -> dict | None:
        path = self.state / "runs" / f"{run}.receipt.json"
        return json.loads(path.read_text()) if path.exists() else None

    def test_a_verified_start_publishes_this_runs_receipt_and_stop_removes_it(self) -> None:
        port = free_port()
        self.servers = [f"plain|{port}|{sys.executable} -m http.server {port} --bind 127.0.0.1"]
        result = self.script("start", "device-a", invocation="invocation-1", invoker=os.getpid())
        self.assertEqual(result.returncode, 0, result.stderr)
        receipt = self.receipt("device-a")
        invoker = receipt.pop("invoker")
        self.assertEqual(receipt.pop("ports")["proxy"], 18790)
        self.assertEqual(receipt, {"invocation": "invocation-1", "device": "device-a", "checkout": str(ROOT), "servers": 1,
                                   "seeded": False})
        # The invoking process (here this test), named by its ID and its start time to the second.
        self.assertEqual(invoker["pid"], os.getpid())
        self.assertTrue(invoker["name"])
        self.assertLessEqual(abs(invoker["started"] - (time.time() - running_for(os.getpid()))), 2, invoker)
        self.assertEqual(list((self.state / "runs").glob(".receipt-*")), [], "published whole")
        self.assertIn("stopped", self.script("stop", "device-a").stdout)
        self.assertIsNone(self.receipt("device-a"))

    def test_a_refused_start_after_a_success_on_the_same_device_leaves_no_receipt(self) -> None:
        port = free_port()
        self.servers = [f"plain|{port}|{sys.executable} -m http.server {port} --bind 127.0.0.1"]
        self.assertEqual(self.script("start", "device-a", invocation="invocation-1", invoker=os.getpid()).returncode, 0)
        self.assertIn("stopped", self.script("stop", "device-a").stdout)
        self.wait_closed(port)
        # The earlier run's receipt is still on disk when the next one starts (a post-action that never ran).
        (self.state / "runs" / "device-a.receipt.json").write_text(json.dumps(
            {"invocation": "invocation-1", "device": "device-a", "checkout": str(ROOT), "servers": 1, "seeded": True}))
        foreign = socket.socket()
        foreign.bind(("127.0.0.1", port))
        foreign.listen()
        self.addCleanup(foreign.close)
        result = self.script("start", "device-a", invocation="invocation-2", invoker=os.getpid())
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("not by this checkout's fixtures", result.stderr)
        self.assertIsNone(self.receipt("device-a"), "no receipt, old or new, survives a refused start")

    def test_a_start_without_an_invocation_or_its_invoking_process_publishes_nothing(self) -> None:
        port = free_port()
        self.servers = [f"plain|{port}|{sys.executable} -m http.server {port} --bind 127.0.0.1"]
        self.assertEqual(self.script("start", "device-a").returncode, 0)
        self.assertIsNone(self.receipt("device-a"))
        self.assertIn("stopped", self.script("stop", "device-a").stdout)
        self.wait_closed(port)
        self.assertEqual(self.script("start", "device-a", invocation="invocation-1").returncode, 0)
        self.assertIsNone(self.receipt("device-a"), "no receipt without the invoking process")

    def test_a_start_whose_invoking_process_has_ended_fails_and_publishes_nothing(self) -> None:
        port = free_port()
        self.servers = [f"plain|{port}|{sys.executable} -m http.server {port} --bind 127.0.0.1"]
        ended = subprocess.Popen([sys.executable, "-c", "pass"])
        ended.wait()
        result = self.script("start", "device-a", invocation="invocation-1", invoker=ended.pid)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"the invoking process {ended.pid} is not running", result.stderr)
        self.assertIsNone(self.receipt("device-a"))

    def test_its_own_servers_are_shared_and_the_last_run_stops_them(self) -> None:
        port = free_port()
        self.servers = [f"plain|{port}|{sys.executable} -m http.server {port} --bind 127.0.0.1"]
        first = self.script("start", "run-a")
        self.assertEqual(first.returncode, 0, first.stderr)
        second = self.script("start", "run-b")
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertIn("shared", second.stdout)
        self.assertEqual(self.registered(), ["run-a", "run-b"])
        self.assertIn("1 run(s) still using", self.script("stop", "run-a").stdout)
        self.assertTrue(accepting(port))
        self.assertIn("stopped", self.script("stop", "run-b").stdout)
        self.wait_closed(port)

    def test_a_shared_hub_must_be_this_runs_hub(self) -> None:
        port = free_port()
        first_run = str(self.state / "acceptance-a" / "hub")
        server, web = pinned("server-version.txt"), pinned("web-version.txt")
        hub = f"ntp-server|{port}|{sys.executable} {STUB} --port {port} --run-dir {first_run} --server-commit {server} --web-commit {web}"
        self.servers = [hub]
        self.assertEqual(self.script("start", "run-a", hub_run=first_run).returncode, 0)
        # Another acceptance run's folder: refused.
        other = self.script("start", "run-b", hub_run=str(self.state / "acceptance-b" / "hub"))
        self.assertNotEqual(other.returncode, 0)
        self.assertIn("run folder", other.stderr)
        # The scheme's pre-action names no folder: it shares the acceptance run's hub.
        self.assertEqual(self.script("start", "run-c").returncode, 0)
        self.assertEqual(self.registered(), ["run-a", "run-c"])
        self.script("stop", "run-a")
        self.script("stop", "run-c")
        self.wait_closed(port)

    def test_a_shared_hub_must_run_the_pinned_server_unconditionally(self) -> None:
        port = free_port()
        run = self.state / "hub"
        run.mkdir()
        mismatched = "1111111111111111111111111111111111111111"
        self.servers = [f"ntp-server|{port}|{sys.executable} {STUB} --port {port} --run-dir {run} "
                        f"--server-commit {pinned('server-version.txt')} --web-commit {pinned('web-version.txt')} "
                        f"--active-commit {mismatched}"]
        self.assertEqual(self.script("start", "run-a").returncode, 0)
        # The configured candidate is right, but the actual running identity differs.
        other = self.script("start", "run-b")
        self.assertNotEqual(other.returncode, 0)
        self.assertIn(mismatched, other.stderr)
        self.assertNotEqual(self.script("start", "run-b").returncode, 0)
        self.assertNotIn("run-b", self.registered())
        self.script("stop", "run-a")
        self.wait_closed(port)

    def test_a_shared_hub_with_another_candidate_is_refused(self) -> None:
        port = free_port()
        self.servers = [f"ntp-server|{port}|{sys.executable} {STUB} --port {port} --run-dir {self.state / 'hub'} "
                        f"--server-commit 0000000000000000000000000000000000000000 --web-commit {pinned('web-version.txt')}"]
        self.assertEqual(self.script("start", "run-a").returncode, 0)
        other = self.script("start", "run-b")
        self.assertNotEqual(other.returncode, 0)
        self.assertIn("candidate", other.stderr)
        self.script("stop", "run-a")
        self.wait_closed(port)


class OPMLLibraryResetTests(unittest.TestCase):
    """`seed` starts the OPML journeys' five fixed app libraries empty in every data container of the app, found by the
    containers' metadata on disk, so whether the Simulator is booted does not matter (the scheme's pre-action runs
    before xcodebuild boots it); every other library, and every other app's container, stays. The Simulator is a
    made-up folder (NTP_SIMULATOR_DEVICES): no Simulator is used."""

    JOURNEYS = ("9A490CDF-7E51-457F-9576-188511EB247C", "F0483971-C6CE-430B-ACAA-EB6A521272AC",
                "C49DFF3B-C214-4EE7-A820-1FFAE7CB4EFF", "5C4734B7-61CA-487F-B3AC-5ED0BFAE3208",
                "39724F84-202F-4455-9037-1ED941C991C9")
    OTHER = "1D8F0E0C-6A55-4C1B-9A3E-2B7C4D5E6F70"
    DEVICE = "C0FFEE00-0000-4000-8000-000000000001"

    def setUp(self) -> None:
        (ROOT / ".work").mkdir(exist_ok=True)
        self.root = Path(tempfile.mkdtemp(prefix="seed test ", dir=ROOT / ".work"))  # spaces in every path below
        self.addCleanup(shutil.rmtree, self.root)
        self.containers = self.root / "Core Simulator" / "Devices" / self.DEVICE / "data" / "Containers"

    def container(self, kind: str, name: str, identifier: str) -> Path:
        folder = self.containers / kind / name
        folder.mkdir(parents=True)
        with open(folder / ".com.apple.mobile_container_manager.metadata.plist", "wb") as file:
            plistlib.dump({"MCMMetadataIdentifier": identifier}, file)
        return folder

    def libraries(self, container: Path) -> set[str]:
        support = container / "Library" / "Application Support"
        return {path.name for path in support.iterdir()} if support.exists() else set()

    def test_only_the_opml_journeys_libraries_go_in_every_container_of_the_app(self) -> None:
        group = self.container("Shared/AppGroup", "FILES", "group.com.apple.FileProvider.LocalStorage")
        apps = [self.container("Data/Application", "APP ONE", "org.nottennapod.app"),
                self.container("Data/Application", "APP-TWO", "org.nottennapod.app")]
        other_app = self.container("Data/Application", "OTHER", "org.example.other")
        every = {f"UITests-{library}" for library in self.JOURNEYS + (self.OTHER,)}
        for container in apps + [other_app]:
            for name in every:
                library = container / "Library" / "Application Support" / name
                library.mkdir(parents=True)
                (library / "library.sqlite").write_bytes(b"an earlier run's library")

        environment = {key: value for key, value in os.environ.items()
                       if key not in ("NTP_FIXTURE_NO_SEED", "TARGET_DEVICE_IDENTIFIER")}
        environment.update(TEST_RUNNER_NTP_FIXTURE_LANE="2", NTP_FIXTURE_STATE=str(self.root / "state"),
                           NTP_SIMULATOR_DEVICES=str(self.root / "Core Simulator" / "Devices"))
        inherited = environment.get("NTP_VALIDATION_LOCK_FD")
        result = subprocess.run(["/bin/zsh", str(SCRIPT), "seed", self.DEVICE], capture_output=True, text=True,
                                env=environment, pass_fds=(int(inherited),) if inherited else (), timeout=120)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Files storage seeded", result.stdout)

        for container in apps:
            self.assertEqual(self.libraries(container), {f"UITests-{self.OTHER}"}, container)
        self.assertEqual(self.libraries(other_app), every)
        store = group / "File Provider Storage"
        for library in self.JOURNEYS:
            self.assertTrue((store / f"OPML-{library}" / "selection.opml").is_file(), library)
            refresh = (store / f"OPML-{library}" / "refresh.opml").read_text()
            self.assertIn(":18771/", refresh)  # the saved feed identity must still match the retained library
            self.assertIn(":9/opml/new-one.xml", refresh)


if __name__ == "__main__":
    unittest.main()
