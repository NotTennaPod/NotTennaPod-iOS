"""Process-group mechanics shared by the validation lock (Tools/validation-lock.py) and the hub's ownership
finalizers (TestSupport/Servers/hub/processes.py): who is still in a group, and waiting for a group to empty. Only
mechanics: when to signal, which signal, whom to trust and what evidence to keep stay with each caller. It lives in
Tools so that a copy of Tools alone (the contract-vector script test's isolated root) still has it."""

from __future__ import annotations

import subprocess
import threading
import time
from typing import Callable


def group_members(group: int, timeout: float = 5) -> list[int]:
    """The live members of process group `group`. Zombies have exited and cannot write evidence; other groups are never
    examined."""
    answer = subprocess.run(["ps", "-axo", "pid=,pgid=,stat="], capture_output=True, text=True, check=True, timeout=timeout)
    return [int(parts[0]) for line in answer.stdout.splitlines()
            if len(parts := line.split()) == 3 and int(parts[1]) == group and not parts[2].startswith("Z")]


def wait_until_gone(members: Callable[[], list[int]], timeout: float, interval: float = 0.02) -> list[int]:
    """Polls `members` until it is empty or `timeout` seconds pass; returns what is left."""
    remaining = members()
    deadline = time.monotonic() + timeout
    condition = threading.Event()
    while remaining and time.monotonic() < deadline:
        condition.wait(interval)
        remaining = members()
    return remaining
