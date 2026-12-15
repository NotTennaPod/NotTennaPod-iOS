"""Record exact rerun selectors, including the destination of a failed view test."""
import json
from pathlib import Path
import sys


def descendants(node):
    yield node
    for child in node.get("children", []):
        yield from descendants(child)


def failures(report):
    devices = {d["deviceId"]: d["deviceName"] for d in report["devices"]}
    for root in report["testNodes"]:
        for node in descendants(root):
            if node["nodeType"] != "Test Case" or node["result"] != "Failed":
                continue
            method = node["nodeIdentifier"].removesuffix("()")
            if len(devices) == 1:
                yield next(iter(devices.values())), method
            else:
                for child in descendants(node):
                    if child["nodeType"] == "Device" and child["result"] == "Failed":
                        yield devices[child["nodeIdentifier"]], method


if __name__ == "__main__":
    prefix = sys.argv[1]
    failed = sorted(set(failures(json.load(sys.stdin))))
    if not failed:
        sys.exit("No failed method identified. Check the runner and result bundle.")
    with Path(prefix + ".groups").open("a") as groups:
        for method in sorted({method for _, method in failed}):
            print(method, file=groups)
    if sys.argv[2] == "views":
        with Path(prefix + ".devices").open("a") as destinations:
            for device, method in failed:
                print(device, method, sep="\t", file=destinations)
    for device, method in failed:
        print(f"Failed on {device}: {method}", file=sys.stderr)
