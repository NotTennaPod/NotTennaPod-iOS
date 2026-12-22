"""The pinned NotTennaPod server for the synchronization journeys, with what a journey does to it.

A loopback door stands in front of the server: the phone and the account's other device connect to the door, which can be
shut, so the server is out of reach while it runs. The control API answers JSON:

  GET  /ready                                    once the server runs, set up with an administrator
  POST /accounts {password, import}              a fresh account; `import` names an Android database in the repository, or null
  POST /accounts/<id>/password {password}        the administrator changes it, which signs every device out
  POST /accounts/replace {username, password, import, backup}     Replace library; `/server/restore` of `backup` undoes it
  POST /door {open}                              lets connections through, or refuses new ones and drops the open ones
  GET  /server/service                           the server's service page (each account's compaction)
  POST /server/clock {hours}                     the server stops and comes back this much later by its clock
  POST /server/backup {name} | /server/restore {name}
  POST /device/<name>/login {username, password} | pull | play {title, position_ms}
       | checkpoint {session, position_ms} | end {session, position_ms, completed}     the other device (`wire_client.py`)
"""
import base64
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
import traceback
import urllib.error
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from fixture_ports import PORTS
from wire_client import WireClient

ROOT = Path(__file__).resolve().parents[2]
ADMIN = {"username": "owner", "password": "owner-fixture-password"}


class Door:
    """Passes TCP connections on to the server while it is open."""

    def __init__(self, port, upstream):
        self.upstream, self.open, self.lock, self.links = upstream, True, threading.Lock(), set()
        self.listener = socket.create_server(("127.0.0.1", port), backlog=128)
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            client, _ = self.listener.accept()
            try:
                if not self.open:
                    raise ConnectionRefusedError
                server = socket.create_connection(("127.0.0.1", self.upstream), timeout=5)
                server.settimeout(None)
            except OSError:
                client.close()
                continue
            with self.lock:
                self.links |= {client, server}
            for source, target in ((client, server), (server, client)):
                threading.Thread(target=self.copy, args=(source, target), daemon=True).start()

    def copy(self, source, target):
        try:
            while data := source.recv(65536):
                target.sendall(data)
        except OSError:
            pass
        for end in (source, target):
            try:
                end.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        with self.lock:
            self.links -= {source, target}

    def set_open(self, value):
        self.open = value
        if not value:
            with self.lock:
                for link in self.links:
                    try:
                        link.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass


