#!/usr/bin/env python3
"""Sums up one Simulator's result bundle: its count, what failed and the slowest tests. Fails unless every test passed."""
import json
import subprocess
import sys


def cases(node):
    if node.get("nodeType") == "Test Case":
        rows = [node, *node.get("children", [])]
        seconds = max(node.get("durationInSeconds", 0), sum(r.get("durationInSeconds", 0) for r in rows[1:]))
        yield node["nodeIdentifier"], node["result"], seconds, node
    else:
        for child in node.get("children", []):
            yield from cases(child)


def messages(node):
    for child in node.get("children", []):
        if child.get("nodeType") == "Failure Message":
            yield child["name"][:600]
        yield from messages(child)


name, bundle = sys.argv[1:]
report = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", bundle], capture_output=True)
if report.returncode:
    sys.exit(f"{name}: no result in {bundle}")
tests = [case for root in json.loads(report.stdout)["testNodes"] for case in cases(root)]
failed = [case for case in tests if case[1] == "Failed"]
passed = sum(case[1] == "Passed" for case in tests)
print(f"{name}: Test run with {len(tests)} tests, {passed} passed, {len(failed)} failed, {sum(c[2] for c in tests):.0f} s of tests")
for identifier, _, _, node in failed:
    print(f"  FAILED {identifier}")
    for message in messages(node):
        print("    " + message.replace("\n", " "))
for identifier, _, seconds, _ in sorted(tests, key=lambda case: -case[2])[:5]:
    print(f"  {seconds:6.1f} s  {identifier}")
sys.exit(bool(failed) or not passed)
