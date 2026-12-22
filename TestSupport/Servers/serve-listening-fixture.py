"""Serves `TestSupport/Media/listening` as it is. Run from the repository root (Tools/test-fixtures.py does)."""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

from fixture_ports import PORTS

ThreadingHTTPServer(("127.0.0.1", PORTS["listening"]), partial(SimpleHTTPRequestHandler, directory="TestSupport/Media/listening")).serve_forever()
