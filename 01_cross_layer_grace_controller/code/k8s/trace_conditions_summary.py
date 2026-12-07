#!/usr/bin/env python3
"""Summary of trace_conditions.sh runs.

For every run directory it reports the conditions, the latency of one kubectl call from the host with
and without the control-plane delay, and every termination of an application pod during the rollout:
who started it (the coordinator's eviction or the drain's), the backlog and grace the coordinator
computed, the grace the API server recorded (metadata.deletionGracePeriodSeconds, which the kubelet
enforces), what the preStop hook handed off, and how the container ended. For the run as a whole it
reports how long the rollout took (template change until all three pods run the new revision and are
Ready), the largest number of application pods unavailable at the same time, the drain (start, end,
exit status, evictions the disruption budget refused), and the live workers before and after.

Times are seconds from the template change (t_rollout.txt). pods.csv comes from trace_analyze.py.

Usage:  python3 trace_conditions_summary.py [--csv PREFIX] DIR [DIR ...]
        --csv PREFIX writes PREFIX.csv (one row per termination) and PREFIX_runs.csv (one row per run).
"""
import csv
import json
import re
import sys
from pathlib import Path

KV = re.compile(r"(\w+)=(\S+)")


def read(d, name):
    p = d / name
    return p.read_text() if p.exists() else ""


def num(x):
    try:
        return float(x)
    except (TypeError, ValueError):
        return None


def events(text, tag):
    out = []
    for line in text.splitlines():
        if f"{tag} event=" in line:
            out.append(dict(KV.findall(line[line.index(f"{tag} event="):])))
    return out


