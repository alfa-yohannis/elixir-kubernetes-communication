#!/usr/bin/env python3
"""Order of events for every coordinated termination in one or more trace directories.

Merges three sources, all wall-clock:
  * coord_events.txt  the coordinator's COORD lines (decide, evict, gone, ready; milliseconds)
  * hook_events.txt   the departing pod's HOOK/TERM lines (preStop drain, SIGTERM path; milliseconds)
  * k8s.ndjson        the recorder's API snapshots every 0.5 s (deletion seen, endpoint conditions,
                      pod Ready condition, container finishedAt (1 s resolution), object gone)
and prints, per termination, each event's time in seconds after the eviction was accepted. Writes
events.csv into each trace directory.

Usage:  python3 trace_events.py DIR [DIR ...]
"""
import csv
import json
import os
import re
import sys
from datetime import datetime

KV = re.compile(r"(\w+)=(\S+)")


def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp() if s else None


def kv(line):
    return dict(KV.findall(line))


def load(d):
    coord = [kv(l) for l in open(os.path.join(d, "coord_events.txt")) if "COORD event" in l]
    hooks = [kv(l) for l in open(os.path.join(d, "hook_events.txt"))
             if "HOOK event" in l or "TERM event" in l]
    for l, h in zip([l for l in open(os.path.join(d, "hook_events.txt"))
                     if "HOOK event" in l or "TERM event" in l], hooks):
        h["src"] = "HOOK" if "HOOK event" in l else "TERM"
    snaps = [json.loads(l) for l in open(os.path.join(d, "k8s.ndjson")) if l.strip()]
    snaps = [s for s in snaps if "pods" in s]
    return coord, hooks, snaps


def terminations(coord):
    """Pair decide/evict/gone/ready lines into one record per coordinated termination."""
    out, cur = [], None
    for c in coord:
        e = c.get("event")
        if e == "decide":
            cur = {"pod": c["pod"], "uid": c["uid"], "backlog": int(c["backlog"]), "basis": c["basis"],
                   "rate_used": c["rate_used"], "g": int(c["g"]), "g_max_all": int(c["g_max_all"]),
                   "reason": c.get("reason"), "t_decide": int(c["t_ms"]) / 1000}
        elif e in ("evict", "delete") and cur and c["pod"] == cur["pod"]:
            cur["t_evict"] = int(c["t_ms"]) / 1000
        elif e == "gone" and cur and c["uid"] == cur["uid"]:
            cur["t_gone_coord"] = int(c["t_ms"]) / 1000
            cur["elapsed_coord"] = int(c["elapsed_ms"]) / 1000
            cur["censored"] = c["censored"]
        elif e == "ready" and cur and c["pod"] == cur["pod"] and "t_gone_coord" in cur:
            cur["t_ready"] = int(c["t_ms"]) / 1000
            out.append(cur)
            cur = None
    if cur and "t_evict" in cur:
        out.append(cur)
    return out


def main():
    for d in sys.argv[1:]:
        coord, hooks, snaps = load(d)
        # the coordinator's log may carry earlier runs: keep the terminations of this trace only
        start = None
        for name in ("t_rollout.txt", "t0.txt"):
            if os.path.exists(os.path.join(d, name)):
                start = float(open(os.path.join(d, name)).read().strip())
                break
        start = start if start is not None else snaps[0]["t"]
        rows = []
        for r in terminations(coord):
            uid, t0 = r["uid"], r.get("t_evict")
            if t0 is None or t0 < start - 1:
                continue
            ip = None
            ev = {}
            for s in snaps:
                p = next((p for p in s["pods"] if p["uid"] == uid), None)
                if p is None:
                    if "seen" in ev and "gone_api" not in ev and s["t"] > t0:
                        ev["gone_api"] = s["t"]
                    continue
                ev["seen"] = True
                ip = ip or p.get("ip")
                if s["t"] < t0 - 1:
                    continue
                if p.get("deletion_ts") and "deletion_seen" not in ev:
                    ev["deletion_seen"] = s["t"]
                    ev["applied_grace"] = p.get("deletion_grace")
                    ev["spec_grace"] = p.get("spec_grace")
                if p.get("deletion_ts") and p.get("ready") == "False" and "pod_not_ready" not in ev:
                    ev["pod_not_ready"] = s["t"]
                e = next((e for e in s.get("eps", []) if e["pod"] == p["name"]), None)
                if p.get("deletion_ts"):
                    if (e is None or e.get("terminating")) and "ep_terminating" not in ev:
                        ev["ep_terminating"] = s["t"]
                    if (e is None or e.get("serving") is False) and "ep_not_serving" not in ev:
                        ev["ep_not_serving"] = s["t"]
                if p.get("finished") and "exit" not in ev:
                    ev["exit"] = ts(p["finished"])
                    ev["exit_code"] = p.get("exit")
            node = f"grace@{ip}" if ip else None
            hk = [h for h in hooks if h.get("node") == node and t0 - 1 <= int(h["t_ms"]) / 1000 <= t0 + 400]
            for h in hk:
                key = {("HOOK", "drain_begin"): "hook_begin", ("HOOK", "drain_end"): "hook_end",
                       ("TERM", "begin"): "sigterm"}.get((h["src"], h["event"]))
                if key and key not in ev:
                    ev[key] = int(h["t_ms"]) / 1000
                if h["src"] == "HOOK" and h["event"] == "drain_end":
                    ev["handed_off"] = h.get("handed_off")
                    ev["unplaced"] = h.get("unplaced")
                    ev["hook_result"] = h.get("result")
            rel = lambda k: round(ev[k] - t0, 2) if k in ev else None
            rows.append({
                "pod": r["pod"], "uid": uid, "backlog": r["backlog"], "basis": r["basis"],
                "rate_used": r["rate_used"], "g": r["g"], "g_max_all": r["g_max_all"],
                "applied_grace": ev.get("applied_grace"), "spec_grace": ev.get("spec_grace"),
                "decide": round(r["t_decide"] - t0, 2), "evict": 0.0,
                "deletion_seen": rel("deletion_seen"), "hook_begin": rel("hook_begin"),
                "ep_terminating": rel("ep_terminating"), "pod_not_ready": rel("pod_not_ready"),
                "ep_not_serving": rel("ep_not_serving"), "hook_end": rel("hook_end"),
                "sigterm": rel("sigterm"), "exit": rel("exit"), "exit_code": ev.get("exit_code"),
                "gone_api": rel("gone_api"),
                "gone_coord": round(r["t_gone_coord"] - t0, 2) if "t_gone_coord" in r else None,
                "replacement_ready": round(r["t_ready"] - t0, 2) if "t_ready" in r else None,
                "handed_off": ev.get("handed_off"), "unplaced": ev.get("unplaced"),
                "hook_result": ev.get("hook_result"), "censored": r.get("censored"),
            })
        cols = list(rows[0].keys()) if rows else []
        with open(os.path.join(d, "events.csv"), "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=cols)
            w.writeheader()
            w.writerows(rows)
        print(f"== {d}")
        for x in rows:
            print("  " + " ".join(f"{k}={v}" for k, v in x.items()))


if __name__ == "__main__":
    main()
