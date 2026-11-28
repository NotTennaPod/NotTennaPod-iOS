"""Tools/checkouts.sh: the one place the tools find the sibling server and web checkouts and the Go toolchain.
Run with `python3 -m unittest discover -s Tools/tests`."""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "checkouts.sh"


class Checkouts(unittest.TestCase):
    def setUp(self):
        self.base = Path(tempfile.mkdtemp(prefix="checkouts-test-")).resolve()
        self.addCleanup(shutil.rmtree, self.base)

    def siblings(self, root: Path) -> Path:
        """Where the siblings of `root` are by the resolver's rule: beside the outermost checkout, the part of the path
        before its first `/.work/`. The temporary folder may itself lie under a checkout's `.work/` (as disposable
        files should); then that checkout is the outermost one."""
        return Path(str(root).split("/.work/")[0]).parent

    def install(self, root: Path) -> Path:
        (root / "Tools").mkdir(parents=True)
        shutil.copy2(SCRIPT, root / "Tools/checkouts.sh")
        return root

    def ask(self, root: Path, what: str, **env) -> str:
        environment = {k: v for k, v in os.environ.items() if not k.startswith("NTP_")}
        environment.update(env)
        result = subprocess.run(["/bin/sh", str(root / "Tools/checkouts.sh"), what], env=environment,
                                capture_output=True, text=True, check=True)
        return result.stdout.strip()

    def test_the_siblings_of_a_checkout(self):
        root = self.install(self.base / "NotTennaPod-iOS")
        parent = self.siblings(root)
        self.assertEqual(self.ask(root, "server"), str(parent / "NotTennaPod-Server"))
        self.assertEqual(self.ask(root, "web"), str(parent / "NotTennaPod-Web"))
        self.assertEqual(self.ask(root, "go"), str(parent / "NotTennaPod-Server/.work/toolchains/go/bin/go"))

    def test_a_worktree_inside_a_checkouts_work_folder_uses_that_checkouts_siblings(self):
        root = self.install(self.base / "NotTennaPod-iOS/.work/some-worktree")
        parent = self.siblings(root)
        self.assertEqual(parent, self.siblings(self.base / "NotTennaPod-iOS"))
        self.assertEqual(self.ask(root, "server"), str(parent / "NotTennaPod-Server"))
        self.assertEqual(self.ask(root, "web"), str(parent / "NotTennaPod-Web"))

    def test_settings_win_and_go_follows_the_configured_server(self):
        root = self.install(self.base / "NotTennaPod-iOS")
        self.assertEqual(self.ask(root, "server", NTP_SERVER_CHECKOUT="/elsewhere/server"), "/elsewhere/server")
        self.assertEqual(self.ask(root, "go", NTP_SERVER_CHECKOUT="/elsewhere/server"),
                         "/elsewhere/server/.work/toolchains/go/bin/go")
        self.assertEqual(self.ask(root, "go", NTP_SERVER_CHECKOUT="/elsewhere/server", NTP_GO="/opt/go/bin/go"),
                         "/opt/go/bin/go")
        self.assertEqual(self.ask(root, "web", NTP_WEB_CHECKOUT="/elsewhere/web"), "/elsewhere/web")
        # A configured path that does not exist is printed as configured, never replaced by a guess.
        self.assertEqual(self.ask(root, "server", NTP_SERVER_CHECKOUT=str(self.base / "missing")), str(self.base / "missing"))
        # An empty setting counts as unset, as `${VAR:-default}` and the tests always treated it.
        self.assertEqual(self.ask(root, "server", NTP_SERVER_CHECKOUT=""), str(self.siblings(root) / "NotTennaPod-Server"))

    def test_an_unknown_question_is_refused(self):
        root = self.install(self.base / "NotTennaPod-iOS")
        result = subprocess.run(["/bin/sh", str(root / "Tools/checkouts.sh"), "elsewhere"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)


if __name__ == "__main__":
    unittest.main()
