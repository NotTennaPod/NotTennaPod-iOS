"""Byte ranges of the fixture servers (the list-inbox, gpodder.net and Nextcloud fixtures and the hub's publisher), as
the app's seeks and resumed downloads read them: the shared parser's spans, and each server's answer to a range it
serves, one it cannot and a ranged HEAD. How each server splits a malformed range is its own and not pinned here; the
publisher's If-Range is `test_publisher`'s."""

from __future__ import annotations

import importlib.util
import threading
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path

from fixture_range import byte_span, range_spec
from hub.events import EventLog
from hub.publisher import Publisher

from .support import get, raw

SERVERS = Path(__file__).resolve().parents[2]
AGENT = {"User-Agent": "NotTennaPod/3.12.1"}


def load(name: str):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), SERVERS / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ByteSpan(unittest.TestCase):
    def test_the_spans_a_range_asks_of_the_media(self) -> None:
        for (first, last), span in {
            ("0", "9"): (0, 9),  # closed
            ("10", ""): (10, 99),  # open
            ("", "10"): (90, 99),  # suffix
            ("", "1000"): (0, 99),  # a suffix longer than the media
            ("90", "1000"): (90, 99),  # the end clamped
            ("99", "99"): (99, 99),
            ("100", ""): None,  # starts at the end
            ("105", "110"): None,  # past it
            ("", "0"): None,  # a suffix of no bytes
            ("5", "3"): None,  # inverted
            ("a", "3"): None, ("1", "x"): None, ("", "x"): None, ("", ""): None, ("-5", ""): None,  # not numbers
        }.items():
            with self.subTest(first=first, last=last):
                self.assertEqual(byte_span(first, last, 100), span)

    def test_a_single_bytes_range_only(self) -> None:
        self.assertEqual(range_spec("bytes=0-9"), "0-9")
        self.assertEqual(range_spec("bytes=-10"), "-10")
        self.assertIsNone(range_spec("bytes=0-1,3-4"))  # several ranges
        self.assertIsNone(range_spec("items=0-1"))  # another unit


class FixtureRanges(unittest.TestCase):
    """For each server: a range it serves (closed, and open as a resume asks) is a 206 with exactly those bytes, their
    Content-Range and Content-Length; one past the end is a 416 that gives the total length; a ranged HEAD has the
    GET's headers and no body."""

    def serve(self, module, setup=lambda server: None) -> int:
        server = ThreadingHTTPServer(("127.0.0.1", 0), module.Handler)
        server.daemon_threads = True
        setup(server)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server.server_address[1]

    def fetch(self, port: int, path: str, method: str = "GET", **headers) -> tuple[int, dict, bytes]:
        outcome, data = raw(port, get(path, method, headers={**AGENT, **headers}))
        self.assertEqual(outcome, "answer", path)
        head, _, body = data.partition(b"\r\n\r\n")
        lines = head.decode().split("\r\n")
        fields = {line.split(":", 1)[0].lower(): line.split(":", 1)[1].strip() for line in lines[1:]}
        return int(lines[0].split(" ")[1]), fields, body

    def check(self, port: int, path: str, media: bytes) -> None:
        size = len(media)
        for wanted, start, end in (("bytes=10-19", 10, 19), (f"bytes={size - 100}-", size - 100, size - 1)):
            with self.subTest(range=wanted):
                status, headers, body = self.fetch(port, path, Range=wanted)
                expected = (206, f"bytes {start}-{end}/{size}", str(end - start + 1), media[start:end + 1])
                self.assertEqual((status, headers.get("content-range"), headers.get("content-length"), body), expected)
                status, headers, body = self.fetch(port, path, "HEAD", Range=wanted)
                self.assertEqual((status, headers.get("content-range"), headers.get("content-length"), body),
                                 expected[:3] + (b"",))
        status, headers, body = self.fetch(port, path, Range=f"bytes={size}-")
        self.assertEqual((status, headers.get("content-range"), body), (416, f"bytes */{size}", b""))

    def test_the_list_inbox_fixture(self) -> None:
        inbox = load("serve-list-inbox-fixture")
        media = inbox.validate_media(inbox.MEDIA_PATH)

        def configure(server):
            server.media_bytes = media
            server.media_base_url = "http://127.0.0.1"
        self.check(self.serve(inbox, configure), "/media.wav?episode=1", media)

    def test_the_gpodder_net_fixture(self) -> None:
        sync = load("serve-synchronization-fixture")
        self.check(self.serve(sync), "/media/range-user.mp3", sync.MEDIA_PATH.read_bytes())

    def test_the_nextcloud_fixture(self) -> None:
        nextcloud = load("serve-nextcloud-fixture")
        self.check(self.serve(nextcloud), "/cloud/range-user/sync-60sec.mp3", nextcloud.MEDIA_PATH.read_bytes())

    def test_the_publisher(self) -> None:
        publisher = Publisher(EventLog(), 0)
        publisher.start()
        self.addCleanup(publisher.stop)
        _, _, feed = self.fetch(publisher.port, "/feeds/daily.xml")
        path = feed.decode().split('url="', 1)[1].split('"', 1)[0].split(str(publisher.port), 1)[1]
        status, _, media = self.fetch(publisher.port, path)
        self.assertEqual(status, 200)
        self.check(publisher.port, path, media)


if __name__ == "__main__":
    unittest.main()
