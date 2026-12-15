"""compare_libraries.py: two Android databases of one library compare equal whatever their IDs, and
unequal when Android would show something else, including only the order of tied rows. Run with
`python3 -m unittest discover -s Tools/tests`."""

import contextlib
import io
import json
import os
import shutil
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CHECKER = ROOT / "TestSupport" / "BackupChecker"
sys.path.insert(0, str(CHECKER))
import compare_libraries as C  # noqa: E402
import make_tie_fixture  # noqa: E402

RESTORE = ROOT / "TestSupport" / "Data" / "database-restore"
ANDROID = sorted((RESTORE / "android-3.12.1").glob("*.db"))
UPGRADED = sorted((RESTORE / "android-3.12.1-upgraded").glob("*.db"))
TIES = ROOT / "TestSupport" / "Data" / "list-tie-order"
TIE_FIXTURE = TIES / "tie-fixture.db"
ANDROID_ORDER = TIES / "android-3.12.1-order.json"
PARITY = RESTORE / "android-3.12.1" / "emulator-parity-library.db"


def renumber(src, dst, feed=lambda i: i, item=lambda i: i, media=lambda i: i):
    """Copies an Android database with its feed, item and media IDs mapped, every reference with them."""
    shutil.copyfile(src, dst)
    db = sqlite3.connect(dst)
    columns = {"Feeds": {"id": feed}, "FeedItems": {"id": item, "feed": feed},
               "FeedMedia": {"id": media, "feeditem": item}, "Queue": {"feeditem": item, "feed": feed},
               "Favorites": {"feeditem": item, "feed": feed}, "SimpleChapters": {"feeditem": item}}
    with db:
        for table, maps in columns.items():
            names = [r[1] for r in db.execute(f'PRAGMA table_info("{table}")')]
            rows = db.execute(f'SELECT * FROM "{table}"').fetchall()
            db.execute(f'DELETE FROM "{table}"')
            for row in rows:
                row = [maps[n](v) if n in maps and v is not None else v for n, v in zip(names, row)]
                db.execute(f'INSERT INTO "{table}" VALUES ({",".join("?" * len(row))})', row)
        names = [r[1] for r in db.execute('PRAGMA table_info("DownloadLog")')]
        rows = db.execute('SELECT * FROM DownloadLog').fetchall()
        db.execute('DELETE FROM DownloadLog')
        for row in rows:
            row = dict(zip(names, row))
            if row["feedfile"] is not None:
                row["feedfile"] = {0: feed, 2: media}.get(row["feedfile_type"], lambda i: i)(row["feedfile"])
            db.execute(f'INSERT INTO DownloadLog VALUES ({",".join("?" * len(names))})', [row[n] for n in names])
    db.close()


def edit(path, *statements):
    db = sqlite3.connect(path)
    with db:
        for s in statements:
            db.execute(*s) if isinstance(s, tuple) else db.execute(s)
    db.close()


def sidecar(path, db_path, units=(), never_dated=()):
    """A roles sidecar for db_path: every row an episode except units {unit id: episode id}."""
    db = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    ids = [r[0] for r in db.execute("SELECT id FROM FeedItems ORDER BY id")]
    db.close()
    units = dict(units)
    items = []
    for i in ids:
        if i in units:
            items.append({"id": i, "role": "unit", "episode": units[i]})
        else:
            e = {"id": i, "role": "episode"}
            if i in never_dated:
                e["never_dated"] = True
            items.append(e)
    Path(path).write_text(json.dumps({"items": items}))
    return str(path)


def run_main(*args):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        try:
            code = C.main([str(a) for a in args])
        except SystemExit as exit_:
            code = exit_.code
    return code, out.getvalue() + err.getvalue()


def tied_pair(path, same_feed):
    """Two items with the same pubDate and different labels, in one feed or in two subscribed feeds:
    (item, its feed, item, its feed)."""
    db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    row = db.execute(
        "SELECT a.id, a.feed, b.id, b.feed FROM FeedItems a JOIN FeedItems b ON a.pubDate = b.pubDate AND a.id < b.id "
        "JOIN Feeds fa ON fa.id = a.feed JOIN Feeds fb ON fb.id = b.feed "
        "WHERE (a.feed = b.feed) = ? AND fa.state = 0 AND fb.state = 0 AND coalesce(fa.sort_order, '') IN ('', '2', '11') "
        "AND (a.title IS NOT b.title OR a.item_identifier IS NOT b.item_identifier) ORDER BY a.id, b.id LIMIT 1",
        (1 if same_feed else 0,)).fetchone()
    db.close()
    assert row, f"{path} has no tied pair"
    return row


