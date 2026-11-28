"""Tools/process_groups.py: the group scan and the wait the validation lock and the hub share.
Run with `python3 -m unittest discover -s Tools/tests`."""

import os
import signal
import subprocess
import sys
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from process_groups import group_members, wait_until_gone  # noqa: E402


class ProcessGroups(unittest.TestCase):
    def test_members_of_a_live_group_then_none_once_it_ended(self):
        process = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"], start_new_session=True)
        self.addCleanup(lambda: process.poll() is None and process.kill())
        self.assertEqual(group_members(process.pid), [process.pid])
        os.killpg(process.pid, signal.SIGTERM)
        self.assertEqual(wait_until_gone(lambda: [m for m in group_members(process.pid) if process.poll() is None], 5), [])
        process.wait(timeout=5)
        self.assertEqual(group_members(process.pid), [])

    def test_wait_returns_what_is_left_at_its_deadline(self):
        start = time.monotonic()
        self.assertEqual(wait_until_gone(lambda: [42], 0.1), [42])
        self.assertGreaterEqual(time.monotonic() - start, 0.1)
        calls = iter([[1], [1], []])
        self.assertEqual(wait_until_gone(lambda: next(calls), 5), [])


if __name__ == "__main__":
    unittest.main()
