#!/usr/bin/env python3
"""Summarise bench.sh steps.  report.py STEPS_DIR --step K_DIR | --write PREFIX (PREFIX.jsonl, PREFIX.md)

A step is flagged invalid when its numbers may show the cloud rather than the hub: CPU steal above STEAL_MAX %,
Lightsail burst capacity at or below BURST_MIN % (the instance is throttled to its baseline), a load host busier
than GEN_MAX % (the generator, not the mesh, was the limit), errors above ERR_MAX % or a generator that missed the
common start. A low burst capacity is noted, not flagged (see step()). Rates are accepted POSTs (HTTP 202) per second over the window after its first 2 s.
"""
import json, math, os, sys
from pathlib import Path

STEAL_MAX = float(os.environ.get("STEAL_MAX", 5))
BURST_MIN = float(os.environ.get("BURST_MIN", 5))
GEN_MAX = float(os.environ.get("GEN_MAX", 85))
ERR_MAX = float(os.environ.get("ERR_MAX", 1))


def load(p):
    try:
        text = Path(p).read_text().strip()
        return json.loads(text.splitlines()[-1]) if text else None
    except (OSError, ValueError, IndexError):
        return None


def merged_percentile(hists, q):
    counts = {}
    base = 1.05
    for h in hists:
        base = h.get("hist_base", base)
        for b, c in h.get("hist", {}).items():
            counts[int(b)] = counts.get(int(b), 0) + c
    total = sum(counts.values())
    if not total:
        return None
    rank, seen = math.ceil(q * total), 0
    for b in sorted(counts):
        seen += counts[b]
        if seen >= rank:
            return round(base ** (b + 0.5) / 1000, 2)  # bucket middle, µs -> ms


def metric(d, name, host, stat):
    m = load_full(d / f"metric-{name}-{host}.json")
    pts = [p[stat] for p in (m or {}).get("metricData", []) if stat in p]
    return pts


def load_full(p):
    try:
        return json.loads(Path(p).read_text())
    except (OSError, ValueError):
        return None


def step(d):
    d = Path(d)
    meta = load_full(d / "meta.json")
    k = meta["k"]
    gens = {p.name[4:-5]: load(p) for p in sorted(d.glob("gen-*.json"))}
    wins = {p.name[4:-5]: load(p) for p in sorted(d.glob("win-*.json"))}
    flags, notes = [], []
    good = [g for g in gens.values() if g]
    if len(good) != len(gens):
        flags.append("generator output missing")
    secs = meta["seconds"]
    steady = sum(sum(g["per_second"][2:]) for g in good) / max(1, secs - 2)
    # Second half of the window: the rate once a fresh join has warmed up (the first half can include a slow start).
    half = secs // 2
    second_half = sum(sum(g["per_second"][half:secs]) for g in good) / max(1, secs - half)
    ok = sum(g["ok"] for g in good)
    errors = sum(g["errors"] for g in good)
    statuses = {}
    for g in good:
        for s, c in g.get("statuses", {}).items():
            statuses[s] = statuses.get(s, 0) + c
    if ok + errors and 100 * errors / (ok + errors) > ERR_MAX:
        flags.append(f"errors {100 * errors / (ok + errors):.1f}%")
    late = max([g.get("late_ms", 0) for g in good] or [0])
    if late > 1000:
        flags.append(f"a generator started {late / 1000:.0f}s late (raise REG_BUDGET)")
    hubs = {h: w for h, w in wins.items() if "-hub-" in h}
    gen_w = {h: w for h, w in wins.items() if "-load-" in h}
    if any(w is None for w in wins.values()):
        notes.append("a CPU window is missing")
    steal = max([w["steal_pct"] for w in wins.values() if w] or [0])
    if steal > STEAL_MAX:
        flags.append(f"steal {steal}%")
    gen_busy = max([w["host_busy_pct"] for w in gen_w.values() if w] or [0])
    if gen_busy > GEN_MAX:
        flags.append(f"load host {gen_busy}% busy")
    hub_cpu = [w["proc_cpu_pct"] for w in hubs.values() if w]
    burst = [x for h in wins for x in metric(d, "BurstCapacityPercentage", h, "minimum")]
    lcpu = [x for h in hubs for x in metric(d, "CPUUtilization", h, "average")]
    # A new Lightsail instance starts with (near) zero burst capacity and still ran at full speed without steal in
    # the first real run, so a low burst metric alone is only a note; throttling shows up as steal, flagged above.
    if burst and min(burst) <= BURST_MIN:
        notes.append(f"burst capacity {round(min(burst), 2)}%")
    if not burst and any(d.glob("metric-*")):
        notes.append("no burst metric")
    if meta.get("k", 1) > 1 and "rebalance_s" in meta and meta["rebalance_s"] is None:
        flags.append("join rebalance not finished before the step")
    if meta.get("drain_s") is None:
        notes.append("parity backlog not drained")
    return {
        **meta,
        "yos_s": round(steady),
        "yos_s_per_hub": round(steady / k),
        "yos_s_late": round(second_half),
        "yos_s_late_per_hub": round(second_half / k),
        "ok": ok,
        "errors": errors,
        "statuses": statuses,
        "p50_ms": merged_percentile(good, 0.50),
        "p99_ms": merged_percentile(good, 0.99),
        "hub_cpu_pct_avg": round(sum(hub_cpu) / len(hub_cpu), 1) if hub_cpu else None,
        "hub_cpu_pct_max": max(hub_cpu) if hub_cpu else None,
        "steal_pct_max": steal,
        "load_busy_pct_max": gen_busy,
        "lightsail_cpu_avg": round(sum(lcpu) / len(lcpu), 1) if lcpu else None,
        "burst_min_pct": round(min(burst), 2) if burst else None,
        "late_ms_max": late,
        "valid": not flags,
        "flags": flags,
        "notes": notes,
    }