class Case(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="compare-libraries-"))
        self.addCleanup(shutil.rmtree, self.dir)

    def compare(self, left, right, left_roles=None, right_roles=None, ignore=()):
        return C.compare(str(left), str(right), left_roles, right_roles, list(ignore))[1]


class RenumberedFixturesAreEqual(Case):
    def test_every_round_trip_fixture_equals_a_copy_with_other_ids(self):
        self.assertTrue(ANDROID and UPGRADED)
        for src in ANDROID + UPGRADED:
            with self.subTest(src.name):
                dst = self.dir / src.name
                renumber(src, dst, feed=lambda i: i + 50, item=lambda i: 3 * i + 1000, media=lambda i: 2 * i + 7)
                db = sqlite3.connect(dst)
                self.assertNotIn(db.execute("SELECT min(id) FROM FeedItems").fetchone()[0], (None, 1))
                db.close()
                self.assertEqual(self.compare(src, dst), [])

    def test_a_changed_value_differs(self):
        dst = self.dir / "changed.db"
        renumber(PARITY, dst, item=lambda i: i + 500)
        edit(dst, "UPDATE FeedMedia SET position = position + 1000 WHERE id = (SELECT min(id) FROM FeedMedia)")
        diffs = self.compare(PARITY, dst)
        self.assertTrue(any(p.endswith("/media/position") for p, _, _ in diffs), diffs)


