#!/usr/bin/env python3
"""Turn a k8s_recorder.py NDJSON trace into per-pod termination timelines.

For every pod that received a DELETE during the trace it reports:
  deleted      first snapshot with metadata.deletionTimestamp set (time the DELETE was accepted)
  spec_grace   the pod's own spec.terminationGracePeriodSeconds (fixed when the pod was created)
  del_grace    metadata.deletionGracePeriodSeconds: the grace the API server recorded for this
               deletion and the kubelet enforces
  tmpl_grace   the owning workload's template grace (Deployment/StatefulSet) at that moment
  rev          the pod's template revision (pod-template-hash / controller-revision-hash)
  ep_term      first snapshot where its endpoint was marked terminating (or had disappeared)
  exited       container finishedAt (if the snapshot caught it), exit code and reason
  gone         first snapshot where the pod object no longer exists
Times are seconds relative to t0 (the first snapshot, or --t0 unix seconds).

It also prints every change of the workload's template grace (the template patches) and writes
pods.csv and templates.csv next to the trace.

Usage:  python3 trace_analyze.py TRACE.ndjson [--t0 UNIX_SECONDS]
"""
import csv
import json
import os
import sys
from datetime import datetime


def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp() if s else None


def main():
    path = sys.argv[1]
    t0 = None
    if "--t0" in sys.argv:
        t0 = float(sys.argv[sys.argv.index("--t0") + 1])
    snaps = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            rec = json.loads(line)
            if "pods" in rec:
                snaps.append(rec)
    if not snaps:
        sys.exit("no snapshots")
    t0 = t0 if t0 is not None else snaps[0]["t"]

    pods = {}         # uid -> timeline record
    templates = []    # (t, kind, name, generation, template_grace)
    last_tmpl = {}
    for i, s in enumerate(snaps):
        t = s["t"]
        # workload template grace over time (Deployments and StatefulSets only)
        for o in s.get("owners", []):
            if o["kind"] not in ("Deployment", "StatefulSet"):
                continue
            key = (o["kind"], o["name"])
            val = (o.get("generation"), o.get("template_grace"))
            if last_tmpl.get(key) != val:
                last_tmpl[key] = val
                templates.append({"t": round(t - t0, 2), "kind": o["kind"], "name": o["name"],
                                  "generation": val[0], "template_grace": val[1]})
        tmpl_now = {k[1]: v[1] for k, v in last_tmpl.items()}
        wl_grace = next(iter(tmpl_now.values()), None)
        eps = {e["pod"]: e for e in s.get("eps", [])}
        seen = set()
        for p in s["pods"]:
            uid = p["uid"]
            seen.add(uid)
            r = pods.setdefault(uid, {"pod": p["name"], "uid": uid, "rev": p.get("rev"),
                                      "created": round(ts(p["created"]) - t0, 2) if p.get("created") else None,
                                      "spec_grace": p.get("spec_grace"), "deleted": None,
                                      "del_grace": None, "tmpl_grace": None, "ep_term": None,
                                      "exited": None, "exit": None, "reason": None, "gone": None,
                                      "first_seen": round(t - t0, 2)})
            if p.get("deletion_ts") and r["deleted"] is None:
                r["deleted"] = round(t - t0, 2)
                r["del_grace"] = p.get("deletion_grace")
                r["tmpl_grace"] = wl_grace
                # deletionTimestamp = DELETE time + grace; recover the DELETE time exactly
                if p.get("deletion_grace") is not None:
                    r["delete_call"] = round(ts(p["deletion_ts"]) - p["deletion_grace"] - t0, 2)
            e = eps.get(p["name"])
            if r["deleted"] is not None and r["ep_term"] is None:
                if e is None or e.get("terminating") or e.get("ready") is False:
                    r["ep_term"] = round(t - t0, 2)
            if p.get("finished") and r["exited"] is None:
                r["exited"] = round(ts(p["finished"]) - t0, 2)
                r["exit"], r["reason"] = p.get("exit"), p.get("reason")
        for uid, r in pods.items():
            if uid not in seen and r["gone"] is None and i > 0:
                r["gone"] = round(t - t0, 2)

    rows = sorted((r for r in pods.values() if r["deleted"] is not None),
                  key=lambda r: r.get("delete_call", r["deleted"]))
    out_dir = os.path.dirname(os.path.abspath(path))
    cols = ["pod", "uid", "rev", "created", "spec_grace", "delete_call", "deleted", "del_grace",
            "tmpl_grace", "ep_term", "exited", "exit", "reason", "gone"]
    with open(os.path.join(out_dir, "pods.csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=cols, extrasaction="ignore")
        w.writeheader()
        for r in rows:
            w.writerow({c: r.get(c) for c in cols})
    with open(os.path.join(out_dir, "templates.csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["t", "kind", "name", "generation", "template_grace"])
        w.writeheader()
        w.writerows(templates)

    print(f"t0 = {t0:.3f} (unix s); {len(snaps)} snapshots over {snaps[-1]['t'] - t0:.1f} s")
    print("\nworkload template grace changes:")
    for x in templates:
        print(f"  t={x['t']:8.2f}  {x['kind']}/{x['name']}  generation={x['generation']}  template_grace={x['template_grace']}")
    print("\npods that received a DELETE:")
    hdr = f"  {'pod':28} {'rev':11} {'spec':>4} {'DELETE':>8} {'delGr':>5} {'tmpl':>4} {'epTerm':>7} {'exited':>7} {'exit':>4} {'gone':>7}"
    print(hdr)
    for r in rows:
        def f(v, w=7):
            return f"{v:>{w}}" if v is not None else f"{'-':>{w}}"
        print(f"  {r['pod']:28} {str(r['rev']):11} {f(r['spec_grace'],4)} {f(r.get('delete_call', r['deleted']),8)} "
              f"{f(r['del_grace'],5)} {f(r['tmpl_grace'],4)} {f(r['ep_term'])} {f(r['exited'])} {f(r['exit'],4)} {f(r['gone'])}")
    mism = [r for r in rows if r["del_grace"] is not None and r["tmpl_grace"] is not None
            and r["del_grace"] != r["tmpl_grace"]]
    print(f"\n{len(rows)} deletions; {len(mism)} enforced a grace different from the template value at that moment")


if __name__ == "__main__":
    main()
