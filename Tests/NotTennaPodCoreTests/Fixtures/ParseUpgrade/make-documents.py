#!/usr/bin/env python3
"""The feed documents of StandaloneParseUpgradeTests, written as literal bytes.

`record*.xml` are what the earlier version subscribed to and loaded (the recorder read them through that version's parser to
make the stored schema-23 library); the others are what the test's refreshes serve. Run from the repository root:
python3 -I Tests/NotTennaPodCoreTests/Fixtures/ParseUpgrade/make-documents.py
Android's verdict on every document comes from the emulator (`device.jsonl`, written by the device run), never from
either parser.
"""
import email.utils
import hashlib
import os
import sys
from datetime import datetime, timezone

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "documents")
BASE = "https://upgrade.example.invalid"


def day(n, hour=10):
    return email.utils.format_datetime(datetime(2025, 6, n, hour, 0, 0, tzinfo=timezone.utc), usegmt=True)


def item(title, guid=None, link=None, date=None, enclosure=None, description=None, chapters=None, raw_title=False):
    parts = ["<item>"]
    if guid is not None:
        parts.append("<guid isPermaLink=\"false\">%s</guid>" % guid)
    parts.append(title if raw_title else "<title>%s</title>" % title)
    if link is not None:
        parts.append("<link>%s</link>" % link)
    if date is not None:
        parts.append("<pubDate>%s</pubDate>" % date)
    if description is not None:
        parts.append("<description>%s</description>" % description)
    if enclosure is not None:
        parts.append("<enclosure url=\"%s\" length=\"1000\" type=\"audio/mpeg\"/>" % enclosure)
    if chapters is not None:
        parts.append("<psc:chapters version=\"1.2\">%s</psc:chapters>" % "".join(
            "<psc:chapter start=\"%s\" title=\"%s\"/>" % c for c in chapters))
    parts.append("</item>")
    return "".join(parts)


def rss(feed, items, next_page=None, encoding=None, title=None):
    declaration = "<?xml version=\"1.0\"%s?>\n" % (" encoding=\"%s\"" % encoding if encoding else "")
    links = ""
    if next_page:
        links = "<atom:link rel=\"next\" href=\"%s/%s/%s\"/>" % (BASE, feed, next_page)
    return (declaration + "<rss version=\"2.0\" xmlns:atom=\"http://www.w3.org/2005/Atom\" "
            "xmlns:psc=\"http://podlove.org/simple-chapters\"><channel><title>%s</title><link>%s/%s/</link>%s%s</channel></rss>\n"
            % (title or feed, BASE, feed, links, "".join(items)))


DOCS = {}


def doc(feed, name, text, raw=None):
    DOCS["%s/%s.xml" % (feed, name)] = raw if raw is not None else text.encode("utf-8")


def enc(feed):
    return "%s/%s/" % (BASE, feed)


# GUID'd episodes whose title, date, description and chapters differ between the earlier version's parser and the device.
guid_items = [
    item("Tom &amp; Jerry &lt;3", guid="g-lt", date=day(1), description="Plain", enclosure=enc("guid") + "lt.mp3"),
    item("Carriage&#13;return", guid="g-cr", date=day(2), description="Line one&#13;line two", enclosure=enc("guid") + "cr.mp3"),
    item("R&amp;amp;AMP;D", guid="g-amp", date=day(3), description="Tom &amp;amp;AMP; Jerry", enclosure=enc("guid") + "amp.mp3"),
    item("Dated", guid="g-date", date="Thursday, 15 Dec 23 10:00:00 GMT", enclosure=enc("guid") + "date.mp3"),
    item("Chapters none", guid="g-ch-empty", date=day(5), enclosure=enc("guid") + "ch0.mp3",
         chapters=[("0.5d", "A"), ("1:2d", "B")]),
    item("Chapters part", guid="g-ch-partial", date=day(6), enclosure=enc("guid") + "ch1.mp3",
         chapters=[("00:00:00", "Intro"), ("1:2d", "Later")]),
]
for name in ["record", "refresh-1", "refresh-2"]:
    doc("guid", name, rss("guid", guid_items))