class TieOrder(Case):
    def test_swapping_two_tied_items_ids_fails_on_order_alone(self):
        a, _, b, _ = tied_pair(TIE_FIXTURE, same_feed=True)
        dst = self.dir / "swapped.db"
        renumber(TIE_FIXTURE, dst, item=lambda i: {a: b, b: a}.get(i, i))
        self.assertEqual(self.compare(TIE_FIXTURE, TIE_FIXTURE), [])
        diffs = self.compare(TIE_FIXTURE, dst)
        self.assertTrue(diffs)
        self.assertTrue(all(p.startswith("/lists/") and "/order[" in p for p, _, _ in diffs), diffs)

    def test_swapping_the_feeds_of_tied_items_fails_on_order_alone(self):
        """In the round-trip fixtures equal dates meet across feeds, where Episodes completes ties by feed."""
        _, fa, _, fb = tied_pair(PARITY, same_feed=False)
        dst = self.dir / "swapped-feeds.db"
        renumber(PARITY, dst, feed=lambda i: {fa: fb, fb: fa}.get(i, i))
        diffs = self.compare(PARITY, dst)
        self.assertTrue(any(p.startswith("/lists/episodes/order[") for p, _, _ in diffs), diffs)
        self.assertTrue(all(p.startswith("/lists/") and "/order[" in p for p, _, _ in diffs), diffs)
        code, out = run_main(PARITY, dst, "--left-android-made", "--right-android-made",
                             "--ignore", "device-only", "D1", "ids")
        self.assertEqual(code, 1, out)

    def test_the_fixture_has_ties_in_every_list(self):
        state = C.N.normalize(str(TIE_FIXTURE))["state"]
        db = sqlite3.connect(f"file:{TIE_FIXTURE}?mode=ro", uri=True)
        table = C.load_tie_order()
        used = set()
        for name, key, sql, _, _ in C.list_queries(state, False):
            used.add(key)
            if name == "queue":
                continue
            rows, _ = C.run_list(db, sql, table[key])
            terms = C.order_terms(sql)
            values = [tuple(C._fold_nocase(r[c]) for c, _ in terms) for r in rows]
            with self.subTest(name):
                self.assertTrue(any(values[i] == values[i + 1] for i in range(len(values) - 1)), name)
        db.close()
        self.assertEqual(used, set(table), "every entry is used by a list of the fixture, and only those")

    def test_each_entry_gives_the_recorded_order_on_the_fixture(self):
        """An unverified entry must agree with this SQLite's verbatim query on the tie fixture; a verified
        one with Android's recorded order of it."""
        doc = json.loads((CHECKER / "android_tie_order.json").read_text())
        table = doc["queries"]
        android = json.loads(ANDROID_ORDER.read_text())["lists"] if ANDROID_ORDER.exists() else {}
        state = C.N.normalize(str(TIE_FIXTURE))["state"]
        db = sqlite3.connect(f"file:{TIE_FIXTURE}?mode=ro", uri=True)
        for name, key, sql, _, _ in C.list_queries(state, False):
            entry = table[key]
            with self.subTest(name):
                self.assertEqual(C.order_terms(sql) and sql.rsplit("ORDER BY ", 1)[1].split(" LIMIT ")[0],
                                 entry["order_by"] if entry["order_by"] != "Queue.id" else None)
                ordered, raw = C.run_list(db, sql, entry)
                column = "feed_id" if name == "feeds" else "item_id"
                got = [r[column] for r in ordered]
                if entry["status"] == "verified":
                    self.assertEqual(got, android[name])
                else:
                    self.assertEqual(entry["status"], "unverified")
                    self.assertEqual(got, [r[column] for r in raw])
        db.close()

    def test_a_list_without_an_entry_is_an_error(self):
        doc = json.loads((CHECKER / "android_tie_order.json").read_text())
        del doc["queries"]["history"]
        table = self.dir / "table.json"
        table.write_text(json.dumps(doc))
        code, out = run_main(PARITY, PARITY, "--left-android-made", "--right-android-made", "--tie-order", table)
        self.assertEqual(code, 2, out)
        self.assertIn("no tie-order entry 'history'", out)

    def test_the_fixture_is_what_the_generator_writes(self):
        fresh = self.dir / "fresh.db"
        make_tie_fixture.write(str(fresh))

        def content(path):
            db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
            out = {"user_version": db.execute("PRAGMA user_version").fetchone()[0],
                   "schema": db.execute("SELECT type, name, sql FROM sqlite_master ORDER BY name").fetchall()}
            for (t,) in db.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall():
                out[t] = db.execute(f'SELECT * FROM "{t}" ORDER BY rowid').fetchall()
            db.close()
            return out
        self.assertEqual(content(TIE_FIXTURE), content(fresh))
        self.assertEqual(content(TIE_FIXTURE)["user_version"], 3110000)