def fmt(v):
    return "—" if v is None else str(v)


def write(steps_dir, prefix):
    rows = [step(d) for d in sorted(Path(steps_dir).glob("k-*"))]
    base = next((r["yos_s_per_hub"] for r in rows if r["k"] == 1 and r["valid"]), None)
    base_late = next((r["yos_s_late_per_hub"] for r in rows if r["k"] == 1 and r["valid"]), None)
    with open(f"{prefix}.jsonl", "a") as f:
        for r in rows:
            r["efficiency"] = round(r["yos_s_per_hub"] / base, 2) if base else None
            r["efficiency_late"] = round(r["yos_s_late_per_hub"] / base_late, 2) if base_late else None
            f.write(json.dumps(r) + "\n")
    r0 = rows[0] if rows else {}
    lines = [
        f"## {Path(steps_dir).parent.name} · {Path(steps_dir).name} · {r0.get('bundle')} · route {r0.get('route')}",
        "",
        f"{r0.get('conns_per_hub')} connections and {r0.get('accounts_per_hub')} accounts per hub over "
        f"{r0.get('load_hosts')} load hosts, {r0.get('seconds')} s per step. Yos/s = accepted POSTs (202) after 2 s. "
        "2nd half = the last 60 s only. CPU% = yo-hub process, 100 per core. Efficiency = per-hub rate / per-hub rate at k=1.",
        "",
        "| hubs | Yos/s | per hub | eff. | 2nd half Yos/s | per hub | eff. | p50 ms | p99 ms | errors | hub CPU% avg/max | steal% | burst% min "
        "| load busy% | rebalance s | drain s | valid |",
        "|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|",
    ]
    for r in rows:
        valid = "yes" if r["valid"] else "NO: " + "; ".join(r["flags"])
        if r["notes"]:
            valid += " (" + "; ".join(r["notes"]) + ")"
        lines.append(
            f"| {r['k']} | {r['yos_s']} | {r['yos_s_per_hub']} | {fmt(r['efficiency'])} | {r['yos_s_late']} "
            f"| {r['yos_s_late_per_hub']} | {fmt(r['efficiency_late'])} | {fmt(r['p50_ms'])} "
            f"| {fmt(r['p99_ms'])} | {r['errors']} | {fmt(r['hub_cpu_pct_avg'])}/{fmt(r['hub_cpu_pct_max'])} "
            f"| {r['steal_pct_max']} | {fmt(r['burst_min_pct'])} | {r['load_busy_pct_max']} | {fmt(r.get('rebalance_s'))} "
            f"| {fmt(r['drain_s'])} "
            f"| {valid} |"
        )
    with open(f"{prefix}.md", "a") as f:
        f.write("\n".join(lines) + "\n\n")
    print("\n".join(lines))


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[2] == "--step":
        r = step(sys.argv[3])
        print(f"k={r['k']} {r['yos_s']} Yos/s ({r['yos_s_per_hub']}/hub) p50={r['p50_ms']} p99={r['p99_ms']} "
              f"errors={r['errors']} hubCPU={r['hub_cpu_pct_avg']}% steal={r['steal_pct_max']}% "
              f"load={r['load_busy_pct_max']}% drain={r['drain_s']}s {'valid' if r['valid'] else r['flags']}")
    elif len(sys.argv) == 4 and sys.argv[2] == "--write":
        write(sys.argv[1], sys.argv[3])
    else:
        sys.exit(__doc__)