# GUID-less episodes with enclosures.
def audio_items(feed):
    u = enc(feed)
    return {
        "b1": item("B1 &lt;3", date=day(1), enclosure=u + "b1.mp3"),
        "tja": item("Tom &amp; Jerry", date=day(2), enclosure=u + "a.mp3"),
        "tjb": item("Tom &amp; Jerry&lt;3", date=day(3), enclosure=u + "b.mp3"),
        "x1": item("X &lt;1", date=day(4), enclosure=u + "x1.mp3"),
        "x2": item("X &lt;2", date=day(5), enclosure=u + "x2.mp3"),
        "amb1": item("Amb one", date=day(6), enclosure=u + "amb.mp3"),
        "amb2": item("Amb two", date=day(7), enclosure=u + "amb.mp3"),
        "amb3": item("Amb three", date=day(8), enclosure=u + "amb.mp3"),
        "new": item("Brand new", date=day(9), enclosure=u + "new.mp3"),
    }


for feed in ["audio", "audio-queue", "audio-auto"]:
    a = audio_items(feed)
    doc(feed, "record", rss(feed, [a[k] for k in ["b1", "tja", "tjb", "x1", "x2", "amb1", "amb2"]]))
    refresh = rss(feed, [a[k] for k in ["new", "amb3", "x2", "x1", "tjb", "tja", "b1"]])
    doc(feed, "refresh-1", refresh)
    doc(feed, "refresh-2", refresh)

# Text-only items in text reconciliation.
t = enc("text")
text = {
    "newest": item("Changed &lt;3", date=day(9)),
    "nil": item("Nil &lt;3"),
    "plain": item("Plain post", date=day(3)),
    "cdata": item("<title><![CDATA[<b>Bold</b> post]]></title>", date=day(4), raw_title=True),
    "twin1": item("Twin", link=t + "twin-1", date=day(5)),
    "twin2": item("Twin", link=t + "twin-2", date=day(6)),
    "linked": item("Linked &lt;3", link=t + "linked", date=day(7)),
    "fresh": item("Fresh audio", date=day(10), enclosure=t + "fresh.mp3"),
}
doc("text", "record", rss("text", [text[k] for k in ["newest", "nil", "plain", "cdata", "twin1", "twin2", "linked"]]))
refresh = rss("text", [text[k] for k in ["fresh", "newest", "linked", "twin2", "cdata", "plain", "nil"]])
doc("text", "refresh-1", refresh)
doc("text", "refresh-2", refresh)

# Every item links to the feed's home page.
h = enc("text-home")
doc("text-home", "record", rss("text-home", [item("Home post", link=h, date=day(3)), item("Home post", link=h, date=day(4))]))
doc("text-home", "refresh-1", rss("text-home", [item("Home post", link=h, date=day(4))]))
doc("text-home", "refresh-2", rss("text-home", [item("Home post", link=h, date=day(4))]))

# A paged feed: page 0 holds GUID'd items, the older page a played text-only item and a GUID-less audio item.
for feed in ["paged-a", "paged-b", "paged-c"]:
    u = enc(feed)
    page0 = rss(feed, [item("P0 two", guid="p0-2", date=day(21), enclosure=u + "p0-2.mp3"),
                       item("P0 one", guid="p0-1", date=day(20), enclosure=u + "p0-1.mp3")], next_page="page1.xml")
    page1 = rss(feed, [item("Older &lt;3", date=day(5), enclosure=u + "older.mp3"), item("I &lt;3 old")])
    doc(feed, "record", page0)
    doc(feed, "record-page1", page1)
    doc(feed, "page0", page0)
    doc(feed, "page1", page1)

# A host omits a legacy item on refresh 1 and returns it on refresh 2.
o = enc("omit")
doc("omit", "record", rss("omit", [item("Stay", date=day(4), enclosure=o + "stay.mp3"), item("Omit &lt;3", date=day(3))]))
doc("omit", "refresh-1", rss("omit", [item("Stay", date=day(4), enclosure=o + "stay.mp3")]))
doc("omit", "refresh-2", rss("omit", [item("Stay", date=day(4), enclosure=o + "stay.mp3"), item("Omit &lt;3", date=day(3))]))

# The returning "I<3 old" (the device's "I") meets an unflagged row A titled "I" (its GUID'd item no longer listed):
# its date nil, equal to A's, different.
for feed, date in [("collide-nil", None), ("collide-equal", day(5)), ("collide-diff", day(8))]:
    a = item("I", guid="a", date=day(5), description="A&apos;s own")
    doc(feed, "record", rss(feed, [a, item("I&lt;3 old", date=date)]))
    doc(feed, "refresh-1", rss(feed, [item("I&lt;3 old", date=date)]))
    doc(feed, "refresh-2", rss(feed, [item("I&lt;3 old", date=date)]))

