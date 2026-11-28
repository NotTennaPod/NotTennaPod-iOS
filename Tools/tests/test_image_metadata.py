"""Shipped PNGs carry no text, time or EXIF metadata: such chunks can hold editing dates with a local offset, tool
and author names, or camera data, and the app needs none of them. Pixels and colour (`iCCP`, `gAMA`, `cHRM`, `sRGB`)
stay. Run with `python3 -m unittest discover -s Tools/tests`."""

import struct
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SHIPPED = ("App", "Widget", "WidgetShared", "ShareExtension")
METADATA = {b"tEXt", b"zTXt", b"iTXt", b"tIME", b"eXIf"}


def chunk_types(data: bytes) -> list[bytes]:
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG")
    kinds, offset = [], 8
    while offset < len(data):
        length, = struct.unpack(">I", data[offset:offset + 4])
        kinds.append(data[offset + 4:offset + 8])
        offset += 12 + length
    return kinds


class ShippedImageMetadata(unittest.TestCase):
    def test_no_shipped_png_carries_text_time_or_exif_chunks(self):
        listed = subprocess.run(["git", "ls-files", "-z", "--", *[f"{folder}/*.png" for folder in SHIPPED]],
                                cwd=ROOT, capture_output=True, check=True).stdout.split(b"\0")
        paths = [ROOT / name.decode() for name in listed if name]
        self.assertTrue(paths, "no shipped PNG found")
        found = {}
        for path in paths:
            carried = sorted({kind.decode() for kind in chunk_types(path.read_bytes())} & {k.decode() for k in METADATA})
            if carried:
                found[str(path.relative_to(ROOT))] = carried
        self.assertEqual(found, {})

    def test_the_reader_finds_metadata_chunks(self):
        def chunk(kind: bytes, body: bytes) -> bytes:
            return struct.pack(">I", len(body)) + kind + body + b"\0\0\0\0"
        png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", bytes(13)) + chunk(b"tIME", bytes(7)) + chunk(b"IEND", b"")
        self.assertEqual(set(chunk_types(png)) & METADATA, {b"tIME"})


if __name__ == "__main__":
    unittest.main()