class Roles(Case):
    def test_a_missing_roles_argument_is_an_error(self):
        for args in ([], ["--left-android-made"], ["--right-android-made"],
                     ["--left-android-made", "--left-roles", "x.json", "--right-android-made"]):
            with self.subTest(args):
                code, out = run_main(PARITY, PARITY, *args)
                self.assertEqual(code, 2, out)

    def test_a_sidecar_must_list_every_row_once(self):
        roles = self.dir / "roles.json"
        sidecar(roles, PARITY)
        data = json.loads(roles.read_text())
        for name, items in (("missing", data["items"][1:]), ("twice", data["items"] + data["items"][:1]),
                            ("absent id", data["items"] + [{"id": 99999, "role": "episode"}]),
                            ("unknown role", [dict(data["items"][0], role="chapter")] + data["items"][1:])):
            with self.subTest(name):
                roles.write_text(json.dumps({"items": items}))
                code, out = run_main(PARITY, PARITY, "--left-roles", roles, "--right-android-made")
                self.assertEqual(code, 2, out)

    def _with_unit(self):
        """A copy of the parity library in which one episode has a statistics unit row."""
        dst = self.dir / "unit.db"
        shutil.copyfile(PARITY, dst)
        db = sqlite3.connect(dst)
        episode = db.execute("SELECT feeditem FROM FeedMedia WHERE download_url IS NOT NULL ORDER BY id LIMIT 1").fetchone()[0]
        unit = db.execute("SELECT max(id) + 1 FROM FeedItems").fetchone()[0]
        with db:
            db.execute("INSERT INTO FeedItems (id, title, pubDate, read, link, feed, has_simple_chapters, item_identifier, "
                       "auto_download) SELECT ?, title, pubDate, 1, link, feed, 0, item_identifier, 0 FROM FeedItems "
                       "WHERE id = ?", (unit, episode))
            db.execute("INSERT INTO FeedMedia (id, duration, download_url, downloaded, position, filesize, mime_type, "
                       "playback_completion_date, feeditem, played_duration, has_embedded_picture, last_played_time) "
                       "SELECT (SELECT max(id) + 1 FROM FeedMedia), 1000, download_url, 0, 0, 0, mime_type, 5, ?, 900, 0, 6 "
                       "FROM FeedMedia WHERE feeditem = ?", (unit, episode))
        db.close()
        return dst, unit, episode

    def test_roles_decide_which_rows_are_units(self):
        dst, unit, episode = self._with_unit()
        roles = sidecar(self.dir / "unit-roles.json", dst, units={unit: episode})
        self.assertEqual(self.compare(dst, dst, roles, roles), [])
        moved = self.dir / "moved.db"
        renumber(dst, moved, item=lambda i: i + 300, media=lambda i: i + 300)
        moved_roles = sidecar(self.dir / "moved-roles.json", moved, units={unit + 300: episode + 300})
        self.assertEqual(self.compare(dst, moved, roles, moved_roles), [])
        self.assertTrue(self.compare(dst, dst, roles, None))
        side = C.Side(str(dst), roles, [])
        self.assertEqual(side.dated_label[str(unit)][0][1], "unit")
        self.assertEqual(side.dated_label[str(episode)][0][1], "episode")
        code, out = run_main(dst, dst, "--left-roles", roles, "--right-android-made")
        self.assertEqual(code, 1, out)

    def test_a_unit_must_name_an_episode_of_its_feed(self):
        dst, unit, episode = self._with_unit()
        db = sqlite3.connect(dst)
        other = db.execute("SELECT id FROM FeedItems WHERE feed != (SELECT feed FROM FeedItems WHERE id = ?) LIMIT 1",
                           (episode,)).fetchone()[0]
        db.close()
        for name, units in (("another feed", {unit: other}), ("a unit", {unit: unit}), ("no row", {unit: 99999})):
            with self.subTest(name):
                roles = sidecar(self.dir / "bad.json", dst, units=units)
                code, out = run_main(dst, dst, "--left-roles", roles, "--right-roles", roles)
                self.assertEqual(code, 2, out)


