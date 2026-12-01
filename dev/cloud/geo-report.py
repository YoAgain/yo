#!/usr/bin/env python3
"""geo-report.py DIR: tables for a geo.sh run (no addresses or host names: locations and hub labels only).

Prints Markdown; DIR/results.jsonl gets one line per flow, registration, status and run summary."""
import collections, json, pathlib, sys

d = pathlib.Path(sys.argv[1])
kinds = [l.split() for l in (d / "hosts.txt").read_text().split("\n") if l.strip()]
allhubs = [k[1] for k in kinds if k[0] == "hub"]
hubs = [k[1] for k in kinds if k[0] == "via"] or allhubs  # the via hubs of the flows
loads = [k[1] for k in kinds if k[0] == "load"]
homes = {k[1]: k[2] for k in kinds if k[0] == "home"}
rtt = {}
for line in (d / "rtt.txt").read_text().split("\n"):
    p = line.split()
    if len(p) == 3:
        rtt[(p[0], p[1])] = float(p[2])
home = {l: homes.get(l) or next(h for h in allhubs if h.split("-h")[0] == l) for l in loads}

def jl(path):
    out = []
    for l in path.read_text().split("\n") if path.exists() else []:
        try:
            out.append(json.loads(l))
        except ValueError:
            pass
    return out

cols = {l: [home[l]] + [h for h in hubs if h != home[l]] for l in loads}  # same hub first
flows, early = {}, {}
for l in loads:
    for h in cols[l]:
        js = jl(d / f"flow-{l}-via-{h}.jsonl")
        reps = [j for j in js if "phases" in j]
        flows[(l, h)] = (next((j for j in js if "ready" in j), None), reps[-1] if reps else None)
        early[(l, h)] = reps[0] if len(reps) > 1 else None

f1 = lambda v: "—" if v is None else f"{v:.1f}"
out, lines = [], []
out.append(f"Hubs: {', '.join(allhubs)}. Via hubs: {', '.join(hubs)}. Load hosts (home hub): "
           f"{', '.join(l + ' (' + home[l] + ')' for l in loads)}.\n")
out.append("Ping RTT ms, load host -> hub:\n")
out.append("| load \\ hub | " + " | ".join(hubs) + " |")
out.append("|---|" + "---:|" * len(hubs))
for a in loads:
    out.append(f"| {a} | " + " | ".join(f1(rtt.get((a, b))) for b in hubs) + " |")

out.append("\nDelivery: recipients homed at the load host's home hub (long-polling it), each Yo POSTed through the 'via' "
           "hub. raw = POST sent -> receipt on one clock; net = raw - RTT(load host, via)/2, the client's own leg to a "
           "far hub. post = POST accepted (202). lost = accepted, never received; extra = received though the POST "
           "failed; dups = one Yo received twice. Chaos kills fall inside this window.\n")
