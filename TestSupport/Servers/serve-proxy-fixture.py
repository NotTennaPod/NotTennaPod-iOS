"""An HTTP proxy that asks for a login, and the only way to `proxy-feed.invalid`, a feed with one episode.

The app's proxy test goes through it to www.example.com, the one real address it lets through.
"""
import asyncio
import base64
from pathlib import Path
from urllib.parse import urlsplit

from fixture_ports import PORTS

MEDIA = Path(__file__).resolve().parents[1] / "Media/listening/30sec.mp3"
LOGIN = "Basic " + base64.b64encode(b"fixture-user:fixture-secret").decode()
FEED = ('<rss version="2.0"><channel><title>Proxy fixture</title><item><guid>proxy-episode</guid><title>Proxy downloaded episode</title>'
        f'<enclosure url="http://proxy-feed.invalid/episode.mp3" type="audio/mpeg" length="{MEDIA.stat().st_size}"/></item></channel></rss>')


async def copy(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except OSError:
        pass
    writer.close()


async def serve(reader, writer):
    try:
        method, target, _ = (await reader.readline()).decode().split(" ", 2)
        headers = {}
        while line := (await reader.readline()).decode().strip():
            name, value = line.split(":", 1)
            headers[name.lower()] = value.strip()
        url = urlsplit(target)
        status, mime, body = "404 Not Found", "text/plain", b""
        if headers.get("proxy-authorization") != LOGIN:
            status = '407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm="fixture"'
        elif (method, target) == ("CONNECT", "www.example.com:443"):
            far_reader, far_writer = await asyncio.open_connection("www.example.com", 443)
            writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            await asyncio.gather(copy(reader, far_writer), copy(far_reader, writer))
            return
        elif url.hostname == "proxy-feed.invalid" and url.path == "/feed.xml":
            status, mime, body = "200 OK", "application/rss+xml", FEED.encode()
        elif url.hostname == "proxy-feed.invalid" and url.path == "/episode.mp3":
            status, mime, body = "200 OK", "audio/mpeg", MEDIA.read_bytes()
        head = f"HTTP/1.1 {status}\r\nContent-Type: {mime}\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n"
        writer.write(head.encode() + (b"" if method == "HEAD" else body))
        await writer.drain()
    except (OSError, ValueError):
        pass
    writer.close()


async def main():
    async with await asyncio.start_server(serve, "127.0.0.1", PORTS["proxy"]) as server:
        await server.serve_forever()


asyncio.run(main())
