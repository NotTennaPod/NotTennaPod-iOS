"""The checks keep their promises: a run past its limit is stopped, fails and names its slowest tests, and nothing runs on
what failed."""
import contextlib
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import check  # noqa: E402


class Limits(unittest.TestCase):
    def run_check(self, rows, limit):
        with tempfile.TemporaryDirectory() as root, mock.patch.object(check, "ROOT", Path(root)), \
                mock.patch.dict(check.LIMITS, change=limit), contextlib.redirect_stdout(io.StringIO()) as printed:
            return check.Check("change", rows).run(), printed.getvalue()

    def test_a_run_past_its_limit_is_stopped_and_names_the_slowest(self):
        code, printed = self.run_check([check.Row("slow", "echo '    12.5 s  aSlowTest'; sleep 61.7 & wait", 1)], 1)
        self.assertEqual(code, 1)
        for text in ("aSlowTest", "slow (stopped)", "over its limit"):
            self.assertIn(text, printed)

    def test_nothing_runs_on_what_failed_and_a_quiet_row_runs_alone(self):
        rows = [check.Row("build", "exit 3", 1), check.Row("tests", "echo ran", 1, ["build"]), check.Row("other", "sleep 0.5", 1),
                check.Row("quiet", "true", 1, quiet=True)]
        code, printed = self.run_check(rows, 30)
        self.assertEqual(code, 1)
        self.assertIn("tests (not run)", printed)
        self.assertLess(printed.index("other passed"), printed.index("quiet ..."))
        self.assertEqual(self.run_check([check.Row("only", "true", 1)], 30)[0], 0)


if __name__ == "__main__":
    unittest.main()
