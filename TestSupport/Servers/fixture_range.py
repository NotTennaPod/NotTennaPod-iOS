"""What the fixture servers' byte-range parsing has in common (the list-inbox, gpodder.net and Nextcloud fixtures and
the hub's publisher): a single `bytes=` range, and the span its two parts ask of the media. How each server splits the
range into those parts is its own and stays with it: the publisher reads `bytes=N` as `bytes=N-`, the list-inbox
fixture and the publisher trim spaces around the range, the gpodder.net and Nextcloud fixtures do not (a space is then
part of a number, and refused). `hub/tests/test_fixture_ranges.py` checks the spans and each server's answer to a range
it serves, one it cannot and a ranged HEAD."""

from __future__ import annotations


def range_spec(header: str) -> str | None:
    """The range after `bytes=`, or None for another unit or several ranges (the servers answer 416 for None)."""
    if not header.startswith("bytes=") or "," in header:
        return None
    return header[6:]


def byte_span(first: str, last: str, size: int) -> tuple[int, int] | None:
    """The inclusive span of `size` bytes that a range's two parts ask for: `first-last`, `first-` (an empty `last`)
    or the suffix `-last` (an empty `first`). None for a part that is not a number, a suffix of no bytes, an inverted
    range or one that starts past the end."""
    try:
        if first == "":
            suffix = int(last)
            return (max(0, size - suffix), size - 1) if suffix > 0 else None
        start = int(first)
        end = size - 1 if last == "" else int(last)
    except ValueError:
        return None
    if start < 0 or start >= size or end < start:
        return None
    return start, min(end, size - 1)
