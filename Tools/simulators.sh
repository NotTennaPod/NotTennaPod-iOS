#!/bin/zsh
# Once per Mac. Clone a prepared iPhone for the Files journeys. Views need only the iPad and Duo models and runtimes.
# Pass unambiguous source names or identifiers to override the newest matching installed runtime.
set -euo pipefail
cd ${0:A:h:h}
python3 - "$@" <<'PY'
import argparse
import json
import subprocess

parser = argparse.ArgumentParser(description="Make reusable test Simulators from shut-down test devices.")
parser.add_argument("--iphone", default="iPhone 18 Pro")
parser.add_argument("--ipad", default="iPad Pro 13-inch (M5)")
parser.add_argument("--duo", default="iPhone Duo")
options = parser.parse_args()
devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"]))["devices"]
ios = [(tuple(map(int, runtime.split("iOS-")[1].split("-"))), device)
       for runtime, entries in devices.items() if ".iOS-" in runtime for device in entries]

def prepare(source, names, *, clone=False):
    versions = [(version, d) for version, d in ios if source in (d["name"], d["udid"])]
    if not versions:
        parser.error(f"no available iOS Simulator named {source}")
    latest = max(version for version, d in versions)
    matches = [d for version, d in versions if version == latest]
    if len(matches) != 1:
        parser.error(f"ambiguous source {source}, specify its identifier")
    original = matches[0]
    for name in names:
        existing = [(version, d) for version, d in ios if d["name"] == name]
        if existing:
            if (len(existing) != 1 or existing[0][0] != latest
                    or existing[0][1]["deviceTypeIdentifier"] != original["deviceTypeIdentifier"]):
                parser.error(f"{name} already exists with a different runtime, type or duplicate name")
            print(f"{name} ready")
            continue
        if clone:
            if original["state"] != "Shutdown":
                parser.error(f"shut down the source {source} before cloning")
            command = ["clone", original["udid"], name]
        else:
            runtime = next(key for key, entries in devices.items() if original in entries)
            command = ["create", name, original["deviceTypeIdentifier"], runtime]
        print(f"Preparing {name} from {source}", flush=True)
        subprocess.run(["xcrun", "simctl", *command], check=True)

prepare(options.iphone, ["NTP iPhone 1", "NTP iPhone 2", "NTP iPhone 3", "NTP iPhone 4"], clone=True)
prepare(options.ipad, ["NTP iPad"])
prepare(options.duo, ["NTP Duo"])
PY