class NamedIgnoreSets(Case):
    def test_device_only_covers_the_device_columns_and_nothing_else(self):
        dst = self.dir / "device.db"
        renumber(PARITY, dst, item=lambda i: i + 200)
        edit(dst, "UPDATE Feeds SET feed_playback_speed = 1.5, tags = 'News', custom_title = 'Mine', "
                  "hide = 'unplayed', sort_order = '3', auto_delete_action = 1, file_url = NULL, downloaded = 0",
             "UPDATE FeedItems SET auto_download = 0", "DELETE FROM DownloadLog")
        self.assertTrue(self.compare(PARITY, dst))
        self.assertEqual(self.compare(PARITY, dst, ignore=["device-only"]), [])
        edit(dst, "UPDATE Feeds SET keep_updated = 1 - keep_updated WHERE id = (SELECT min(id) FROM Feeds)")
        diffs = self.compare(PARITY, dst, ignore=["device-only", "D1", "ids", "never-dated"])
        self.assertEqual([p.rsplit("/", 1)[1] for p, _, _ in diffs], ["keep_updated"])

    def test_d1_covers_downloads_and_the_downloads_list(self):
        dst = self.dir / "d1.db"
        renumber(PARITY, dst, media=lambda i: i + 900)
        edit(dst, "UPDATE FeedMedia SET downloaded = 0, file_url = NULL, has_embedded_picture = 0")
        diffs = self.compare(PARITY, dst)
        self.assertTrue(any(p.startswith("/lists/downloads") for p, _, _ in diffs), diffs)
        self.assertEqual(self.compare(PARITY, dst, ignore=["D1"]), [])

    def test_never_dated_sets_aside_only_dates_both_files_mark(self):
        a, _, b, _ = tied_pair(PARITY, same_feed=False)
        dst = self.dir / "dated.db"
        renumber(PARITY, dst, item=lambda i: i + 100)
        edit(dst, ("UPDATE FeedItems SET pubDate = 0 WHERE id = ?", (a + 100,)))
        left = sidecar(self.dir / "left.json", PARITY, never_dated={a})
        right = sidecar(self.dir / "right.json", dst, never_dated={a + 100})
        self.assertTrue(self.compare(PARITY, dst, left, right))
        self.assertEqual(self.compare(PARITY, dst, left, right, ["never-dated"]), [])
        one_side = sidecar(self.dir / "one.json", dst)
        self.assertTrue(self.compare(PARITY, dst, left, one_side, ["never-dated"]))
        edit(dst, ("UPDATE FeedItems SET pubDate = pubDate + 1 WHERE id = ?", (b + 100,)))
        self.assertTrue(self.compare(PARITY, dst, left, right, ["never-dated"]))

    def test_d1_keeps_a_download_filtered_lists_sort_and_other_conditions(self):
        """Feed 4 shows downloaded episodes sorted by title; two of its equal-title rows, both
        downloaded, trade IDs (their dates differ, so only the title-sorted list changes)."""
        left = self.dir / "title-sorted.db"
        shutil.copyfile(TIE_FIXTURE, left)
        edit(left, "UPDATE Feeds SET hide = 'downloaded', sort_order = '3' WHERE id = 4",
             "UPDATE FeedItems SET pubDate = pubDate + id * 1000 WHERE feed = 4")
        db = sqlite3.connect(f"file:{left}?mode=ro", uri=True)
        self.assertEqual(db.execute("SELECT count(DISTINCT title), min(downloaded > 0) FROM FeedItems JOIN FeedMedia "
                                    "ON FeedMedia.feeditem = FeedItems.id WHERE FeedItems.id IN (19, 42)").fetchone(),
                         (1, 1))
        db.close()
        swapped = self.dir / "swapped.db"
        renumber(left, swapped, item=lambda i: {19: 42, 42: 19}.get(i, i))
        for ignore in ([], ["D1"]):
            with self.subTest(ignore=ignore):
                diffs = self.compare(left, swapped, ignore=ignore)
                self.assertTrue(diffs)
                self.assertTrue(all(p.startswith("/lists/feed_episodes[") and "/order[" in p for p, _, _ in diffs),
                                diffs)
        undownloaded = self.dir / "undownloaded.db"
        renumber(left, undownloaded, item=lambda i: 3 * i + 1000, media=lambda i: 2 * i + 7)
        edit(undownloaded, "UPDATE FeedMedia SET downloaded = 1 - (downloaded > 0) WHERE feeditem IN "
                           "(SELECT id FROM FeedItems WHERE feed = 4)")
        self.assertTrue(self.compare(left, undownloaded))
        self.assertEqual(self.compare(left, undownloaded, ignore=["D1"]), [])

    def test_an_unknown_ignore_set_is_an_error(self):
        for name in ("FeedMedia.position", "order", "roles", "anomalies"):
            with self.subTest(name):
                code, out = run_main(PARITY, PARITY, "--left-android-made", "--right-android-made", "--ignore", name)
                self.assertEqual(code, 2, out)


