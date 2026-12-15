"""A release witness may only read a cleanly stopped hub from the pinned candidate."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class WitnessTests(unittest.TestCase):
    def test_running_or_different_server_is_refused_before_copying(self):
        with tempfile.TemporaryDirectory() as directory:
            hub = Path(directory)
            (hub / "server/data").mkdir(parents=True)
            (hub / "events.jsonl").write_text(json.dumps({"server_commit": "different", "web_commit": "different"}) + "\n")
            output = hub / "witness"
            for stopped in (False, True):
                with self.subTest(stopped=stopped):
                    (hub / "terminal.json").write_text(json.dumps({"quiesced": stopped}))
                    run = subprocess.run([sys.executable, ROOT / "Tools/witness.py", hub, output],
                                         capture_output=True, text=True, timeout=10)
                    self.assertNotEqual(run.returncode, 0)
                    self.assertFalse(output.exists())