# A unique date that belongs to a different post.
for feed, title in [("date-post-plain", "Different post"), ("date-post-markup", "Different &lt;3")]:
    doc(feed, "record", rss(feed, [item("Dated &lt;3", date=day(5))]))
    doc(feed, "refresh-1", rss(feed, [item(title, date=day(5))]))
    doc(feed, "refresh-2", rss(feed, [item(title, date=day(5))]))

# A flagged text-only "Trailer" and a genuinely new audio "Trailer".
doc("trailer", "record", rss("trailer", [item("Trailer", date=day(3))]))
for name in ["refresh-1", "refresh-2"]:
    doc("trailer", name, rss("trailer", [item("Trailer", date=day(6), enclosure=enc("trailer") + "c.mp3")]))

# Same-title text-only posts, with an unrelated flagged text-only row, or only an unrelated flagged audio row.
for feed, links, unrelated in [("same-links-text", True, "text"), ("same-plain-text", False, "text"),
                               ("same-links-audio", True, "audio"), ("same-plain-audio", False, "audio")]:
    u = enc(feed)
    old = item("Unrelated &lt;3", date=day(2)) if unrelated == "text" else item("Unrelated audio", date=day(2), enclosure=u + "u.mp3")
    doc(feed, "record", rss(feed, [old]))
    posts = [item("I &lt;3", link=(u + "p2") if links else None, date=day(11), description="Second"),
             item("I &lt;3", link=(u + "p1") if links else None, date=day(10), description="First")]
    doc(feed, "refresh-1", rss(feed, posts))
    doc(feed, "refresh-2", rss(feed, posts))

# Decoding invariance: literal bytes. A carries the device's decoding of the bytes, B the earlier version's.
# encoding, the title's bytes, the device's decoding (stored A), the earlier version's decoding (stored B). The recorder checked
# B against that version; the test checks A against the device's row.
ENCODINGS = {
    "sjis": ("Shift_JIS", b"x\x81\x60x", "x\uFF5Ex", "x\u301Cx"),
    "big5": ("Big5", b"x\xa1\x45x", "x\u2027x", "x\u2022x"),
    "iso2022jp": ("ISO-2022-JP", b"x\x1b(J\\~\x1b(Bx", "x\u00A5\u203Ex", "x\u00A5\u203Ex"),
}


def encoded(feed, encoding, titles, link=None):
    head = ("<?xml version=\"1.0\" encoding=\"%s\"?>\n<rss version=\"2.0\"><channel><title>%s</title><link>%s/%s/</link>"
            % (encoding, feed, BASE, feed)).encode("ascii")
    body = b"".join(b"<item><title>" + t + b"</title><pubDate>" + day(2).encode("ascii") + b"</pubDate></item>" for t in titles)
    return head + body + b"</channel></rss>\n"


for key, (encoding, title, device, app) in ENCODINGS.items():
    for suffix, extra in [("", []), ("-new", [b"Brand new post"])]:
        feed = "enc-" + key + suffix
        doc(feed, "record", rss(feed, [item(device, date=day(1), description="A&apos;s notes"), item(app, date=day(2))]))
        raw = encoded(feed, encoding, [title] + extra)
        doc(feed, "refresh-1", None, raw)
        doc(feed, "refresh-2", None, raw)
doc("enc-utf8", "record", rss("enc-utf8", [item("Plain control", date=day(1), description="A&apos;s notes")]))
doc("enc-utf8", "refresh-1", rss("enc-utf8", [item("Plain control", date=day(1), description="A&apos;s notes")]))
doc("enc-utf8", "refresh-2", rss("enc-utf8", [item("Plain control", date=day(1), description="A&apos;s notes")]))

# Links: a rolling feed whose items all link /current, and a blog that reuses a slug.
for feed, date in [("roll-nil", None), ("roll-equal", day(5)), ("roll-diff", day(7))]:
    c = enc(feed) + "current"
    doc(feed, "record", rss(feed, [item("I &lt;3 A", link=c, date=day(5))]))
    doc(feed, "refresh-1", rss(feed, [item("I &lt;3 B", link=c, date=date)]))
    doc(feed, "refresh-2", rss(feed, [item("I &lt;3 B", link=c, date=date)]))
