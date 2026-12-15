#!/usr/bin/env python3
"""Run the pinned witness on the stopped journey server without restarting the hub."""
import json
import os
from pathlib import Path
import shutil
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "TestSupport/Servers"))
from hub.candidate import Candidate


def main(hub: Path, output: Path):
    candidate = Candidate()
    terminal = json.loads((hub / "terminal.json").read_text())
    if not terminal.get("quiesced") or terminal.get("errors") or terminal.get("retention_failed"):
        sys.exit("witness: the journey hub did not stop cleanly")
    with (hub / "events.jsonl").open() as events:
        start = json.loads(next(events))
    if (start.get("server_commit"), start.get("web_commit")) != (candidate.server_commit, candidate.web_commit):
        sys.exit("witness: the journey hub used a different candidate")
    output.mkdir(mode=0o700)
    data = output / "data"
    shutil.copytree(hub / "server/data", data, symlinks=True)
    os.execlp("make", "make", "-C", str(candidate.source()), "acceptance-witness", f"DATA={data}", f"GO={candidate.go()}")


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]))
