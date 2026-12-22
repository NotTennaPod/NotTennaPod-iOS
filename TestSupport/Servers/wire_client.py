"""The account's other device in the synchronization journeys, speaking the protocol itself (PROTOCOL §6, §7): it reads
the account's records (an attach snapshot, then pulls) and pushes listening as a phone records it. It declares no queue
capability, so its start leaves the queue as it was (§7.6) and its completion of a queued episode removes it.
"""

from __future__ import annotations

import base64
import json
import threading
import time
import urllib.request
import uuid

CAPABILITIES = ["favorites", "history", "inbox", "statistics"]


def canonical(value) -> bytes:
    """RFC 8785 for the values R sends (objects, arrays, strings, integers, booleans)."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


class WireClient:
    def __init__(self, base: str, name: str) -> None:
        self.name = name
        self.base = base
        self.lock = threading.RLock()
        self.install_id = str(uuid.uuid4())
        self.nonce = str(uuid.uuid4())
        self.token: str | None = None
        self.cursor: str | None = None
        self.records: dict[tuple[str, str, str], dict | None] = {}
        self.author_seq = 1
        self.previous: str | None = None
        self.next_slot = 1
        self.acked = 0
        self.pending: list[dict] = []
        self.sessions: dict[str, dict] = {}

    # ---- transport

    def send(self, method: str, path: str, body: dict | None = None, timeout: float = 60) -> dict:
        data = canonical(body) if body is not None else None
        request = urllib.request.Request(self.base + path, data=data, method=method)
        request.add_header("Accept", "application/json")
        request.add_header("NotTennaPod-Protocol", "1")
        request.add_header("User-Agent", "NotTennaPod-R/1 (journeys)")
        if data is not None:
            request.add_header("Content-Type", "application/json")
        if self.token:
            request.add_header("Authorization", "Bearer " + self.token)
        with urllib.request.urlopen(request, timeout=timeout) as answer:
            return json.loads(answer.read() or b"{}")

    # ---- account

    def login(self, username: str, password: str) -> None:
        with self.lock:
            answer = self.send("POST", "/v1/auth/device", {
                "username": username, "password": password, "install_id": self.install_id, "instance_nonce": self.nonce,
                "device": {"name": f"R {self.name}", "platform": "android", "app_version": "r/1",
                           "capabilities": CAPABILITIES}})
            self.token = answer["token"]
            self.attach()

    def attach(self) -> None:
        """The attach snapshot: every record, and the head as the cursor."""
        page = None
        while True:
            body = {"mode": "attach", "install_id": self.install_id, "acked_install_seq": self.acked}
            if page:
                body["page"] = page
            answer = self.send("POST", "/v1/snapshot", body)
            for item in answer.get("items") or []:
                if "record" in item:
                    self._record(item["record"])
            if answer.get("has_more"):
                page = answer["next"]
                continue
            self.cursor = answer["head"]
            return

    def _record(self, record: dict) -> None:
        key = (record["entity"], record["id"], record["field_group"])
        self.records[key] = None if record.get("tombstone") else record.get("value")

    def pull(self) -> dict:
        """Pulls to the head; returns the episodes as this device knows them."""
        with self.lock:
            page = None
            parts: list[bytes] = []
            while True:
                body = {"cursor": self.cursor, "install_id": self.install_id, "acked_install_seq": self.acked}
                if page:
                    body["page"] = page
                answer = self.send("POST", "/v1/pull", body)
                for item in answer.get("items") or []:
                    commit = item.get("commit")
                    if commit is None and "commit_part" in item:  # a framed commit, joined from its parts
                        part = item["commit_part"]
                        data = part["data"]
                        parts.append(base64.urlsafe_b64decode(data + "=" * (-len(data) % 4)))
                        if part["part_index"] + 1 < part["part_count"]:
                            continue
                        commit, parts = json.loads(b"".join(parts)), []
                    if commit is None:
                        continue
                    for record in commit.get("records") or []:
                        self._record(record)
                if answer.get("has_more"):
                    page = answer["next"]
                    continue
                self.cursor = answer.get("head", self.cursor)
                return {"episodes": self.episodes()}

    # ---- what R knows

    def value(self, entity: str, id: str, group: str) -> dict | None:
        return self.records.get((entity, id, group))

    def episodes(self) -> list[dict]:
        found = []
        for (entity, id, group), value in self.records.items():
            if entity == "episode" and group == "identity" and value:
                metadata = self.value("episode", id, "metadata") or {}
                membership = self.value("episode", id, "queue_membership") or {}
                position = self.value("episode", id, "position") or {}
                found.append({"episode_id": id, "podcast_id": value.get("podcast_id"), "title": metadata.get("title"),
                              "in_queue": bool(membership.get("in_queue")),
                              "play_state": (self.value("episode", id, "play_state") or {}).get("play_state"),
                              "position": position.get("position", 0), "played_ms": (self.value("episode", id, "played_time") or {}).get("played_ms", 0)})
        return sorted(found, key=lambda episode: episode["episode_id"])

    def find(self, title: str) -> str:
        [episode] = [found["episode_id"] for found in self.episodes() if found["title"] == title]
        return episode

    def reference(self, episode: str) -> tuple[dict, dict]:
        identity = self.value("episode", episode, "identity")
        if not identity:
            raise KeyError(f"no identity record for {episode}")
        podcast = identity["podcast_id"]
        generation = (self.value("podcast", podcast, "subscription") or {}).get("generation_id")
        if not generation:
            raise KeyError(f"no live generation for {podcast}")
        ref = {"episode_id": episode, "podcast_id": podcast, "generation_id": generation,
               "occurrence": identity.get("occurrence") or {"k": "none", "v": ""}}
        return ref, {"entity": "episode", "id": episode, "generation": generation}

    # ---- facts

    def _fact(self, type: str, target: dict, payload: dict) -> None:
        op = str(uuid.uuid4())
        fact = {"op_id": op, "author_id": self.install_id, "author_seq": self.author_seq,
                "dependencies": [self.previous] if self.previous else [], "type": type, "type_version": 1,
                "client_time": int(time.time() * 1000), "targets": [target], "payload": payload}
        if self.previous:
            fact["previous_op_id"] = self.previous
        self.author_seq += 1
        self.previous = op
        self.pending.append({"install_seq": self.next_slot, "fact": fact})
        self.next_slot += 1

    def push(self) -> None:
        answer = self.send("POST", "/v1/push", {"cursor": self.cursor, "install_id": self.install_id,
                                               "acked_install_seq": self.acked, "operations": self.pending})
        for result in answer["results"]:
            if result["status"] not in ("accepted", "duplicate"):
                raise RuntimeError(f"the server refused the listening: {result}")
            self.acked = max(self.acked, result["install_seq"])
        self.pending = []

    def play(self, title: str, position_ms: int) -> dict:
        """Starts listening: `session.start`, without a queue bundle, so the queue stays as it was."""
        with self.lock:
            episode = self.find(title)
            ref, target = self.reference(episode)
            session, baseline = str(uuid.uuid4()), str(uuid.uuid4())
            self._fact("session.start", target, {"episode": ref, "session_id": session, "start_position": position_ms,
                                                        "activity": True, "baseline": baseline})
            self.sessions[session] = {"episode": episode, "ordinal": 0, "start": position_ms}
            self.push()
            return {"session": session}

    def checkpoint(self, session: str, position_ms: int) -> None:
        with self.lock:
            state = self.sessions[session]
            ref, target = self.reference(state["episode"])
            state["ordinal"] += 1
            self._fact("session.checkpoint", target, {"episode": ref, "session_id": session, "ordinal": state["ordinal"],
                                                      "position": position_ms,
                                                      "contribution": max(0, position_ms - state["start"]), "activity": True})
            self.push()

    def end(self, session: str, position_ms: int, completed: bool) -> None:
        """Ends listening: completion removes a queued episode from the queue."""
        with self.lock:
            state = self.sessions.pop(session)
            ref, target = self.reference(state["episode"])
            state["ordinal"] += 1
            self._fact("session.end", target, {"episode": ref, "session_id": session, "ordinal": state["ordinal"],
                                               "position": position_ms, "contribution": max(0, position_ms - state["start"]),
                                               "activity": True, "reason": "ended" if completed else "switched",
                                               "completed": completed, "threshold_ms": 30000, "remove_from_queue": False,
                                               "history": True})
            self.push()