class Server:
    """The pinned server on its own data directory, and its administrator."""

    def __init__(self, folder):
        probe = socket.create_server(("127.0.0.1", 0))
        self.port = probe.getsockname()[1]
        probe.close()
        self.base = f"http://127.0.0.1:{self.port}"
        self.folder, self.data, self.backups = folder, folder / "data", folder / "backups"
        self.keys, self.passphrase = folder / "keys.bundle", folder / "passphrase"
        self.offset, self.process, self.names, self.admin, self.lock = 0, None, {}, {}, threading.RLock()

    def prepare(self):
        built = subprocess.run([ROOT / "Tools/ntp-server.sh", "--with-web"], stdout=subprocess.PIPE, text=True, check=True)
        self.binary = built.stdout.strip().splitlines()[-1]
        shutil.rmtree(self.folder, ignore_errors=True)
        self.backups.mkdir(parents=True, mode=0o700)
        self.start()
        code = (self.data / "setup-code").read_text().strip()
        self.send("POST", "/v1/setup", {**ADMIN, "setup_code": code}, {})
        # A restore needs the server's keys, exported while it is stopped.
        self.passphrase.write_text(secrets.token_hex(24))
        self.stop()
        self.command("keys", "export", "--data-dir", self.data, "--out", self.keys, "--passphrase-file", self.passphrase)
        self.start()

    def command(self, *arguments):
        subprocess.run([self.binary, *map(str, arguments)], check=True, stdout=self.log(), stderr=subprocess.STDOUT)

    def log(self):
        return (self.folder / "server.log").open("a")

    def start(self):
        # No journey plays media the server converts, and trying its conversions costs seconds of every start.
        clock = ["--dev-clock-offset", f"{self.offset}h"] if self.offset else []
        self.process = subprocess.Popen(
            [ROOT / "TestSupport/Servers/local-server.sh", self.binary, "--listen", f"127.0.0.1:{self.port}", "--data-dir", self.data,
             "--backup-dir", self.backups, "--dev-allow-loopback-feeds", "--refresh-interval", "24h",
             "--ffmpeg", "/usr/bin/false", *clock],
            stdin=subprocess.DEVNULL, stdout=self.log(), stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline and self.process.poll() is None:
            try:
                with urllib.request.urlopen(self.base + "/healthz", timeout=2):
                    return
            except OSError:
                time.sleep(0.05)
        raise RuntimeError(f"the server did not start; see {self.folder}/server.log")

    def stop(self):
        if self.process and self.process.poll() is None:
            self.process.terminate()
            self.process.wait(30)

    def send(self, method, path, body, session):
        request = urllib.request.Request(self.base + path, method=method, data=None if body is None else json.dumps(body).encode())
        request.add_header("Content-Type", "application/json")
        request.add_header("Origin", self.base)
        if "cookie" in session:
            request.add_header("Cookie", session["cookie"])
        with urllib.request.urlopen(request, timeout=60) as answer:
            if cookie := answer.headers.get("Set-Cookie"):
                session["cookie"] = cookie.split(";", 1)[0]
            return json.loads(answer.read() or b"{}")

    def as_admin(self, method, path, body=None):
        try:
            return self.send(method, path, body, self.admin)
        except urllib.error.HTTPError as error:
            if error.code not in (401, 403):
                raise
            self.admin = {}  # not signed in yet, or a restore ended the session
            self.send("POST", "/v1/auth/web", ADMIN, self.admin)
            return self.send(method, path, body, self.admin)

    def account(self, password, library):
        username = "journey-" + secrets.token_hex(6)
        answer = self.as_admin("POST", "/v1/admin/accounts", {"username": username, "password": password, "is_admin": False})
        if library:
            self.import_library(username, password, library)
        return {"username": username, "account_id": answer["account"]["account_id"]}

    def import_library(self, username, password, library, replaced=None):
        """The web client's library import (PROTOCOL §11.5). `replaced`: Replace library (§17.16), with the backup of the
        library before it kept under that name for `restore`, which undoes it."""
        session, data = {}, (ROOT / library).read_bytes()

        def log_in():
            session.clear()
            self.send("POST", "/v1/auth/web", {"username": username, "password": password}, session)
            self.send("POST", "/v1/installations", {"install_id": str(uuid.uuid4()), "instance_nonce": str(uuid.uuid4()),
                                                    "name": "Fixture browser", "app_version": "fixture",
                                                    "capabilities": ["favorites", "history", "inbox", "queue", "statistics"]}, session)

        log_in()
        started = self.send("POST", "/v1/import", {"kind": "android_db", "fingerprint": hashlib.sha256(data).hexdigest(),
                                                   "size": len(data), "file_name": Path(library).name,
                                                   **({"replace": True} if replaced else {})}, session)
        path, chunk = "/v1/import/" + started["import_id"], 3 << 20
        for number in range(0, (len(data) + chunk - 1) // chunk):
            part = base64.b64encode(data[number * chunk:(number + 1) * chunk]).decode()
            self.send("PUT", f"{path}/chunks/{number}", {"data": part}, session)
        self.send("POST", path + "/finish", {"confirm": username} if replaced else {}, session)
        while True:
            try:
                status = self.send("GET", path, None, session)
            except urllib.error.HTTPError as error:
                if error.code != 401 or not replaced:
                    raise
                log_in()  # a Replace signs this browser out with every other device
                continue
            if status.get("status") == "failed":
                raise RuntimeError("the import failed")
            if status.get("status") == "published":
                break
            time.sleep(0.1)
        if replaced:
            self.names[replaced] = self.backups / status["pre_replace_backup"]

    def move_clock(self, hours):
        self.stop()
        self.offset += hours
        self.start()

    def backup(self, name):
        self.names[name] = self.backups / self.as_admin("POST", "/v1/admin/backup", {})["file"]

    def restore(self, name):
        self.stop()
        self.command("restore", "--data-dir", self.data, "--from", self.names[name], "--keys", self.keys, "--passphrase-file", self.passphrase)
        self.start()


server = Server(Path(sys.argv[1]).resolve())
door = Door(PORTS["server"], server.port)
devices, ready, problem = {}, threading.Event(), []


def prepare():
    try:
        server.prepare()
    except Exception:
        problem.append(traceback.format_exc())
    ready.set()


def route(method, parts, body):
    ready.wait()
    if problem:
        raise RuntimeError(problem[0])
    if parts == ["ready"]:
        return {}
    if parts == ["door"]:
        return door.set_open(body["open"])
    if parts[0] == "device":
        device = devices.setdefault(parts[1], WireClient(f"http://127.0.0.1:{PORTS['server']}", parts[1]))
        return getattr(device, parts[2])(**body)
    with server.lock:
        if parts == ["accounts"]:
            return server.account(body["password"], body.get("import"))
        if parts == ["accounts", "replace"]:
            return server.import_library(body["username"], body["password"], body["import"], body["backup"])
        if parts[0] == "accounts" and parts[2] == "password":
            return server.as_admin("POST", f"/v1/admin/accounts/{parts[1]}/password", {"password": body["password"]})
        if parts == ["server", "service"]:
            return server.as_admin("GET", "/v1/admin/service")
        if parts == ["server", "clock"]:
            return server.move_clock(body["hours"])
        if parts[0] == "server" and parts[1] in ("backup", "restore"):
            return getattr(server, parts[1])(body["name"])
    raise KeyError("/".join(parts))


class Control(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_GET(self):
        self.answer({})

    def do_POST(self):
        self.answer(json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}"))

    def answer(self, body):
        try:
            status, value = 200, route(self.command, self.path.strip("/").split("/"), body) or {}
        except Exception as error:
            traceback.print_exc()
            status, value = 500, {"error": f"{type(error).__name__}: {error}"}
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def finish(*_):
    server.stop()
    os._exit(0)


signal.signal(signal.SIGTERM, finish)
threading.Thread(target=prepare, daemon=True).start()
ThreadingHTTPServer(("127.0.0.1", PORTS["ntp-server"]), Control).serve_forever()