def run(d):
    cond_txt = read(d, "conditions.txt")
    cond = dict(KV.findall(cond_txt))
    bl = re.search(r"backlogs=([\d ]+?)\s+observer=", cond_txt)
    t0 = float(read(d, "t_rollout.txt").strip())
    revs = re.search(r"revision (\S+) -> (\S+)", read(d, "revisions.txt"))
    rev0, rev1 = (revs.group(1), revs.group(2)) if revs else (None, None)
    lat = dict(KV.findall(read(d, "api_latency.txt")))
    live = {}
    for k in ("before", "after"):
        m = re.search(r"total=(\d+)", read(d, f"count_{k}.txt"))
        live[k] = int(m.group(1)) if m else None
    t_end = num(read(d, "t_end.txt").strip())

    coord = events(read(d, "coord_events.txt"), "COORD")
    for c in coord:
        c["t"] = int(c["t_ms"]) / 1000 - t0 if "t_ms" in c else None
    coord = [c for c in coord if c["t"] is None or c["t"] >= -60]
    hooks = events(read(d, "hook_events.txt"), "HOOK")
    for h in hooks:
        h["t"] = int(h["t_ms"]) / 1000 - t0

    rate_change = re.search(r"from (\S+) on:(.*)", read(d, "rate_change.txt"))
    drain_start = re.search(r"drain of (\S+) .* from (\S+)", read(d, "drain_start.txt"))
    drain_end = dict(KV.findall(read(d, "drain_end.txt")))
    drain_txt = read(d, "drain.txt")
    drain = None
    if drain_start:
        ds = float(drain_start.group(2)) - t0
        de = float(drain_end["t_end"]) - t0 if "t_end" in drain_end else None
        drain = {"node": drain_start.group(1), "start": ds, "end": de,
                 "exit": drain_end.get("exit"),
                 "pdb_refusals": len(re.findall(r"disruption budget", drain_txt)),
                 "evicted": re.findall(r"pod/(\S+) evicted", drain_txt)}

    # snapshots: pod IPs by uid, unavailability, and the end of the rollout
    snaps = []
    with open(d / "k8s.ndjson") as f:
        for line in f:
            line = line.strip()
            if line:
                s = json.loads(line)
                if "pods" in s:
                    snaps.append(s)
    ip = {}
    max_unavail, t_done = 0, None
    for s in snaps:
        app = [p for p in s["pods"] if re.fullmatch(r"grace-\d+", p["name"])]
        for p in app:
            if p.get("ip"):
                ip.setdefault(p["uid"], p["ip"])
        t = s["t"] - t0
        if t < 0 or (t_end is not None and s["t"] > t_end):
            continue
        avail = sum(1 for p in app if p["ready"] == "True" and not p["deletion_ts"])
        max_unavail = max(max_unavail, 3 - avail)
        if t_done is None and len(app) == 3 and all(
                p["rev"] == rev1 and p["ready"] == "True" and not p["deletion_ts"] for p in app):
            t_done = t
    ready_events = [c["t"] for c in coord if c.get("event") == "ready" and c["t"] is not None and c["t"] >= 0]

    terms = []
    for r in csv.DictReader(open(d / "pods.csv")):
        dc = num(r["delete_call"]) if r.get("delete_call") not in (None, "") else num(r["deleted"])
        if dc is None or dc < -1:
            continue
        g_applied = num(r["del_grace"])
        ev = [c for c in coord if c.get("event") == "evict" and c.get("pod") == r["pod"]
              and abs(c["t"] - dc) <= 10 and num(c.get("grace")) == g_applied]
        by = "coordinator" if ev else ("drain" if drain and dc >= drain["start"] - 1 else "other")
        dec = None
        if ev:
            prior = [c for c in coord if c.get("event") == "decide" and c.get("pod") == r["pod"]
                     and c["t"] <= ev[0]["t"]]
            dec = prior[-1] if prior else None
        gone = next((c for c in coord if c.get("event") == "gone" and c.get("pod") == r["pod"]
                     and c["t"] >= dc), None) if ev else None
        node = f"grace@{ip.get(r['uid'])}"
        hb = next((h for h in hooks if h.get("event") == "drain_begin" and h.get("node") == node
                   and h["t"] >= dc - 2), None)
        he = next((h for h in hooks if h.get("event") == "drain_end" and h.get("node") == node
                   and hb and h["t"] >= hb["t"]), None)
        exited = num(r["exited"])
        terms.append({
            "run": d.name, "pod": r["pod"], "uid": r["uid"],
            "revision": "old" if r["rev"] == rev0 else ("new" if r["rev"] == rev1 else r["rev"]),
            "by": by, "delete_s": dc,
            "backlog_decide": dec.get("backlog") if dec else None,
            "basis": dec.get("basis") if dec else None,
            "rate_used": dec.get("rate_used") if dec else None,
            "g_decide": dec.get("g") if dec else None,
            "grace_applied": r["del_grace"],
            "hook_backlog": hb.get("backlog") if hb else None,
            "handed_off": he.get("handed_off") if he else None,
            "unplaced": he.get("unplaced") if he else None,
            "hook_s": round(he["t"] - hb["t"], 2) if hb and he else None,
            "exit_after_s": round(exited - dc, 2) if exited is not None else None,
            "exit": r["exit"], "reason": r["reason"],
            "censored": gone.get("censored") if gone else None,
            "measured_rate": gone.get("measured_rate") if gone else None,
        })

    summary = {
        "run": d.name, "delay_ms": cond.get("delay_ms"), "rate": cond.get("rate"),
        "rate_after": cond.get("rate_after"), "drain_during": cond.get("drain_during"),
        "backlogs": bl.group(1).strip() if bl else None,
        "kubectl_ms_without_delay": lat.get("kubectl_ms_without_delay"),
        "kubectl_ms_with_delay": lat.get("kubectl_ms_with_delay"),
        "coord_pass_ms_without_delay": lat.get("coordinator_pass_ms_without_delay"),
        "coord_pass_ms_with_delay": lat.get("coordinator_pass_ms_with_delay"),
        "rate_change_s": round(float(rate_change.group(1)) - t0, 2) if rate_change else None,
        "rollout_s": round(t_done, 2) if t_done is not None else None,
        "coord_last_ready_s": round(max(ready_events), 2) if ready_events else None,
        "max_unavailable": max_unavail,
        "drain_start_s": round(drain["start"], 2) if drain else None,
        "drain_end_s": round(drain["end"], 2) if drain and drain["end"] is not None else None,
        "drain_exit": drain["exit"] if drain else None,
        "drain_pdb_refusals": drain["pdb_refusals"] if drain else None,
        "drain_evicted": " ".join(drain["evicted"]) if drain else None,
        "coord_decides": sum(1 for c in coord if c.get("event") == "decide"),
        "coord_evicts": sum(1 for c in coord if c.get("event") == "evict"),
        "coord_evict_failed": sum(1 for c in coord if c.get("event") == "evict_failed"),
        "coord_errors": sum(1 for c in coord if c.get("event") == "error"),
        "terminations": len(terms),
        "live_before": live["before"], "live_after": live["after"],
        "lost": (live["before"] - live["after"]) if None not in live.values() else None,
        "timeout": (d / "timeout.txt").exists(),
    }
    return summary, terms


