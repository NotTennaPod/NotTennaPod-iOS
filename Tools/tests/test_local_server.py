"""Fixture refreshes can reach the local publisher, never an Android emulator's gateway."""
import errno
from pathlib import Path
import socket
import subprocess
import sys
import unittest


class LocalServerTests(unittest.TestCase):
    def test_only_local_connections(self):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            command = [sys.executable, "-c", """
import socket, sys
with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=2):
    pass
# A second address on the loopback network probes the restriction without sending anything off the Mac.
print(socket.socket().connect_ex(("127.0.0.2", 1)))
""", str(listener.getsockname()[1])]
            run = subprocess.run([Path(__file__).resolve().parents[2] / "TestSupport/Servers/local-server.sh", *command],
                                 capture_output=True, text=True, timeout=5, check=True)
            self.assertEqual(int(run.stdout), errno.EPERM)
