#!/usr/bin/env python3
"""The two checks (docs/TESTING.md), each inside a hard time limit.

  Tools/test-host.sh --changed [<ref>]    what the changes since <ref> can break (python3 Tools/check.py change <ref>)
  Tools/acceptance.sh release             everything, with the server's and the browser client's release checks

Each row runs when the rows it needs have passed and enough processors are free. A row that needs a quiet Mac runs alone.
At the limit everything still running is stopped and the check fails. NTP_RUNNER, on a shared Mac, names the runner that
lends the processors and Simulators; waiting for them isn't counted.
"""
from dataclasses import dataclass, field
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

# The hard limits (AGENTS.md), in seconds from start to end, builds included. Nowhere else.
LIMITS = {"change": 5 * 60, "release": 60 * 60}

ROOT = Path(__file__).resolve().parents[1]
PROCESSORS = max(2, (os.cpu_count() or 4) * 3 // 4)
PHONES = [f"NTP iPhone {number}" for number in range(1, 5)]
SIMULATORS = [*PHONES, "NTP iPad", "NTP Duo"]


@dataclass
class Row:
    name: str
    command: str
    cpu: int
    needs: list = field(default_factory=list)
    simulators: bool = False  # the test Simulators, for one row at a time
    quiet: bool = False
    env: dict = field(default_factory=dict)


def checkout(which):
    return subprocess.check_output(["sh", "Tools/checkouts.sh", which], cwd=ROOT, text=True).strip()


def release():
    server, web, go = map(checkout, ("server", "web", "go"))
    candidate = {"NTP_SERVER": server, "NTP_IOS_STRINGS": str(ROOT / "App/Resources/en.lproj/Localizable.strings"),
                 "NTP_IOS_PLURALS": str(ROOT / "App/Resources/en.lproj/Localizable.stringsdict")}
    built = "Tools/ntp-server.sh --with-web 2>/dev/null | tail -1"
    return [
        Row("tools", "python3 -m unittest discover -s Tools/tests", 1),
        Row("contract", "Tools/sync-contract-vectors.sh --check", 1),
        Row("candidate", "Tools/ntp-server.sh && Tools/ntp-server.sh --with-web", 2),
        Row("host", "Tools/test-host.sh --shards 4", 4, ["candidate"]),
        Row("server", f"make -C '{server}' release GO='{go}'", 4, ["candidate"], env={"JOBS": "4", "PATH": f"{Path(go).parent}:{os.environ['PATH']}"}),  # its tests build older servers
        Row("web", f"cd '{web}' && NTP_SERVER_BINARY=$('{ROOT}'/{built}) npm run release", 3, ["candidate"], env={"JOBS": "3", **candidate}),
        Row("release build", "xcodebuild build -quiet -jobs 4 -project NotTennaPod.xcodeproj -scheme NotTennaPod -configuration Release "
            "-destination 'generic/platform=iOS' -derivedDataPath .work/release CODE_SIGNING_ALLOWED=NO", 2),
        # Five Simulators at once: no check that measures time runs beside them.
        Row("views", "Tools/test-simulators.sh views", 10, simulators=True),
        Row("journeys", "Tools/test-simulators.sh journeys", 4, ["candidate"], simulators=True),
        Row("witness", "Tools/witness.sh", 2, ["journeys"]),
        Row("timing", "Tools/test-host.sh --shards 1 --quiet --skip-build", 1, ["host"], quiet=True),
    ]


def change(ref):
    """The host tests are built from the package, the view tests also from the app: nothing else can break them."""
    git = lambda *command: subprocess.check_output(["git", *command], cwd=ROOT, text=True).split("\0")
    paths = {path for path in git("diff", "--name-only", "--no-renames", "-z", ref, "--")
             + git("ls-files", "-z", "--others", "--exclude-standard") if path}
    paths = {path for path in paths if not re.match(r"docs/|Licenses/|[^/]+\.md$|LICENSE$", path)}
    app = r"(App|AppTests|AppUITests|UITestFixtures|Widget|WidgetShared|ShareExtension|NotTennaPod\.xcodeproj)/|project\.yml$"
    host = r"(Tests)/"
    rows = []
    if any(re.match(r"Tools/|TestSupport/BackupChecker/", path) for path in paths):
        rows.append(Row("tools", "python3 -m unittest discover -s Tools/tests", 1))
    if any(not re.match(app, path) for path in paths):
        rows.append(Row("host", "Tools/test-host.sh --shards 16", 8))
    if any(not re.match(host, path) for path in paths):
        rows.append(Row("views", "Tools/test-simulators.sh views", 4, simulators=True))
    return rows


def family(roots):
    """The processes and everything they started. A test helper and its server lead process groups of their own."""
    children = {}
    for line in subprocess.check_output(["ps", "-axo", "pid=,ppid="], text=True).splitlines():
        pid, parent = map(int, line.split())
        children.setdefault(parent, []).append(pid)
    found = list(roots)
    for pid in found:
        found += children.get(pid, [])
    return found


def send(signal_number, pids):
    for pid in pids:
        try:
            os.kill(pid, signal_number)
        except ProcessLookupError:
            pass


class Check:
    def __init__(self, mode, rows):
        self.mode, self.rows, self.limit = mode, rows, LIMITS[mode]
        self.folder = ROOT / ".work/check" / time.strftime(f"%Y%m%dT%H%M%SZ-{mode}", time.gmtime())
        self.folder.mkdir(parents=True)
        self.running, self.passed, self.failed, self.took = {}, set(), [], {}
        self.began = time.monotonic()
        # Nothing a shell happens to hold changes a test's size.
        kept = {"NTP_SERVER_CHECKOUT", "NTP_WEB_CHECKOUT", "NTP_GO"}
        self.env = {key: value for key, value in os.environ.items() if not key.startswith(("NTP_", "TEST_RUNNER_")) or key in kept}

    def seconds(self):
        return time.monotonic() - self.began

    def fits(self, row):
        running = [entry[0] for entry in self.running.values()]
        return (set(row.needs) <= self.passed and not any(other.quiet for other in running)
                and sum(other.cpu for other in running) + row.cpu <= PROCESSORS
                and not (row.simulators and any(other.simulators for other in running))
                and not (row.quiet and (running or any(not other.quiet for other in self.rows))))

    def start(self, row):
        with (self.folder / f"{row.name}.log").open("w") as log:
            process = subprocess.Popen(["/bin/zsh", "-c", f"set -o pipefail; {row.command}"], cwd=ROOT, env={**self.env, **row.env},
                                       stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        self.running[row.name] = (row, process, time.monotonic())
        print(f"{self.seconds():5.0f} s  {row.name} ...", flush=True)

    def finish(self, name, code):
        row, _, began = self.running.pop(name)
        self.took[name] = time.monotonic() - began
        print(f"{self.seconds():5.0f} s  {name} {'passed' if code == 0 else 'FAILED'} after {self.took[name]:.0f} s", flush=True)
        if code == 0:
            self.passed.add(name)
            return
        self.failed.append(name)
        print("\n".join("    " + line[:400] for line in self.log(name).splitlines()[-25:]), flush=True)
        for other in [other for other in self.rows if name in other.needs]:
            self.rows.remove(other)
            self.failed.append(f"{other.name} (not run)")

    def log(self, name):
        return re.sub(r"\x1b\[[0-9;]*m", "", (self.folder / f"{name}.log").read_text(errors="replace"))

    def run(self):
        stopped = []
        signal.signal(signal.SIGTERM, lambda *_: stopped.append(True))
        while (self.rows or self.running) and self.seconds() < self.limit and not stopped:
            for row in list(self.rows):
                if self.fits(row):
                    self.rows.remove(row)
                    self.start(row)
            for name, (_, process, _) in list(self.running.items()):
                if process.poll() is not None:
                    self.finish(name, process.returncode)
            time.sleep(0.2)
        self.stop()
        return self.report()

    def stop(self):
        if self.running:
            pids = family([process.pid for _, process, _ in self.running.values()])
            send(signal.SIGTERM, pids)
            for name, (_, process, began) in self.running.items():
                self.took[name] = time.monotonic() - began
                self.failed.append(f"{name} (stopped)")
                try:
                    process.wait(30)
                except subprocess.TimeoutExpired:
                    pass
            send(signal.SIGKILL, pids)
        self.failed += [f"{row.name} (not run)" for row in self.rows]

    def report(self):
        took = self.seconds()
        slowest = sorted({(float(seconds), test) for name in self.took
                          for seconds, test in re.findall(r"^\s+([\d.]+) s  (\S.*)$", self.log(name), re.M)}, reverse=True)[:15]
        lines = [f"{self.mode}: {took:.0f} s of {self.limit} s, {'FAILED' if self.failed or took > self.limit else 'passed'}"]
        lines += [f"  {seconds:5.0f} s  {name}" for name, seconds in sorted(self.took.items(), key=lambda row: -row[1])]
        lines += ["slowest tests:"] + [f"  {seconds:5.1f} s  {name}" for seconds, name in slowest]
        if took >= self.limit:
            lines.append("over its limit: make the slowest tests faster, merge them or delete them")
        lines += [f"failed: {name}" for name in self.failed]
        lines.append(f"logs: {self.folder.relative_to(ROOT)}")
        print("\n".join(lines))
        (self.folder / "summary.txt").write_text("\n".join(lines) + "\n")
        return 1 if self.failed or took >= self.limit else 0


def main():
    mode, *rest = sys.argv[1:] or [""]
    if mode not in LIMITS or len(rest) != (mode == "change"):
        sys.exit(__doc__)
    os.chdir(ROOT)
    rows = change(*rest) if mode == "change" else release()
    if not rows:
        print("change: only documentation changed; nothing to run")
        return 0
    if runner := os.environ.pop("NTP_RUNNER", None):
        needs = ["--cpu", str(min(PROCESSORS, sum(row.cpu for row in rows))), "--limit", str(LIMITS[mode] + 120)]
        if any(row.simulators for row in rows):
            needs += [part for name in SIMULATORS for part in ("--sim", name)]
        if mode == "release":
            needs += ["--journeys", "--wide"]
        os.execvp("python3", ["python3", runner, f"ios-{mode}", *needs, "--", "python3", __file__, *sys.argv[1:]])
    return Check(mode, rows).run()


if __name__ == "__main__":
    sys.exit(main())
