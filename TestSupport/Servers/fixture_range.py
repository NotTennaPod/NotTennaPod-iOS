"""A single `bytes=` range, and the span its two parts ask of the media (the gpodder.net and Nextcloud fixtures)."""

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
