#!/usr/bin/env python3
"""The local servers and documents the UI journeys use.

  Tools/test-fixtures.py start <Simulator>...   one set of servers for each iPhone (a lane), and its Files documents
  Tools/test-fixtures.py stop

Every lane has its own ports (`TestSupport/Servers/fixture_ports.py`), printed as JSON in
`.work/test-fixtures/lane-<n>/ports.json`; the runner hands them to the UI test bundle. Two read-only servers are shared.
"""
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import socket
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
SERVERS = ROOT / "TestSupport/Servers"
STATE = ROOT / ".work/test-fixtures"
sys.path.insert(0, str(SERVERS))
from fixture_ports import SHARED, ports  # noqa: E402


def commands(lane):
    """Each server's command, by the port it answers on."""
    folder, port = STATE / f"lane-{lane}", ports(lane)
    serve = {name: [SERVERS / f"serve-{file}.py"] for name, file in {
        "authenticated": "authenticated-feed-fixture", "preview": "preview-fixture", "playback-end": "playback-end-fixture",
        "app-playback": "app-playback-fixture", "synchronization": "synchronization-fixture", "nextcloud": "nextcloud-fixture",
        "proxy": "proxy-fixture",
        **({"listening": "listening-fixture", "discovery": "discovery-fixture"} if lane == 1 else {})}.items()}
    serve["playback-video"] = [ROOT / "AppUITests/Fixtures/PlaybackVideo/serve.py", "--port", port["playback-video"]]
    serve["ntp-server"] = [SERVERS / "serve-ntp-server-fixture.py", folder / "server"]
    return {name: (port[name], list(map(str, command))) for name, command in serve.items()}


def simulator(name):
    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"]))["devices"]
    found = [d["udid"] for group in devices.values() for d in group if name in (d["name"], d["udid"])]
    if len(found) != 1:
        sys.exit(f"test-fixtures: {len(found)} Simulators named {name}; Tools/simulators.sh makes them")
    return found[0]


def seed_files(device):
    """The documents the journeys pick, in the Simulator's "On My iPhone". Everything else there is removed."""
    groups = Path.home() / f"Library/Developer/CoreSimulator/Devices/{device}/data/Containers/Shared/AppGroup"
    for group in groups.glob("*"):
        metadata = group / ".com.apple.mobile_container_manager.metadata.plist"
        if metadata.exists() and plistlib.loads(metadata.read_bytes())["MCMMetadataIdentifier"] == "group.com.apple.FileProvider.LocalStorage":
            break
    else:
        sys.exit(f"test-fixtures: no local Files storage on {device}; open the Files app there once")
    store = group / "File Provider Storage"
    store.mkdir(exist_ok=True)
    for item in store.iterdir():
        if item.is_dir() and not item.name.startswith("."):
            shutil.rmtree(item)
        elif item.name.startswith(("NotTennaPodBackup-", "nottennapod-")):
            item.unlink()
    shutil.copy(ROOT / "TestSupport/Data/database-restore/android-3.12.1/emulator-parity-library.db", store)
    shutil.copytree(ROOT / "TestSupport/Media/files-provider/OPML", store / "OPML")
    (store / "DatabaseExport").mkdir()


def stop():
    for record in STATE.glob("lane-*/pids.json"):
        for name, pid in json.loads(record.read_text()).items():
            # A process ID can belong to someone else by now: only a fixture server is signalled.
            command = subprocess.run(["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout
            if "serve" not in command or str(ROOT) not in command:
                continue
            os.killpg(pid, signal.SIGTERM)
            deadline = time.monotonic() + 40
            while time.monotonic() < deadline and subprocess.run(["ps", "-p", str(pid)], capture_output=True).returncode == 0:
                time.sleep(0.05)
            try:
                os.killpg(pid, signal.SIGKILL)  # what a server left behind
            except (ProcessLookupError, PermissionError):
                pass
        record.unlink()


def start(names):
    stop()
    waiting = []
    for lane, name in enumerate(names, 1):
        device, folder, pids = simulator(name), STATE / f"lane-{lane}", {}
        seed_files(device)
        shutil.rmtree(folder, ignore_errors=True)
        folder.mkdir(parents=True)
        (folder / "ports.json").write_text(json.dumps(ports(lane)))
        for server, (port, command) in commands(lane).items():
            with socket.socket() as probe:
                if probe.connect_ex(("127.0.0.1", port)) == 0:
                    stop()
                    sys.exit(f"test-fixtures: port {port} ({server}) is taken by another run")
            with (folder / f"{server}.log").open("w") as log:
                process = subprocess.Popen([sys.executable, "-u", *command], cwd=ROOT, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                           env={**os.environ, "NTP_FIXTURE_LANE": str(lane)}, start_new_session=True)
            pids[server] = process.pid
            (folder / "pids.json").write_text(json.dumps(pids))
            waiting.append((server, port, process, folder))
    deadline = time.monotonic() + 30
    for server, port, process, folder in waiting:
        while True:
            with socket.socket() as probe:
                if probe.connect_ex(("127.0.0.1", port)) == 0:
                    break
            if process.poll() is not None or time.monotonic() > deadline:
                stop()
                sys.exit(f"test-fixtures: {server} did not start; see {folder}/{server}.log")
            time.sleep(0.05)
    print(f"test-fixtures: {len(waiting)} servers for {len(names)} lanes, {len(SHARED)} shared")


if __name__ == "__main__":
    if sys.argv[1:] == ["stop"]:
        stop()
    elif sys.argv[1:2] == ["start"] and len(sys.argv) > 2:
        start(sys.argv[2:])
    else:
        sys.exit(__doc__)
