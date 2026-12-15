"""Selections passed to Xcode and the methods recorded for a rerun."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class SimulatorSelection(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / "Tools").mkdir()
        (self.root / "docs").mkdir()
        for name in ("test-simulators.sh", "simulator-failures.py"):
            shutil.copy2(ROOT / "Tools" / name, self.root / "Tools")
        (self.root / "docs/TESTING.md").write_text("layout_view MenuTests\nlayout_view ListTests\n")
        products = self.root / ".work/sim-build/Build/Products"
        products.mkdir(parents=True)
        (products / "NotTennaPodViewTests_test.xctestrun").touch()
        self.stub("xcodebuild", """
if [ "$1" = build-for-testing ]; then exit 0; fi
echo "$*" >> calls
while [ "$1" != -resultBundlePath ]; do shift; done
mkdir "$2"
case "$2" in *.layout.xcresult) exit 65;; esac
""")
        self.stub("xcrun", """
case "$4" in
summary) echo '{"devicesAndConfigurations":[{"device":{"deviceName":"phone"},"passedTests":2}]}';;
tests) cat report.json;;
esac
""")

    def stub(self, name, body):
        file = self.root / name
        file.write_text("#!/bin/sh\n" + body)
        file.chmod(0o755)

    def views(self, *selection):
        environment = {**os.environ, "PATH": f"{self.root}:{os.environ['PATH']}"}
        environment.pop("NTP_RUNNER", None)
        return subprocess.run(["Tools/test-simulators.sh", "views", "views.xcresult", "phone", "pad", "duo",
                               "--layout", *selection], cwd=self.root, env=environment, capture_output=True, text=True)

    def test_only_the_failed_method_on_the_affected_device_is_recorded(self):
        method = "MenuTests/drawer(rtl:)"
        report = {"devices": [{"deviceId": d, "deviceName": d} for d in ("pad", "duo")],
                  "testNodes": [{"nodeType": "Test Case", "nodeIdentifier": method, "result": "Failed",
                                 "children": [{"nodeType": "Device", "nodeIdentifier": "duo", "result": "Failed"},
                                              {"nodeType": "Device", "nodeIdentifier": "pad", "result": "Passed"}]},
                                {"nodeType": "Test Case", "nodeIdentifier": "ListTests/order()", "result": "Passed"}]}
        (self.root / "report.json").write_text(json.dumps(report))
        result = self.views("NetworkTests", method, "ListTests")
        self.assertNotEqual(result.returncode, 0)
        calls = (self.root / "calls").read_text().splitlines()
        self.assertEqual(len(calls), 2)
        for call in calls:
            self.assertIn("-only-testing:NotTennaPodViewTests/" + method, call)
            self.assertIn("-only-testing:NotTennaPodViewTests/ListTests", call)
            self.assertEqual("NetworkTests" in call, "name=phone" in call)
        self.assertEqual((self.root / "views.groups").read_text(), method + "\n")
        self.assertEqual((self.root / "views.devices").read_text(), f"duo\t{method}\n")

    def test_phone_only_change_does_not_start_an_unfiltered_layout_run(self):
        result = self.views("NetworkTests/transfer")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = (self.root / "calls").read_text().splitlines()
        self.assertEqual(len(calls), 1)
        self.assertIn("-only-testing:NotTennaPodViewTests/NetworkTests/transfer", calls[0])
        self.assertNotIn("name=pad", calls[0])
        self.assertNotIn("name=duo", calls[0])