s = enc("slug") + "slug"
doc("slug", "record", rss("slug", [item("Post &lt;3 A", link=s, date=day(5))]))
doc("slug", "refresh-1", rss("slug", [item("Post &lt;3 B", link=s, date=day(6))]))
doc("slug", "refresh-2", rss("slug", [item("Post &lt;3 B", link=s, date=day(6))]))

# Conservative rows and slots, from a feed in text reconciliation (one legacy text-only row, resolved later).
def same(desc, date):
    return item("I &lt;3", date=date, description=desc)


legacy = item("Legacy post", date=day(1))
for feed in ["order", "order-reverse", "order-protected", "edit", "favourite-leaves", "d2", "protect"]:
    doc(feed, "record", rss(feed, [legacy]))
for feed in ["order", "order-reverse", "order-protected", "d2"]:
    doc(feed, "step-1", rss(feed, [same("y1", day(11)), same("x1", day(10))]))
    doc(feed, "step-2", rss(feed, [legacy, same("y1", day(11)), same("x1", day(10))]))
doc("order", "step-3", rss("order", [same("y2", day(11)), same("x1", day(10))]))
doc("order-reverse", "step-3", rss("order-reverse", [same("x1", day(10)), same("y2", day(11))]))
doc("order-protected", "step-3", rss("order-protected", [same("y2", day(11)), same("x1", day(10))]))
doc("d2", "step-3", rss("d2", [same("z1", day(12)), same("y1", day(11)), same("x1", day(10))]))
doc("edit", "step-1", rss("edit", [same("y1", day(11)), same("x1", day(10))]))
doc("edit", "step-2", rss("edit", [legacy, same("y1", day(11)), same("x1", day(10))]))
for n in range(3, 7):
    doc("edit", "step-%d" % n, rss("edit", [legacy, same("y%d" % n, day(11)), same("x%d" % n, day(10))]))
doc("favourite-leaves", "step-1", rss("favourite-leaves", [same("x1", day(10))]))
doc("favourite-leaves", "step-2", rss("favourite-leaves", [legacy, same("x1", day(10))]))
doc("favourite-leaves", "step-3", rss("favourite-leaves", [legacy, same("y1", day(11))]))
doc("protect", "step-1", rss("protect", [same("s1", day(10))]))
doc("protect", "step-2", rss("protect", [same("s2", day(10))]))

# New same-title audio after keyed conservative, protected and reconciled text rows, and flagged text rows.
d = enc("d3-audio")
doc("d3-audio", "record", rss("d3-audio", [legacy, item("Old text &lt;3", date=day(2))]))
doc("d3-audio", "step-1", rss("d3-audio", [legacy, item("I &lt;3", date=day(10), description="x1"),
                                            item("I &lt;3", date=day(9), description="p1")]))
doc("d3-audio", "step-2", rss("d3-audio", [legacy, item("I &lt;3", date=day(10), description="x1"),
                                            item("I &lt;3", date=day(9), description="p1"),
                                            item("I &lt;3", date=day(12), enclosure=d + "i.mp3"),
                                            item("Legacy post", date=day(12), enclosure=d + "legacy.mp3"),
                                            item("Old text &lt;3", date=day(12), enclosure=d + "old.mp3")]))

# Lifecycle: a feed with flagged rows of each kind.
l = enc("life")
doc("life", "record", rss("life", [item("Life audio", date=day(3), enclosure=l + "a.mp3"), item("Life text &lt;3", date=day(2)),
                                   item("Life guid", guid="life-g", date=day(4), enclosure=l + "g.mp3")]))
doc("life", "refresh-1", rss("life", [item("Life audio", date=day(3), enclosure=l + "a.mp3"), item("Life text &lt;3", date=day(2)),
                                      item("Life guid", guid="life-g", date=day(4), enclosure=l + "g.mp3")]))


def main():
    for name, data in DOCS.items():
        path = os.path.join(ROOT, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)
    with open(os.path.join(ROOT, "SHA256SUMS"), "w", encoding="ascii") as f:
        for name in sorted(DOCS):
            f.write("%s  %s\n" % (hashlib.sha256(DOCS[name]).hexdigest(), name))
    print(len(DOCS), "documents")


if __name__ == "__main__":
    main()