class DuplicateLabels(Case):
    def _twins(self):
        """The tie fixture with items 19 and 42 (feed 4) sharing one label: same GUID, title, date and
        media URL. 19 is half played; 42 is not. Only 19 is queued."""
        path = self.dir / "twins.db"
        shutil.copyfile(TIE_FIXTURE, path)
        edit(path, "UPDATE FeedItems SET title = 'Duplicate', item_identifier = 'dup', pubDate = 1700000000000 "
                   "WHERE id IN (19, 42)",
             "UPDATE FeedMedia SET download_url = 'https://example.com/media/dup.mp3' WHERE feeditem IN (19, 42)",
             "UPDATE FeedMedia SET position = 120000 WHERE feeditem = 19",
             "UPDATE FeedMedia SET position = 0 WHERE feeditem = 42",
             "DELETE FROM Queue", "INSERT INTO Queue VALUES (0, 19, 4)")
        side = C.Side(str(path), None, [])
        self.assertEqual(side.dated_label["19"], side.dated_label["42"])
        return path

    def test_a_reference_keeps_naming_its_row(self):
        left = self._twins()
        cases = {"queue": ["UPDATE Queue SET feeditem = 42"],
                 "download log": ["INSERT INTO DownloadLog VALUES (1, (SELECT id FROM FeedMedia WHERE feeditem = {}), "
                                  "2, 0, 1, 1700000000000, '', 'Duplicate')"]}
        for name, statements in cases.items():
            with self.subTest(name):
                a, b = self.dir / f"{name}-a.db", self.dir / f"{name}-b.db"
                shutil.copyfile(left, a)
                shutil.copyfile(left, b)
                edit(a, *[s.format(19) for s in statements if "{}" in s])
                edit(b, *[s.format(42) for s in statements])
                self.assertTrue(self.compare(a, b))
                renumbered = self.dir / f"{name}-renumbered.db"
                renumber(a, renumbered, feed=lambda i: i + 50, item=lambda i: 3 * i + 1000, media=lambda i: 2 * i + 7)
                self.assertEqual(self.compare(a, renumbered), [])

    def test_a_unit_keeps_naming_its_episode(self):
        left = self._twins()
        edit(left, "INSERT INTO FeedItems (id, title, pubDate, read, link, feed, has_simple_chapters, item_identifier, "
                   "auto_download) SELECT 500, title, pubDate, 1, link, feed, 0, item_identifier, 0 FROM FeedItems "
                   "WHERE id = 19")
        roles_19 = sidecar(self.dir / "unit-19.json", left, units={500: 19})
        roles_42 = sidecar(self.dir / "unit-42.json", left, units={500: 42})
        self.assertTrue(self.compare(left, left, roles_19, roles_42))
        self.assertEqual(self.compare(left, left, roles_19, roles_19), [])

    def test_rows_equal_in_every_value_are_interchangeable(self):
        left = self._twins()
        edit(left, "DELETE FROM Favorites WHERE feeditem IN (19, 42)",
             "CREATE TEMP TABLE item AS SELECT * FROM FeedItems WHERE id = 19", "UPDATE item SET id = 42",
             "DELETE FROM FeedItems WHERE id = 42", "INSERT INTO FeedItems SELECT * FROM item",
             "CREATE TEMP TABLE media AS SELECT * FROM FeedMedia WHERE feeditem = 19",
             "UPDATE media SET id = (SELECT id FROM FeedMedia WHERE feeditem = 42), feeditem = 42",
             "DELETE FROM FeedMedia WHERE feeditem = 42", "INSERT INTO FeedMedia SELECT * FROM media")
        right = self.dir / "other-twin.db"
        shutil.copyfile(left, right)
        edit(right, "UPDATE Queue SET feeditem = 42")
        self.assertEqual(self.compare(left, right), [])


class ExtraMediaRows(Case):
    def test_a_second_media_rows_listening_is_compared(self):
        """Android's statistics sum every FeedMedia row of an item; normalize presents the first."""
        left = self.dir / "extra.db"
        shutil.copyfile(TIE_FIXTURE, left)
        edit(left, "INSERT INTO FeedMedia SELECT 1000, duration, file_url, download_url, downloaded, position, filesize, "
                   "mime_type, playback_completion_date, feeditem, played_duration, has_embedded_picture, "
                   "last_played_time FROM FeedMedia WHERE id = (SELECT min(id) FROM FeedMedia)")
        renumbered = self.dir / "renumbered.db"
        renumber(left, renumbered, item=lambda i: 3 * i + 1000, media=lambda i: 2 * i + 7)
        self.assertEqual(self.compare(left, renumbered), [])
        for column in ("played_duration", "duration", "last_played_time"):
            with self.subTest(column):
                right = self.dir / f"{column}.db"
                shutil.copyfile(renumbered, right)
                edit(right, f"UPDATE FeedMedia SET {column} = {column} + 600000 WHERE id = 2007")
                diffs = self.compare(left, right)
                self.assertTrue(any(p.endswith(f"#0/extra_media[0]/{column}") for p, _, _ in diffs), diffs)
                self.assertTrue(all(p.endswith(f"/extra_media[0]/{column}") or p.startswith("/lists/")
                                    for p, _, _ in diffs), diffs)


if __name__ == "__main__":
    unittest.main()
