#!/usr/bin/env python3
"""One line of exact XCTest selectors per iPhone, longest first."""
from pathlib import Path
import re
import sys

tools = Path(__file__).resolve().parent
count = int(sys.argv[1])
selection = sys.argv[2:]
if not 1 <= count <= 4 or not selection or len(set(selection)) != len(selection):
    sys.exit("select 1 to 4 lanes and a nonempty list of distinct journeys")

seconds = {}
for line in (tools / "journey-seconds.txt").read_text().splitlines():
    name, duration = line.split()
    seconds[name] = int(duration)

sync = "ServerSynchronizationJourneyTests"
first = {"ServerAcceptanceHubSmokeTests", "OPMLImportJourneyTests"}
items = []
for item in selection:
    name, _, method = item.partition("/")
    if name not in seconds or not re.fullmatch(r"\w+(?:/test\w+)?", item):
        sys.exit(f"unknown journey selector: {item}")
    if method and name in selection:
        sys.exit(f"already selecting all of {name}")
    if name == sync:
        # Each method creates its own account and library. Keep the compaction journeys
        # with the hub smoke so the stopped-store witness sees the compacted history.
        source = (tools.parent / f"AppUITests/{sync}.swift").read_text()
        methods = re.findall(r"\bfunc\s+(test\w+)\s*\(", source)
        if not methods or (method and method not in methods):
            sys.exit(f"cannot find journey: {item}")
        for test in [method] if method else methods:
            compact = test.startswith(("test12", "test13", "test14"))
            items.append((f"{sync}/{test}", compact, seconds[name] / len(methods)))
    else:
        # The OPML refresh document contains lane one's original feed URL.
        items.append((item, name in first, seconds[name]))

lanes = [[] for _ in range(count)]
loads = [0] * count
for item, pinned, duration in sorted(items, key=lambda job: (not job[1], -job[2])):
    index = 0 if pinned else loads.index(min(loads))
    lanes[index].append(item)
    loads[index] += duration

for lane in lanes:
    if lane:
        print(*lane)
