"""Real journey selectors must run once, even with the serial fallback."""
from pathlib import Path
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
SYNC = "ServerSynchronizationJourneyTests"


def lanes(count, *selection):
    lines = subprocess.check_output(["python3", "Tools/journey-lanes.py", str(count), *selection],
                                    cwd=ROOT, text=True).splitlines()
    return [line.split() for line in lines]


class JourneyLanes(unittest.TestCase):
    def test_every_journey_runs_once_and_compaction_stays_with_the_witness(self):
        classes = [line.split()[0] for line in (ROOT / "Tools/journey-seconds.txt").read_text().splitlines()]
        classes.remove(SYNC)
        source = (ROOT / f"AppUITests/{SYNC}.swift").read_text()
        methods = [f"{SYNC}/{name}" for name in re.findall(r"func\s+(test\w+)", source)]
        for count in range(1, 5):
            with self.subTest(lanes=count):
                plan = lanes(count, *classes, SYNC)
                self.assertEqual(len(plan), count)
                self.assertCountEqual(sum(plan, []), classes + methods)
                self.assertIn("ServerAcceptanceHubSmokeTests", plan[0])
                self.assertIn("OPMLImportJourneyTests", plan[0])
                for selector in methods:
                    if selector.startswith(tuple(f"{SYNC}/test{i}" for i in (12, 13, 14))):
                        self.assertIn(selector, plan[0])
                for lane in plan:
                    self.assertTrue(set(lane).intersection(methods))

    def test_exact_method_and_class_are_not_expanded_into_other_tests(self):
        method = f"{SYNC}/test14UseTheServersLibraryDiscardsTheListedChange"
        self.assertEqual(lanes(4, method), [[method]])
        self.assertEqual(lanes(4, "ApplicationPlaybackTests"), [["ApplicationPlaybackTests"]])
        self.assertEqual(len(lanes(4, SYNC)), 4)
