"""A directory and a website, so no journey reaches the live ones: the app's debug build asks here for Apple's top podcasts.

  /apple/<CC>/rss/toppodcasts/...   the top list of `TestSupport/Data/add-podcast-discovery`
  /pages/<name>                     its web pages, with {BASE} filled in
  /feeds/<name>.xml                 a small feed titled after the name ("only" is "Only Feed")
"""
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from fixture_ports import PORTS

BASE = f"http://127.0.0.1:{PORTS['discovery']}"
FIXTURES = Path(__file__).resolve().parents[1] / "Data/add-podcast-discovery"
TOP = json.dumps(json.loads((FIXTURES / "discovery-inputs.json").read_text())["toplist"]).replace("https://img.example.org/", BASE + "/img/")


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?")[0]
        page = FIXTURES / "pages" / Path(path).name
        if path.startswith("/apple/") and "/rss/toppodcasts/" in path:
            body, mime = TOP, "application/json"
        elif path.startswith("/pages/") and page.is_file():
            body, mime = page.read_text().replace("{BASE}", BASE), "text/html"
        elif path.startswith("/feeds/"):
            title = page.stem.capitalize() + " Feed"
            body, mime = f"<rss version='2.0'><channel><title>{title}</title><item><guid>1</guid><title>Episode</title></item></channel></rss>", "application/rss+xml"
        else:
            return self.send_error(404)
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body.encode())))
        self.end_headers()
        self.wfile.write(body.encode())


ThreadingHTTPServer(("127.0.0.1", PORTS["discovery"]), Handler).serve_forever()