def show(s, terms):
    print(f"== {s['run']}: delay_ms={s['delay_ms']} rate={s['rate']} rate_after={s['rate_after']} "
          f"drain_during={s['drain_during']} backlogs={s['backlogs']}")
    print(f"  kubectl call from the host: {s['kubectl_ms_without_delay']} ms without the delay"
          + (f", {s['kubectl_ms_with_delay']} ms with it" if s["kubectl_ms_with_delay"] else ""))
    print(f"  one coordinator pass: {s['coord_pass_ms_without_delay']} ms without the delay"
          + (f", {s['coord_pass_ms_with_delay']} ms with it" if s["coord_pass_ms_with_delay"] else ""))
    if s["rate_change_s"] is not None:
        print(f"  rate change at {s['rate_change_s']} s")
    hdr = ("pod", "rev", "by", "delete_s", "backlog", "basis", "rate_used", "g", "grace", "hook_bl",
           "handed", "unpl", "hook_s", "exit_s", "exit", "censored")
    print("  " + " ".join(f"{h:>9}" for h in hdr))
    for t in terms:
        vals = (t["pod"], t["revision"], t["by"], t["delete_s"], t["backlog_decide"], t["basis"],
                t["rate_used"], t["g_decide"], t["grace_applied"], t["hook_backlog"], t["handed_off"],
                t["unplaced"], t["hook_s"], t["exit_after_s"], f"{t['exit']}/{t['reason']}", t["censored"])
        print("  " + " ".join(f"{'-' if v is None else str(v):>9}" for v in vals))
    print(f"  rollout: {s['rollout_s']} s until all three pods ran the new revision and were Ready "
          f"(coordinator's last ready event at {s['coord_last_ready_s']} s); "
          f"at most {s['max_unavailable']} application pod(s) unavailable at a time")
    if s["drain_start_s"] is not None:
        print(f"  drain: from {s['drain_start_s']} s to {s['drain_end_s']} s, exit {s['drain_exit']}, "
              f"{s['drain_pdb_refusals']} evictions refused by the disruption budget, "
              f"evicted: {s['drain_evicted']}")
    print(f"  coordinator: {s['coord_decides']} decisions, {s['coord_evicts']} evictions, "
          f"{s['coord_evict_failed']} failed evictions, {s['coord_errors']} errors")
    print(f"  live workers: {s['live_before']} before, {s['live_after']} after (lost {s['lost']})"
          + ("  TIMEOUT" if s["timeout"] else ""))


def main():
    args = sys.argv[1:]
    prefix = None
    if "--csv" in args:
        i = args.index("--csv")
        prefix = args[i + 1]
        del args[i:i + 2]
    runs, rows = [], []
    for a in args:
        try:
            s, t = run(Path(a))
        except (OSError, ValueError, KeyError) as e:
            print(f"== {a}: cannot summarize ({e!r})")
            continue
        show(s, t)
        runs.append(s)
        rows.extend(t)
    if prefix and runs:
        with open(f"{prefix}_runs.csv", "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=list(runs[0]))
            w.writeheader()
            w.writerows(runs)
        if rows:
            with open(f"{prefix}.csv", "w", newline="") as f:
                w = csv.DictWriter(f, fieldnames=list(rows[0]))
                w.writeheader()
                w.writerows(rows)


if __name__ == "__main__":
    main()
