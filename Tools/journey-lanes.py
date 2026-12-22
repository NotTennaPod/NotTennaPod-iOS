#!/usr/bin/env python3
"""Spreads the UI journeys over the test iPhones: one line of selectors per phone, the longest journeys first.

Only the journeys much longer than an average one are listed, with their measured seconds.
"""
from pathlib import Path
import re
import sys

SECONDS = {
    "testTheWidgetShowsTheEpisodeAndItsButtonsControlThePlayer": 200,
    "testReplaceLibraryAndItsUndoLoseNothing": 90,
    "testSigningInAndOutNeverLosesEitherLibrary": 75,
    "testChangesAndListeningGoBothWays": 65,
    "testAnEmptyAccountANewPasswordAndTheLibraryLeftBehind": 65,
    "testTheControlCenterControlTogglesPlayback": 60,
}
AVERAGE = 32

phones, chosen = int(sys.argv[1]), sys.argv[2:]
journeys = []
for file in sorted((Path(__file__).resolve().parents[1] / "AppUITests").glob("*JourneyTests.swift")):
    journeys += [f"{file.stem}/{name}" for name in re.findall(r"\bfunc (test\w+)\(", file.read_text())]
for selector in chosen:
    if not any(journey == selector or journey.startswith(selector + "/") for journey in journeys):
        sys.exit(f"no journey {selector}")
selected = [j for j in journeys if not chosen or any(j == s or j.startswith(s + "/") for s in chosen)]
lanes = [[] for _ in range(phones)]


def load(lane):
    return sum(SECONDS.get(journey.split("/")[1], AVERAGE) for journey in lane)


for journey in sorted(selected, key=lambda journey: -load([journey])):
    min(lanes, key=load).append(journey)
print(*(" ".join(lane) for lane in lanes if lane), sep="\n")