out.append("| home | via | accepted | POST errors | missing after 60 s drain | lost (after the long drain) | extra | dups | deliv p50 raw | p99 raw | p50 net | p99 net | post p50 | post p99 |")
out.append("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
tot = collections.Counter()
for a in loads:
    for b in cols[a]:
        ready, rep = flows[(a, b)]
        if not rep:
            out.append(f"| {home[a]} | {b} | — | no report | | | | | | | | | |")
            tot["flows_without_report"] += 1
            continue
        ph = rep["phases"][0]
        dm, pm = ph.get("delivery_ms") or {}, ph.get("post_ms") or {}
        same = b == home[a]
        half = 0.0 if same else rtt.get((a, b), 0.0) / 2
        errs = rep.get("errors") or {}
        nerr = sum(v for k, v in errs.items() if not k.startswith("register")) if isinstance(errs, dict) else errs
        for k in ("lost", "extra", "dups", "accepted_unique"):
            tot[k] += rep.get(k, 0) or 0
        tot["post_errors"] += nerr
        net = {k: v - half for k, v in dm.items()} if dm else {}
        e = early.get((a, b))
        tot["missing_after_60s"] += (e or {}).get("lost", 0) or 0
        out.append(f"| {home[a]} | {b}{' (same hub)' if same else ''} | {ph['accepted']} | {nerr} | {(e or {}).get('lost', '—')} | {rep.get('lost')} | "
                   f"{rep.get('extra')} | {rep.get('dups')} | {f1(dm.get('p50'))} | {f1(dm.get('p99'))} | "
                   f"{f1(net.get('p50'))} | {f1(net.get('p99'))} | {f1(pm.get('p50'))} | {f1(pm.get('p99'))} |")
        lines.append({"kind": "flow", "home": home[a], "via": b, "same_hub": same, "rtt_ms": rtt.get((a, b)),
                      "missing_after_60s": (e or {}).get("lost"),
                      "accepted": ph["accepted"], "delivered": ph["delivered"], "errors": errs,
                      "lost": rep.get("lost"), "extra": rep.get("extra"), "dups": rep.get("dups"),
                      "delivery_ms": dm, "delivery_net_ms": net, "post_ms": pm, "seconds": ph.get("seconds")})
out.append(f"\nTotals: {dict(tot)}")

status = jl(d / "status.jsonl")
by_t = collections.defaultdict(list)
for s in status:
    by_t[s["t"] // 5].append(s)
# Leader as each hub last reported it (a poll round over all hubs takes longer than 5 s): a change is when the set of
# hubs that call themselves leader changes; a hub that does not answer drops out of it.
changes, last, rounds, role = [], None, collections.Counter(), {}
for s in status:
    role[s["loc"]] = s.get("role")
    cur = ",".join(sorted(h for h, r in role.items() if r == "leader")) or "none"
    rounds[cur] += 1
    if cur != last:
        changes.append((s["t"], cur))
        last = cur
lead = changes[0][1] if changes else "?"
out.append(f"\nRegistration (20 per flow, one at a time, at the home hub; synced write via the leader, {lead} at the start):\n")
out.append("| home | flows | register p50 ms (median of flows) | p99 (max of flows) | max | RTT load host -> leader ms |")
out.append("|---|---:|---:|---:|---:|---:|")
for a in loads:
    rs = [flows[(a, b)][0]["register_ms"] for b in cols[a] if flows[(a, b)][0] and flows[(a, b)][0].get("register_ms")]
    if rs:
        p50 = sorted(r["p50"] for r in rs)[len(rs) // 2]
        out.append(f"| {home[a]} | {len(rs)} | {p50:.1f} | {max(r['p99'] for r in rs):.1f} | "
                   f"{max(r['max'] for r in rs):.1f} | {f1(rtt.get((a, lead)))} |")
        lines.append({"kind": "register", "home": home[a], "p50_ms": p50, "p99_ms": max(r["p99"] for r in rs),
                      "leader": lead})

chaos = (d / "chaos.txt").read_text().strip().split("\n") if (d / "chaos.txt").exists() else []
t0 = changes[0][0] if changes else 0
out.append(f"\nRaft: {len(status)} status samples; samples per leader set: {dict(rounds)}; "
           f"leader changes: {max(0, len(changes) - 1)}.")
for t, cur in changes[1:]:
    out.append(f"- t+{t - t0} s (poller clock): leader now {cur}")
if chaos:
    out.append("\nChaos (t from the chaos timer start, about 20 s after the poller):")
    out += [f"- {c}" for c in chaos if c]
lag, par = collections.defaultdict(list), collections.defaultdict(list)
for s in status:
    if "lag" in s:
        lag[s["loc"]].append(s["lag"] or 0)
        par[s["loc"]].append(s.get("pending_parity_copies") or 0)
out.append("\n| hub | sync lag max | rounds with lag > 0 | parity backlog max | parity backlog avg | rounds answered |")
out.append("|---|---:|---:|---:|---:|---:|")
for a in allhubs:
    if lag[a]:
        out.append(f"| {a} | {max(lag[a])} | {sum(1 for x in lag[a] if x)} | {max(par[a])} | "
                   f"{sum(par[a]) / len(par[a]):.1f} | {len(lag[a])}/{len(by_t)} |")
        lines.append({"kind": "status", "hub": a, "lag_max": max(lag[a]), "parity_max": max(par[a]),
                      "parity_avg": sum(par[a]) / len(par[a]), "answered": len(lag[a]), "rounds": len(by_t)})

where = {}
for h in allhubs:
    rows = jl(d / f"where-{h}.jsonl")
    if rows:
        where[h] = rows
if where:
    lost_tokens = set((d / "lost-tokens.txt").read_text().split()) if (d / "lost-tokens.txt").exists() else set()
    seen = collections.defaultdict(list)
    for h, rows in where.items():
        for r in rows:
            if not r.get("summary"):
                seen[r["token"]].append((h, r))
    out.append(f"\nMissing Yos after the long drain: {len(lost_tokens)} (up to 200 per flow listed); searched in every hub's stray.db:")
    out.append(f"- found on no hub: {sum(1 for t in lost_tokens if t not in seen)}")
    kinds = collections.Counter()
    for t, hs in seen.items():
        alive = [(h, r) for h, r in hs if not r.get("deleted")]
        key = ("held by " + ",".join(sorted({h for h, _ in alive})) if alive else "only deleted rows") + \
              (" (to_node " + ",".join(sorted({str(r.get('to_node')) for _, r in hs})) + ")") + \
              (", in spread" if any(r.get("in_spread") for _, r in hs) else "")
        kinds[key] += 1
    for k, n in kinds.most_common(25):
        out.append(f"- {n}: {k}")
    sums = [(h, r) for h, rows in where.items() for r in rows if r.get("summary")]
    out.append("\n| hub | records | spread (parity queue) |")
    out.append("|---|---:|---:|")
    for h, r in sums:
        c = r.get("counts", {})
        out.append(f"| {h} | {c.get('records')} | {c.get('spread')} |")
    lines.append({"kind": "missing", "tokens": len(lost_tokens), "on_no_hub": sum(1 for t in lost_tokens if t not in seen),
                  "where": dict(kinds), "hub_counts": {h: r.get("counts") for h, r in sums}})

tp = [(l, jl(d / f"tp-{l}.json")) for l in loads]
tp = [(l, j[-1]) for l, j in tp if j]
if tp:
    out.append("\nClosed-loop load over all hubs (route mixed) from each load host, same window:\n")
    out.append("| load host | conns | Yos/s | errors | p50 ms | p99 ms |")
    out.append("|---|---:|---:|---:|---:|---:|")
    for l, j in tp:
        ps = j.get("per_second") or []
        rate = sum(ps[2:]) / max(1, len(ps) - 2) if ps else j["ok"] / j["seconds"]
        out.append(f"| {l} | {j['conns']} | {rate:.0f} | {j['errors']} | {f1(j['p50_ms'])} | {f1(j['p99_ms'])} |")
        lines.append({"kind": "throughput", "load": l, "conns": j["conns"], "yos_s": rate, "errors": j["errors"],
                      "statuses": j.get("statuses"), "p50_ms": j["p50_ms"], "p99_ms": j["p99_ms"]})
    out.append(f"\nTotal {sum(sum((j.get('per_second') or [0])[2:]) / max(1, len(j.get('per_second') or [0]) - 2) for _, j in tp):.0f} Yos/s.")
lines.append({"kind": "raft", "rounds": len(by_t), "leader_rounds": dict(rounds), "changes": max(0, len(changes) - 1),
              "chaos": chaos, "totals": dict(tot)})
(d / "results.jsonl").write_text("".join(json.dumps(l) + "\n" for l in lines))
print("\n".join(out))
