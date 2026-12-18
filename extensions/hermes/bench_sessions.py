"""Matched retrieval-only test. Requires Hermes, a packaged qm and GBrain fixture files."""

import json
import os
import sys
import tempfile
from pathlib import Path
from time import monotonic

from hermes_constants import reset_hermes_home_override, set_hermes_home_override
from hermes_state import SessionDB
from quiximind_hermes.transport import Bridge
from tools.session_search_tool import session_search


def main(home):
    rows = [
        json.loads(line)
        for path in sys.argv[1:]
        for line in Path(path).read_text().splitlines()
        if line.strip()
    ]
    assert rows, "Pass LongMemEval JSONL fixture paths"
    os.environ["QUIXIMIND_EMBEDDING_URL"] = "off"
    bridge = Bridge(Path(home) / "qm", "benchmark", {})
    db = SessionDB()
    try:
        corpus = {}
        for row in rows:
            sessions = row["haystack_sessions"]
            pairs = (
                zip(row["haystack_session_ids"], sessions, strict=True)
                if "haystack_session_ids" in row
                else ((s["session_id"], s["turns"]) for s in sessions)
            )
            for sid, turns in pairs:
                assert corpus.setdefault(sid, turns) == turns
        for sid, turns in corpus.items():
            db.create_session(sid, "cli")
            for i, msg in enumerate(turns):
                db.append_message(sid, msg["role"], msg["content"])
                bridge.call(
                    "provider",
                    action="record",
                    session_id=sid,
                    message_id=str(i),
                    speaker=msg["role"],
                    text=msg["content"],
                )
        print(f"{len(corpus)} sessions in one shared corpus per engine")
        for engine in ("Hermes", "QuixiMind"):
            start = monotonic()
            hits = any_hits = total = 0
            for row in rows:
                expected = set(row["answer_session_ids"])
                if not expected:
                    continue
                query = row["question"]
                if engine == "Hermes":
                    result = json.loads(session_search(query=query, limit=5, db=db))
                    if not result.get("success"):
                        raise ValueError(result)
                    found = result.get("results", [])
                else:
                    found = bridge.call(
                        "sessions", query=query, action="discover", limit=5
                    )["items"]
                ids = {r["session_id"] for r in found[:5]}
                hits += expected <= ids
                any_hits += bool(expected & ids)
                total += 1
            print(
                engine,
                {
                    "total": total,
                    "all_at_5": hits,
                    "any_at_5": any_hits,
                    "ms": round((monotonic() - start) * 1000),
                },
            )
    finally:
        bridge.close()
        db.close()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as home:
        token = set_hermes_home_override(home)
        try:
            main(home)
        finally:
            reset_hermes_home_override(token)
