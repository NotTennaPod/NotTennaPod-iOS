#!/usr/bin/env python3
"""Writes the tie fixture: an Android 3.12.1 database whose every list has tied rows.

usage: make_tie_fixture.py OUT.db

Each of compare_libraries.py's list queries meets rows its ORDER BY cannot separate, so the order
Android gives them shows the tie completion that query gets on Android's SQLite. AntennaPod
3.12.1 imports the file (Settings > Database import); the Android checkout's test-only exporter
then records each list's item IDs, the evidence android_tie_order.json is set from.

What it holds:
* One feed per intra-feed sort order (SortOrder codes 1-11 and NULL), and feeds with the episode
  filters found in older Android backups. Each feed has three rows equal in every sort key
  (pubDate, title, duration, filesize, link and completion date) and one row that differs in all
  of them.
* Every feed state: subscribed, archived, not subscribed. Two feed titles equal under NOCASE.
* IDs in both relative orders: item IDs are interleaved across feeds against the feed order, and
  each item's FeedMedia.id runs opposite to its item ID, so an order by item ID, by media ID, by
  feed or by insertion each gives a different list.
* Tied rows that are new (Inbox), favourites, downloaded, in the history and in the queue, in
  each feed state.

The schema is the fresh-install schema of AntennaPod 3.12.1, copied from first-journey-downloaded.db
(a database AntennaPod 3.12.1 made); user_version 3110000; android_metadata en_US.
"""
import os
import sqlite3
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SCHEMA_SOURCE = os.path.join(HERE, "..", "Data", "database-restore", "android-3.12.1",
                             "first-journey-downloaded.db")

DAY = 86_400_000
T = 1_700_000_000_000          # the tied date
H = T + 7 * DAY                # the tied completion date
ALL_KEYS_LATER = 30 * DAY

# (title, state, sort_order, hide). Feed IDs are given in this order; the titles are not in it.
FEEDS = [
    ("ties", 0, None, ""),            # 1  NULL -> the global default
    ("Ties", 0, "1", ""),             # 2  DATE_OLD_NEW; NOCASE-equal title with feed 1
    ("Archived ties", 2, "2", ""),    # 3  DATE_NEW_OLD, archived
    ("Unsubscribed ties", 1, "3", ""),  # 4  EPISODE_TITLE_A_Z, not subscribed
    ("Title Z-A", 0, "4", ""),        # 5
    ("Duration short-long", 0, "5", ""),  # 6
    ("Duration long-short", 0, "6", ""),  # 7
    ("Filename A-Z", 0, "7", ""),     # 8
    ("Filename Z-A", 0, "8", ""),     # 9
    ("Size small-large", 0, "9", ""),  # 10
    ("Size large-small", 0, "10", ""),  # 11
    ("Global default", 0, "11", ""),  # 12
    ("Filter played", 0, None, "played,unplayed,queued,not_downloaded"),  # 13
    ("Filter unplayed downloaded", 0, None, "unplayed,downloaded,not_queued"),  # 14
    ("Filter unplayed", 0, None, "unplayed,not_downloaded"),  # 15
]


def items():
    """Rows (id, feed, tied, read, favourite, downloaded, in history, queue position)."""
    rows = []
    n = len(FEEDS)
    for f in range(1, n + 1):
        # Item IDs interleaved against the feed order: feed f's tied rows are
        # 3n+1-f, n+f and 3n+f... so lower feeds do not have lower IDs.
        ids = [3 * n + 1 - f, n + f, 4 * n + f]
        filt = FEEDS[f - 1][3]
        for k, iid in enumerate(ids):
            # The filtered feeds' rows match their filters (played for "played", unplayed
            # otherwise; queued or not as the filter asks), so each filter leaves the tie whole.
            played = filt.startswith("played")
            read = 1 if played else (-1 if k != 1 else 0)
            downloaded = (k != 2) if "not_downloaded" not in filt else False
            if "downloaded" in filt.split(","):
                downloaded = True
            rows.append({"id": iid, "feed": f, "tied": True, "read": read, "favorite": k != 1,
                         "downloaded": downloaded, "history": True,
                         "queue": "queued" in filt.split(",") or (f in (1, 3, 4) and k == 0)})
        rows.append({"id": 5 * n + f, "feed": f, "tied": False, "read": 1 if filt.startswith("played") else -1,
                     "favorite": True, "downloaded": "not_downloaded" not in filt, "history": True,
                     "queue": "queued" in filt.split(",")})
    return rows


def schema(src):
    db = sqlite3.connect(f"file:{src}?mode=ro&immutable=1", uri=True)
    try:
        return [sql for (sql,) in db.execute(
            "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL AND name != 'sqlite_sequence' ORDER BY rowid")]
    finally:
        db.close()


def write(out):
    if os.path.exists(out):
        os.remove(out)
    ddl = schema(SCHEMA_SOURCE)
    db = sqlite3.connect(out)
    try:
        db.execute("PRAGMA page_size = 4096")
        db.execute("PRAGMA journal_mode = DELETE")
        with db:
            for sql in ddl:
                db.execute(sql)
            db.execute("INSERT INTO android_metadata (locale) VALUES ('en_US')")
            for fid, (title, state, sort, hide) in enumerate(FEEDS, start=1):
                db.execute(
                    "INSERT INTO Feeds (id, title, file_url, download_url, downloaded, link, hide, sort_order, "
                    "tags, state) VALUES (?, ?, NULL, ?, ?, ?, ?, ?, '#root', ?)",
                    (fid, title, f"https://example.com/feed/{fid}.xml", T, f"https://example.com/{fid}",
                     hide, sort, state))
            rows = items()
            media_base = 1000
            queue = sorted((r for r in rows if r["queue"]), key=lambda r: (-r["feed"], r["id"]))
            for r in sorted(rows, key=lambda r: (r["feed"], -r["id"])):  # inserted against ID order
                iid, later = r["id"], (0 if r["tied"] else ALL_KEYS_LATER)
                title = "Same title" if r["tied"] else "Other title"
                db.execute(
                    "INSERT INTO FeedItems (id, title, pubDate, read, link, description, feed, has_simple_chapters, "
                    "item_identifier, auto_download) VALUES (?, ?, ?, ?, ?, NULL, ?, 0, ?, 1)",
                    (iid, title, T + later, r["read"],
                     "https://example.com/same" if r["tied"] else "https://example.com/other",
                     r["feed"], f"guid-{iid}"))
                db.execute(
                    "INSERT INTO FeedMedia (id, duration, file_url, download_url, downloaded, position, filesize, "
                    "mime_type, playback_completion_date, feeditem, played_duration, has_embedded_picture, "
                    "last_played_time) VALUES (?, ?, NULL, ?, ?, 0, ?, 'audio/mpeg', ?, ?, 0, 0, ?)",
                    (media_base - iid, 600_000 + later // 1000, f"https://example.com/media/{iid}.mp3",
                     (T + DAY) if r["downloaded"] else 0, 1_000 + later // 1000,
                     (H + later) if r["history"] else 0, iid, (H + later) if r["history"] else 0))
                if r["favorite"]:
                    db.execute("INSERT INTO Favorites (feeditem, feed) VALUES (?, ?)", (iid, r["feed"]))
            for pos, r in enumerate(queue):
                db.execute("INSERT INTO Queue (id, feeditem, feed) VALUES (?, ?, ?)", (pos, r["id"], r["feed"]))
        db.execute("PRAGMA user_version = 3110000")
        db.execute("VACUUM")
    finally:
        db.close()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__.split("\n\n")[1])
    write(sys.argv[1])
