#!/usr/bin/env python3
"""find-yos.py DATA_DIR < tokens: where are these Yos on this hub? One JSON line per match, then a summary line.

A token is the b64 piece (chars 12..36) of a bench envelope: its send time and unique number. Reads stray.db
read-only: every record whose value holds an envelope with one of the tokens, with its placement and spread state."""
import json, sqlite3, sys

d = sys.argv[1]
toks = {l.strip() for l in sys.stdin if l.strip()}
db = sqlite3.connect(f"file:{d}/stray.db?mode=ro", uri=True, timeout=60)
tables = [r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type IN ('table','view')")]
counts = {t: db.execute(f'SELECT count(*) FROM "{t}"').fetchone()[0] for t in ("records", "spread", "__murm_dependencies") if t in tables}
found = 0
for slot, rid, addr, value, deleted, written in db.execute("SELECT slot,id,addr,value,deleted,written FROM records"):
    try:
        env = json.loads(value).get("envelope", "")
    except (ValueError, AttributeError):
        continue
    tok = env[12:36]
    if tok in toks:
        found += 1
        v = json.loads(value)
        sp = db.execute("SELECT known_holders FROM spread WHERE slot=?", (slot,)).fetchone()
        print(json.dumps({"token": tok, "id": rid, "addr": addr, "deleted": deleted, "written": written,
                          "from_node": v.get("from_node"), "to_node": v.get("to_node"), "received_at": v.get("received_at"),
                          "in_spread": sp is not None, "known_holders": sp[0] if sp else None}))
print(json.dumps({"summary": True, "tokens": len(toks), "found": found, "tables": tables, "counts": counts}))
