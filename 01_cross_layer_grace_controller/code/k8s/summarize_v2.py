#!/usr/bin/env python3
"""Print the numbers that the paper's Kubernetes passages take from the revised design's traces.

It reads, and never changes, these entries of the data directory: trace_v2_cold, trace_v2_warm,
trace_v2_beyond, trace_drain, trace_faults_v2 and k8s_coord_overhead.txt. It prints one group per
passage of paper/main.tex:
  1. Table tab:trace-v2, one row per coordinated termination
  2. RQ11, the paragraph "The revised design"
  3. Table tab:trace-order and the paragraph "Order of events"
  4. The paragraph "Node drains"
  5. RQ13, beyond the cap
  6. The paragraph "Fail-safe validation" and Table tab:faults
  7. RQ4, the coordinator's overhead

Times are seconds after the coordinator's eviction (the t_ms of its evict line). A time is given
three ways: raw, at the resolution of its source (log stamps in ms, API snapshots every 0.5 s, a
container's finishedAt in whole seconds); rounded to 0.01 s as trace_events.py writes it to
events.csv; and at the paper's precision. Table tab:trace-v2 rounds the raw value (to the ms) half up;
the other passages round the 0.01 s value half up, and steps 6 to 10 of tab:trace-order subtract the
0.01 s values of two events.

"paper:" is the value in main.tex for the final traces of 7 Dec 2026, made one at a time after the
other experiments had finished, and "<< differs" marks a value that is not the paper's. A few paper
values do not come from these files; their lines say so.

Usage:  python3 code/k8s/summarize_v2.py [data_dir]
"""
import glob
import json
import os
import re
import sys
import traceback
from datetime import datetime, timezone
from decimal import ROUND_HALF_UP, Decimal

KV = re.compile(r"(\w+)=(\S+)")
STAMP = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z) ")
LIVE = re.compile(r"LIVE total=(\d+)")
RETRY_S = 5  # kubectl drain retries an eviction the disruption budget refused every 5 s

# The coordinated terminations of Table tab:trace-v2: key, label in the table, trace directory, and
# the file holding the start of the run (earlier lines of the coordinator's log are skipped).
RUNS = [("cold", "Rollout, cold", "trace_v2_cold", "t_rollout.txt"),
        ("warm", "Rollout, warm", "trace_v2_warm", "t_rollout.txt"),
        ("drain", "Drain, coordinated", "trace_drain", "t_coordinated.txt"),
        ("beyond", "Beyond cap", "trace_v2_beyond", "t_rollout.txt")]

# Table tab:trace-v2 as printed in main.tex: pod, backlog, basis, applied, largest need, hook done,
# gone, lost.
# The paper prints "--" where this script prints "-": kubectl drain evicted the coordinator before it saw
# the last pod of the coordinated drain go.
PAPER_TABLE = {
    "cold": [("grace-2", "300", "no history", "120", "120", "30.3", "33.3", "0"),
             ("grace-1", "304", "0.5 x 9.00/s", "74", "74", "30.8", "33.5", "0"),
             ("grace-0", "351", "0.5 x 9.09/s", "83", "83", "35.5", "37.1", "0")],
    "warm": [("grace-2", "50", "0.5 x 9.45/s", "17", "70", "5.1", "7.2", "0"),
             ("grace-1", "172", "0.5 x 6.99/s", "55", "100", "17.4", "20.2", "0"),
             ("grace-0", "420", "0.5 x 8.50/s", "105", "105", "42.5", "44.2", "0")],
    "drain": [("grace-2", "0", "empty backlog", "6", "120", "0.0", "2.4", "0"),
              ("grace-1", "200", "no history", "120", "120", "20.2", "22.7", "0"),
              ("grace-0", "107", "0.5 x 8.79/s", "30", "30", "10.8", "-", "0")],
    "beyond": [("grace-2", "1500", "0.5 x 9.51/s", "120", "120", "cut at 120", "123.6", "300"),
               ("grace-1", "597", "no history", "120", "120", "60.5", "62.2", "0"),
               ("grace-0", "890", "0.5 x 9.60/s", "120", "120", "90.3", "93.3", "0")],
}
COLS = ("Pod", "Backlog", "Basis", "Applied", "Largest need", "Hook done", "Gone", "Lost")

DIFFERS = []  # labels of the lines whose value is not the paper's


# ---- reading the files ------------------------------------------------------------------------------

def kv(line):
    return dict(KV.findall(line))


def iso(s):
    """An RFC 3339 time such as 2026-12-07T05:25:37.883867777Z, in unix seconds."""
    head, _, frac = s.rstrip("Z").partition(".")
    return datetime.fromisoformat(head + "+00:00").timestamp() + (float("0." + frac) if frac else 0.0)


def lines(p):
    """The lines of a text file, or [] if it does not exist."""
    if not os.path.exists(p):
        return []
    with open(p) as f:
        return f.read().splitlines()


def seconds(d, name):
    """The unix time held by a one-line file (t_rollout.txt, t0.txt, F1_t_kill.txt, ...), or None."""
    x = lines(os.path.join(d, name))
    return float(x[0].strip()) if x else None


def live(d, name, label):
    """Live workers on the line "<label>: LIVE total=N ..." of a count file, or None."""
    for line in lines(os.path.join(d, name)):
        m = LIVE.search(line)
        if m and line.startswith(label + ":"):
            return int(m.group(1))
    return None


def coord_log(p):
    """The COORD lines of a coordinator log as dicts. t is the line's t_ms in s (None for
    evict_failed and error lines, which carry none); stamp is the kubectl --timestamps time of a raw
    log line, or None."""
    out = []
    for line in lines(p):
        if "COORD event=" not in line:
            continue
        c = kv(line[line.index("COORD event="):])
        m = STAMP.match(line)
        c["stamp"] = iso(m.group(1)) if m else None
        c["t"] = int(c["t_ms"]) / 1000 if "t_ms" in c else None
        c["text"] = line
        out.append(c)
    return out


def pod_log(p):
    """The HOOK and TERM lines of the application pods (hook_events.txt)."""
    out = []
    for line in lines(p):
        src = "HOOK" if "HOOK event=" in line else "TERM" if "TERM event=" in line else None
        if src:
            h = kv(line[line.index(src + " event="):])
            h["src"], h["t"] = src, int(h["t_ms"]) / 1000
            out.append(h)
    return out


def snapshots(p):
    """The recorder's API snapshots (k8s.ndjson)."""
    out = []
    for line in lines(p):
        try:
            s = json.loads(line)
        except ValueError:
            continue  # an empty or cut-off line
        if "pods" in s:
            out.append(s)
    return out


def terminations(coord):
    """One record per coordinated termination, pairing decide, evict, gone and ready lines as
    trace_events.py does. Also keeps the bias of the latest start line."""
    out, cur, bias = [], None, None
    for c in coord:
        e = c.get("event")
        if e == "start":
            bias = c.get("bias")
        elif e == "decide":
            cur = {"pod": c["pod"], "uid": c["uid"], "backlog": int(c["backlog"]), "basis": c["basis"],
                   "rate_hist": c.get("rate_hist"), "rate_used": c.get("rate_used"), "g": int(c["g"]),
                   "g_max_all": int(c["g_max_all"]), "reason": c.get("reason"), "decide": c["t"],
                   "bias": bias}
        elif e in ("evict", "delete") and cur and c["pod"] == cur["pod"]:
            cur["evict"] = c["t"]
        elif e == "gone" and cur and c["uid"] == cur["uid"]:
            cur.update(gone_coord=c["t"], censored=c["censored"], measured_rate=c.get("measured_rate"))
        elif e == "ready" and cur and c["pod"] == cur["pod"] and "gone_coord" in cur:
            cur["ready"] = c["t"]
            out.append(cur)
            cur = None
    if cur and "evict" in cur:
        out.append(cur)
    return out


def timeline(term, snaps, hooks):
    """The API and pod events of one termination, in unix seconds, found as trace_events.py finds
    them: API events in the snapshots by pod uid, hook lines by the pod's IP (node=grace@<ip>)."""
    uid, t0 = term["uid"], term["evict"]
    ev, ip = {}, None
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
            ev.update(deletion_seen=s["t"], applied=p.get("deletion_grace"), spec=p.get("spec_grace"),
                      deletion_ts=p["deletion_ts"])
        if p.get("deletion_ts") and p.get("ready") == "False" and "pod_not_ready" not in ev:
            ev["pod_not_ready"] = s["t"]
        e = next((e for e in s.get("eps", []) if e["pod"] == p["name"]), None)
        if p.get("deletion_ts"):
            if (e is None or e.get("terminating")) and "ep_terminating" not in ev:
                ev["ep_terminating"] = s["t"]
            if (e is None or e.get("serving") is False) and "ep_not_serving" not in ev:
                ev["ep_not_serving"] = s["t"]
        if p.get("finished") and "exit" not in ev:
            ev.update(exit=iso(p["finished"]), exit_code=p.get("exit"), finished=p["finished"])
    ev["ip"] = ip
    node = f"grace@{ip}" if ip else None
    keys = {("HOOK", "drain_begin"): "hook_begin", ("HOOK", "drain_end"): "hook_end",
            ("TERM", "begin"): "sigterm", ("TERM", "end"): "term_end"}
    for h in hooks:
        key = keys.get((h["src"], h.get("event")))
        if not key or key in ev or h.get("node") != node or not t0 - 1 <= h["t"] <= t0 + 400:
            continue
        ev[key] = h["t"]
        if key == "hook_begin":
            ev["hook_backlog"] = int(h["backlog"])
            ev["hook_rate"] = float(h["rate"].split("/")[0])
        elif key == "hook_end":
            ev["handed_off"], ev["unplaced"] = int(h["handed_off"]), int(h["unplaced"])
        elif key == "sigterm":
            ev["term_backlog"] = int(h["backlog"])
        elif key == "term_end":
            ev["term_lost"] = int(h["lost"])
    return ev


def pods_api(snaps):
    """Per pod uid, from the snapshots: name, IP, first Ready, the first snapshot showing its deletion
    with the deletion's grace and the DELETE time (deletionTimestamp minus grace, whole seconds),
    finishedAt, exit code, and gone (the first snapshot without it)."""
    pods = {}
    for i, s in enumerate(snaps):
        here = set()
        for p in s["pods"]:
            r = pods.setdefault(p["uid"], {"name": p["name"], "uid": p["uid"], "ip": None,
                                           "first_seen": s["t"]})
            here.add(p["uid"])
            r["ip"] = r["ip"] or p.get("ip")
            if p.get("ready") == "True" and "ready" not in r:
                r["ready"] = s["t"]
            if p.get("deletion_ts") and "deleted" not in r:
                r.update(deleted=s["t"], del_grace=p.get("deletion_grace"), deletion_ts=p["deletion_ts"])
                if p.get("deletion_grace") is not None:
                    r["delete_call"] = iso(p["deletion_ts"]) - p["deletion_grace"]
            if p.get("finished") and "exit" not in r:
                r.update(exit=iso(p["finished"]), exit_code=p.get("exit"))
        for uid, r in pods.items():
            if uid not in here and "gone" not in r and i > 0:
                r["gone"] = s["t"]
    return pods


def sigterm_notice(d, ip, after):
    """The BEAM's "SIGTERM received" line, at or after unix time `after`, in the log of the pod whose
    hook logged node=grace@<ip>: (unix time from the kubectl stamp, file name), or (None, None)."""
    node = re.compile(r"node=grace@" + re.escape(ip) + r"(\s|$)")
    for p in sorted(glob.glob(os.path.join(d, "log_grace-*.txt"))):
        if "operator" in os.path.basename(p):
            continue
        text = lines(p)
        if not any(node.search(x) for x in text):
            continue
        for x in text:
            m = STAMP.match(x)
            if m and "SIGTERM received" in x and iso(m.group(1)) >= after:
                return iso(m.group(1)), os.path.basename(p)
    return None, None


# ---- rounding and output ----------------------------------------------------------------------------

def cs(x):
    """A time in s as events.csv holds it: Python's round to 0.01 s."""
    return round(x, 2)


def hu(x, nd):
    """x rounded half up to nd decimals from its shortest decimal form (95.25 -> 95.3)."""
    return str(Decimal(repr(x)).quantize(Decimal(1).scaleb(-nd), rounding=ROUND_HALF_UP))


def raw_t(x, nd=1):
    """A time raw and as in events.csv, with a note when rounding the raw value directly would give
    another paper value than rounding the 0.01 s one."""
    s = f"{x:.3f} ({cs(x):.2f})"
    if hu(round(x, 3), nd) != hu(cs(x), nd):
        s += f" (rounding the raw value gives {hu(round(x, 3), nd)})"
    return s


def ms(x):
    return f"{x * 1000:.0f} ms"


def rng(vals, fmt):
    if not vals:
        return "-"
    lo, hi = fmt(min(vals)), fmt(max(vals))
    return lo if lo == hi else f"{lo}-{hi}"


def show(label, value, paper=None, raw=None, same=None):
    """One output line: label, value, [raw values], and the paper's value."""
    line = f"  {label}: {value}"
    if raw:
        line += f"   [{raw}]"
    if paper is not None:
        line += f"   paper: {paper}"
        if same is None:
            same = str(value) == str(paper)
        if not same:
            line += "   << differs"
            DIFFERS.append(label)
    print(line)


def basis_text(t):
    b = t["basis"]
    if b == "no_history":
        return "no history"
    if b == "empty":
        return "empty backlog"
    if b == "probe_unreachable":
        return "probe unreachable"
    if b == "history":
        bias = t["bias"]
        if bias is None:  # no start line in this log: recover the bias from the rates
            bias = f"{float(t['rate_used']) / float(t['rate_hist']):.2g}"
        return f"{bias} x {t['rate_hist']}/s"
    return f"{b}, rate used {t['rate_used']}/s"


# ---- loading the coordinated terminations -------------------------------------------------------------

def load_run(data, key, dirname, start_file):
    d = os.path.join(data, dirname)
    coord = coord_log(os.path.join(d, "coord_events.txt"))
    hooks = pod_log(os.path.join(d, "hook_events.txt"))
    snaps = snapshots(os.path.join(d, "k8s.ndjson"))
    start = seconds(d, start_file) or seconds(d, "t0.txt") or snaps[0]["t"]
    terms = [t for t in terminations(coord) if t["evict"] >= start - 1]
    for t in terms:
        t["ev"] = timeline(t, snaps, hooks)
    if key == "drain":
        before = live(d, "counts.txt", "coordinated before")
        after = live(d, "counts.txt", "coordinated after")
    else:
        before, after = live(d, "count_before.txt", "before"), live(d, "count_after.txt", "after")
    # Lost per termination: what the pod's own log reports (the hook's unplaced workers plus the
    # SIGTERM path's lost ones). A pod killed before its hook returned reports nothing; if it is the
    # only one in the run, it lost the run's live workers before minus after, less the others' losses.
    for t in terms:
        ev = t["ev"]
        if "hook_end" in ev:
            t["lost"] = ev["unplaced"] + ev.get("term_lost", 0)
            t["lost_src"] = f"hook unplaced {ev['unplaced']} + TERM lost {ev.get('term_lost', '(no line)')}"
        else:
            t["lost"], t["lost_src"] = None, "no drain_end line"
    unknown = [t for t in terms if t["lost"] is None]
    if len(unknown) == 1 and before is not None and after is not None:
        known = sum(t["lost"] for t in terms if t["lost"] is not None)
        unknown[0]["lost"] = before - after - known
        unknown[0]["lost_src"] = f"live workers {before} before - {after} after - {known} lost by the others"
    return {"dir": d, "terms": terms, "snaps": snaps, "hooks": hooks, "coord": coord,
            "before": before, "after": after}


# ---- 1. Table tab:trace-v2 ----------------------------------------------------------------------------

def table_row(t):
    ev, t0 = t["ev"], t["evict"]
    applied = ev.get("applied", t["g"])
    if "hook_end" in ev:
        hook = hu(round(ev["hook_end"] - t0, 3), 1)
    else:
        hook = f"cut at {applied}" if t.get("censored") == "true" else "no drain_end"
    gone = hu(round(t["gone_coord"] - t0, 3), 1) if "gone_coord" in t else "-"
    lost = "?" if t["lost"] is None else str(t["lost"])
    return (t["pod"], str(t["backlog"]), basis_text(t), str(applied), str(t["g_max_all"]), hook, gone, lost)


def section1(runs):
    print("\n== 1. Table tab:trace-v2: every coordinated termination")
    print("   Hook done and Gone in s after the eviction; the line under each row gives them raw and"
          " as in events.csv (0.01 s).")
    print(f"   {'Run':19} {'Pod':8} {'Backlog':>7}  {'Basis':14} {'Applied':>7} {'Largest need':>12}"
          f" {'Hook done':>10} {'Gone':>6} {'Lost':>5}")
    for key, label, _, _ in RUNS:
        run = runs.get(key)
        if run is None:
            print(f"   {label:19} (trace missing)")
            DIFFERS.append(f"tab:trace-v2 {label}: trace missing")
            continue
        paper = PAPER_TABLE.get(key, [])
        for i, t in enumerate(run["terms"]):
            row = table_row(t)
            print(f"   {label if i == 0 else '':19} {row[0]:8} {row[1]:>7}  {row[2]:14} {row[3]:>7}"
                  f" {row[4]:>12} {row[5]:>10} {row[6]:>6} {row[7]:>5}")
            ev, t0 = t["ev"], t["evict"]
            parts = []
            if "hook_end" in ev:
                parts.append(f"hook done {raw_t(ev['hook_end'] - t0)}")
            if "gone_coord" in t:
                parts.append(f"gone {raw_t(t['gone_coord'] - t0)}")
            parts.append(f"coordinator g {t['g']}, deletion grace (API) {ev.get('applied', '-')}"
                         + ("" if ev.get("applied") == t["g"] else " << API and coordinator differ"))
            parts.append(f"lost: {t['lost_src']}")
            print("        raw: " + "; ".join(parts))
            if i < len(paper):
                diff = [c for c, a, b in zip(COLS, row, paper[i]) if a != b]
                note = "" if not diff else "   << differs: " + ", ".join(diff)
                print("        paper: " + " | ".join(paper[i]) + note)
                if diff:
                    DIFFERS.append(f"tab:trace-v2 {label} {row[0]}: " + ", ".join(diff))
            else:
                print("        paper: no such row")
                DIFFERS.append(f"tab:trace-v2 {label}: extra row {row[0]}")
        if len(run["terms"]) < len(paper):
            print(f"        paper has {len(paper)} rows here, the trace {len(run['terms'])}")
            DIFFERS.append(f"tab:trace-v2 {label}: missing rows")
        print(f"        live workers before -> after: {run['before']} -> {run['after']}")


# ---- 2. RQ11 "The revised design" -----------------------------------------------------------------------

def section2(runs):
    print('\n== 2. RQ11, paragraph "The revised design"')
    six = runs["cold"]["terms"] + runs["warm"]["terms"]
    fr = [((t["ev"]["hook_end"] - t["evict"]) / t["ev"]["applied"] * 100, t) for t in six
          if "hook_end" in t["ev"] and t["ev"].get("applied")]
    lo, hi = min(fr, key=lambda x: x[0]), max(fr, key=lambda x: x[0])

    def one(x):
        share, t = x
        return f"{share:.2f}% ({t['pod']}, {t['ev']['hook_end'] - t['evict']:.3f}/{t['ev']['applied']})"
    show('"The hooks returned after .. to ..% of their grace" (hook done / applied grace, six rollout'
         ' terminations)', f"{hu(round(lo[0], 6), 0)} to {hu(round(hi[0], 6), 0)}", "25 to 43",
         f"{one(lo)} to {one(hi)}; all: " + ", ".join(f"{x:.1f}" for x, _ in fr))
    c, w = runs["cold"], runs["warm"]
    ok = c["before"] == c["after"] and w["before"] == w["after"]
    show('"all 1,000 workers survived both rollouts" (live after, cold + warm)', c["after"] + w["after"],
         1000, f"cold {c['before']} -> {c['after']}, warm {w['before']} -> {w['after']}"
         + ("" if ok else "; NOT all survived"), same=ok and c["after"] + w["after"] == 1000)
    wt = w["terms"]
    show('"the largest need at each decision ...: 70, 100, and 105 s in the second rollout" (g_max_all, warm)',
         ", ".join(str(t["g_max_all"]) for t in wt), "70, 100, 105")
    show('"against the 17, 55, and 105 s it applied" (deletion grace, warm)',
         ", ".join(str(t["ev"].get("applied")) for t in wt), "17, 55, 105")
    extra = sum(t["g_max_all"] - t["ev"].get("applied", t["g"]) for t in wt)
    show('"98 s more reserved over three terminations" (sum of largest need - applied, warm)', extra, 98,
         "cold rollout: " + str(sum(t["g_max_all"] - t["ev"].get("applied", t["g"])
                                    for t in c["terms"])))
    last = wt[-1]
    show('"the last pod of the second rollout, holding 420 workers, got 105 s"',
         f"{last['backlog']} workers, {last['ev'].get('applied')} s", "420 workers, 105 s")
    same_g = all(t["ev"].get("applied") == t["g"] for t in six)
    spec = sorted({t["ev"].get("spec") for t in six}, key=str)
    tmpl = sorted({o.get("template_grace") for r in (c, w) for s in r["snaps"] for o in s.get("owners", [])
                   if o.get("kind") == "StatefulSet"}, key=str)
    show('"In all six terminations the grace recorded on the deletion was the coordinator\'s value"',
         "yes" if same_g else "no", "yes")
    show('"every pod\'s spec and the template kept 120 s" (spec grace of the deleted pods; template grace)',
         f"spec {', '.join(map(str, spec))}; template {', '.join(map(str, tmpl))}", "spec 120; template 120")
    first = c["terms"][0]
    show('"The fresh coordinator ... gave its first pod g_max" (cold, first decision)',
         f"{first['ev'].get('applied')} s, {basis_text(first)}", "120 s, no history")


# ---- 3. Table tab:trace-order and "Order of events" ------------------------------------------------------

def section3(runs):
    print('\n== 3. Table tab:trace-order and paragraph "Order of events" (the six rollout terminations)')
    six = runs["cold"]["terms"] + runs["warm"]["terms"]
    keys = ("hook_begin", "deletion_seen", "ep_terminating", "pod_not_ready", "ep_not_serving", "hook_end",
            "sigterm", "exit", "gone_api")
    rows = []
    for t in six:
        ev, t0 = t["ev"], t["evict"]
        raw = {k: ev[k] - t0 for k in keys if k in ev}
        for k in ("gone_coord", "ready"):
            if k in t:
                raw[k] = t[k] - t0
        rows.append({"pod": t["pod"], "raw": raw, "csv": {k: cs(v) for k, v in raw.items()},
                     "exit_code": ev.get("exit_code"), "term_backlog": ev.get("term_backlog")})
    print("   per termination, s after the eviction as in events.csv:")
    for r in rows:
        print("     " + f"{r['pod']}: " + " ".join(f"{k}={v:.2f}" for k, v in r["csv"].items()))
    for k in keys + ("gone_coord", "ready"):
        n = sum(k not in r["raw"] for r in rows)
        if n:
            print(f"   note: {k} is missing for {n} of {len(rows)} terminations; its ranges cover the others")

    def raw_of(k):
        return [r["raw"][k] for r in rows if k in r["raw"]]

    def csv_of(k):
        return [r["csv"][k] for r in rows if k in r["csv"]]

    def step(a, b):  # b minus a, from the 0.01 s values as one reads them off events.csv
        return [cs(r["csv"][b] - r["csv"][a]) for r in rows if a in r["csv"] and b in r["csv"]]

    def step_raw(a, b):
        return [r["raw"][b] - r["raw"][a] for r in rows if a in r["raw"] and b in r["raw"]]

    v = csv_of("hook_begin")
    show("step 2, preStop hook starts", rng(v, lambda x: f"{x:.2f}"), "0.02",
         "raw " + rng(raw_of("hook_begin"), ms))
    v = csv_of("deletion_seen") + csv_of("ep_terminating")
    show("step 3, deletion recorded; endpoint marked terminating (max)", "<=" + hu(max(v), 1), "<=0.2",
         "deletion seen " + rng(csv_of("deletion_seen"), lambda x: f"{x:.2f}")
         + ", endpoint terminating " + rng(csv_of("ep_terminating"), lambda x: f"{x:.2f}"))
    v = csv_of("pod_not_ready") + csv_of("ep_not_serving")
    show("step 4, Ready condition false; endpoint not serving", rng(v, lambda x: hu(x, 1)), "4.1-5.5",
         "Ready false " + rng(csv_of("pod_not_ready"), lambda x: f"{x:.2f}") + ", not serving "
         + rng(csv_of("ep_not_serving"), lambda x: f"{x:.2f}") + "; raw "
         + rng(raw_of("pod_not_ready") + raw_of("ep_not_serving"), lambda x: f"{x:.3f}"))
    show("step 5, hook returns", rng(csv_of("hook_end"), lambda x: hu(x, 1)), "5.1-42.5",
         "raw " + rng(raw_of("hook_end"), lambda x: f"{x:.3f}"))
    v = step("hook_end", "sigterm")
    show("step 6, SIGTERM after step 5", "+" + rng(v, lambda x: f"{x:.2f}"), "+0.00-0.01",
         "raw " + rng(step_raw("hook_end", "sigterm"), ms))
    show("step 6, backlog the shutdown path found (TERM begin line)",
         ", ".join(sorted({str(r["term_backlog"]) for r in rows})), "0")
    v = step("sigterm", "exit")
    codes = sorted({r["exit_code"] for r in rows}, key=str)
    show("step 7, container exits after step 6", "+" + rng(v, lambda x: hu(x, 1)), "+0.1-0.8",
         "0.01 s values " + rng(v, lambda x: f"{x:.2f}") + "; exit code " + ", ".join(map(str, codes))
         + "; finishedAt has 1 s resolution")
    # the recorder missed one container exit; the caption of tab:trace-order says so
    show("step 7, exit code (None: exit not recorded)", ", ".join(map(str, codes)), "0",
         same={c for c in codes if c is not None} == {0})
    v = step("exit", "gone_api")
    show("step 8, pod object gone after step 7", "+" + rng(v, lambda x: hu(x, 1)), "+1.2-2.2",
         "0.01 s values " + rng(v, lambda x: f"{x:.2f}"))
    v = step("gone_api", "gone_coord")
    show("step 9, coordinator sees it gone after step 8 (max)", "<=+" + hu(max(v), 1), "<=+0.8",
         "0.01 s values " + rng(v, lambda x: f"{x:.2f}") + "; raw max "
         + f"{max(step_raw('gone_api', 'gone_coord')):.3f}")
    v = step("gone_coord", "ready")
    show("step 10, replacement Ready after step 9", "+" + rng(v, lambda x: hu(x, 1)), "+1.2-2.6",
         "0.01 s values " + rng(v, lambda x: f"{x:.2f}"))

    print("   the paragraph:")
    show('"started the preStop hook within 25 ms of the eviction" (step 2, raw max)',
         ms(max(raw_of("hook_begin"))), "within 25 ms", same=max(raw_of("hook_begin")) <= 0.025)
    v = raw_of("pod_not_ready") + raw_of("ep_not_serving")
    show('"4 to 6 s later the failing readiness probe ... marks the pod unready" (step 4)',
         f"{hu(round(min(v), 6), 0)} to {hu(round(max(v), 6), 0)}", "4 to 6",
         rng(v, lambda x: f"{x:.3f}"))
    v = step_raw("hook_end", "sigterm")
    show('"SIGTERM followed the hook\'s return within 10 ms" (step 6, raw max)', ms(max(v)),
         "within 10 ms", rng(v, ms), same=max(v) <= 0.010)
    v = step_raw("sigterm", "exit")
    show('"the container exited within a second" (step 7, max)', f"{max(v):.3f} s", "within a second",
         "finishedAt is truncated to the second, so the exit may be up to 1 s later",
         same=max(v) <= 1.0)
    v = step("exit", "gone_api")
    show('"The pod object disappeared 1.2 to 2.2 s later" (step 8)',
         f"{hu(min(v), 1)} to {hu(max(v), 1)}", "1.2 to 2.2")
    v = step_raw("gone_api", "gone_coord")
    print(f"  \"The coordinator noticed within its 1 s tick\" (step 9): max {max(v):.3f} s after the first"
          f" snapshot without the pod, min {min(v):.3f} s (no paper number; the tick is 1 s plus a pass)")
    v = step_raw("gone_coord", "ready")
    nxt = []
    for run in (runs["cold"], runs["warm"]):
        tt = run["terms"]
        nxt += [b["evict"] - a["gone_coord"] for a, b in zip(tt, tt[1:]) if "gone_coord" in a]
    show('"evicted the next pod once the replacement was Ready, 1.2 to 2.6 s after that" (step 10)',
         f"{hu(round(min(v), 6), 1)} to {hu(round(max(v), 6), 1)}", "1.2 to 2.6",
         f"raw {rng(v, lambda x: f'{x:.3f}')}; next eviction after step 9: {rng(nxt, lambda x: f'{x:.3f}')}")


# ---- 4. "Node drains" ------------------------------------------------------------------------------------

def section4(data, runs):
    print('\n== 4. Paragraph "Node drains" (trace_drain)')
    d = os.path.join(data, "trace_drain")
    run = runs["drain"]
    snaps, hooks = run["snaps"], run["hooks"]
    t_plain, t_coord = seconds(d, "t_plain.txt"), seconds(d, "t_coordinated.txt")
    for line in lines(os.path.join(d, "phases.txt")):
        print("   phases.txt: " + line.strip())
    pods = pods_api(snaps)

    def hook_of(ip, after):
        """drain_begin, drain_end and TERM end lines of the pod with this IP, after unix time `after`."""
        node = f"grace@{ip}"
        hs = [h for h in hooks if h.get("node") == node and h["t"] >= after - 1]
        get = lambda src, e: next((h for h in hs if h["src"] == src and h.get("event") == e), None)
        return get("HOOK", "drain_begin"), get("HOOK", "drain_end"), get("TERM", "end")

    # plain drain: the pods whose deletion the API showed between the two phases
    plain = sorted((r for r in pods.values() if "deleted" in r and t_plain <= r["deleted"] < t_coord),
                   key=lambda r: (r.get("delete_call", r["deleted"]), r["deleted"]))
    print("   plain drain, pods in the order of their DELETE (s after t_plain.txt; the DELETE time is"
          " deletionTimestamp minus grace, whole seconds):")
    info = []
    for r in plain:
        b, e, te = hook_of(r["ip"], r["deleted"] - 2)
        x = {"r": r, "backlog": int(b["backlog"]) if b else None, "hook_begin": b["t"] if b else None,
             "handoff": (e["t"] - b["t"]) if b and e else None,
             "handed_off": int(e["handed_off"]) if e else None,
             "lost": (int(e["unplaced"]) + (int(te["lost"]) if te else 0)) if e else None}
        info.append(x)
        hb = f"{x['hook_begin'] - t_plain:.3f}" if b else "-"
        ho = f"{x['handoff']:.3f} s" if x["handoff"] is not None else "-"
        call = datetime.fromtimestamp(r["delete_call"], timezone.utc) if "delete_call" in r else None
        print(f"     {r['name']} uid {r['uid']}: DELETE {f'{call:%H:%M:%S}Z' if call else '-'},"
              f" deletion seen {r['deleted'] - t_plain:.2f}, hook began {hb}, deletion grace"
              f" {r.get('del_grace')}, hook backlog {x['backlog']}, handoff {ho}, handed off"
              f" {x['handed_off']}, lost {x['lost']}")
    # the drain's own output, saved from the console log of the run (the trace script does not keep it)
    console = lines(os.path.join(d, "drain_console.txt"))
    plain_out = []
    for line in console:
        if line.startswith("== coordinated"):
            break
        plain_out.append(line)
    asked, refused = [], {}
    for line in plain_out:
        m = re.search(r"evicting pod default/(\S+)", line)
        if m and not refused and not any("evicted" in x for x in plain_out[:plain_out.index(line)]):
            asked.append(m.group(1))
        m = re.search(r'error when evicting pods/"([^"]+)".*disruption budget', line)
        if m:
            refused[m.group(1)] = refused.get(m.group(1), 0) + 1
    if len(info) >= 3:
        first, second, third = info[0], info[1], info[2]
        loaded = max(info, key=lambda x: x["backlog"] or 0)
        if console:
            show('"The drain asked to evict all three at once" (evicting lines before the first refusal or'
                 ' eviction, drain_console.txt)', f"{len(asked)} pods ({', '.join(asked)})", "3 pods",
                 same=len(asked) == 3)
        show('"The disruption budget let an empty pod go first"',
             f"{first['r']['name']} ({first['backlog']} workers)", "an empty pod", same=first["backlog"] == 0)
        gap = second["r"].get("delete_call", second["r"]["deleted"]) - \
            first["r"].get("delete_call", first["r"]["deleted"])
        repl = [r for r in pods.values() if r["name"] == first["r"]["name"]
                and r["first_seen"] > first["r"]["deleted"] and "ready" in r]
        ready = ""
        if repl:
            ready = (f"; {first['r']['name']}'s replacement first seen Ready at"
                     f" {repl[0]['ready'] - t_plain:.2f}, {second['r']['name']}'s deletion seen at"
                     f" {second['r']['deleted'] - t_plain:.2f}")
        show('"When the drain retried 5 s later, the empty pod\'s replacement was Ready and the loaded pod'
             ' went"', f"{second['r']['name']} ({second['backlog']} workers), {round(gap / RETRY_S)} retry later",
             "the loaded pod, 1 retry later", f"DELETEs {gap:.0f} s apart{ready}",
             same=second is loaded and round(gap / RETRY_S) == 1)
        name3 = third["r"]["name"]
        if console:
            n3 = refused.get(name3, 0)
            show('"the budget refused the third pod five more times, every 5 s" (its refusals in'
                 ' drain_console.txt, less the one when the drain first asked)', f"{n3 - 1} more", "5 more",
                 "refusals per pod: " + ", ".join(f"{k} {v}" for k, v in sorted(refused.items())))
        else:
            gap3 = third["r"].get("delete_call", third["r"]["deleted"]) - \
                second["r"].get("delete_call", second["r"]["deleted"])
            show('"the budget refused the third pod five more times, every 5 s" (INFERRED from the gap'
                 ' between the DELETEs: drain_console.txt is missing)', f"{round(gap3 / RETRY_S)} more",
                 "5 more", f"DELETEs {gap3:.0f} s apart")
        show('"the loaded pod handed off its 200 workers in 20.2 s" (hook drain_end - drain_begin)',
             f"{second['handed_off']} workers in {hu(cs(second['handoff']), 1)} s", "200 workers in 20.2 s",
             f"{second['handoff']:.3f} s")
        show('"The third pod, which by then held 111 of them, needed 11.2 s"',
             f"{third['backlog']} workers, {hu(cs(third['handoff']), 1)} s", "111 workers, 11.2 s",
             f"{third['handoff']:.3f} s")
    else:
        print(f"   the plain drain deleted {len(info)} application pod(s); the paper's sentences need three")
        DIFFERS.append("Node drains: the plain drain did not delete three pods")
    lost = sum(x["lost"] or 0 for x in info)
    b, a = live(d, "counts.txt", "plain before"), live(d, "counts.txt", "plain after")
    show('"no worker was lost" (plain drain)', lost, 0, f"pods' logs; live workers {b} -> {a}",
         same=lost == 0 and b == a)

    terms = run["terms"]
    show('"It gave the empty pod 6 s, the pod holding 200 workers g_max=120 s, and the pod holding 107'
         ' workers 30 s" (backlog: grace)',
         ", ".join(f"{t['backlog']}: {t['ev'].get('applied')}" for t in terms), "0: 6, 200: 120, 107: 30")
    # where each rate came from: the measured rate of the latest earlier gone line
    gones = [c for c in run["coord"]
             if c.get("event") == "gone" and c.get("measured_rate") not in (None, "none")]
    src = []
    for t in terms:
        if t["basis"] == "history":
            prev = [c for c in gones if c["t"] < t["decide"]]
            x = f"{t['pod']} {t['rate_hist']}/s"
            if prev:
                x += f" from {prev[-1]['pod']}'s termination (measured {prev[-1]['measured_rate']}/s)"
            src.append(x)
    print("   rates: " + "; ".join(src))
    lost = sum(t["lost"] or 0 for t in terms)
    show('"no worker was lost" (coordinated drain)', lost, 0,
         f"live workers {run['before']} -> {run['after']}", same=lost == 0 and run["before"] == run["after"])
    # the coordinator's own eviction at the end of the drain
    last_gone = max((t["gone_coord"] for t in terms if "gone_coord" in t), default=None)
    for p in sorted(glob.glob(os.path.join(d, "log_grace-operator-*.txt"))):
        name = os.path.basename(p)[len("log_"):].rsplit("_", 1)[0]
        text = lines(p)
        ncoord = sum("COORD event=" in x for x in text)
        sig = [iso(STAMP.match(x).group(1)) for x in text if "SIGTERM received" in x and STAMP.match(x)]
        if sig and last_gone:
            what = f"SIGTERM received {sig[-1] - last_gone:+.3f} s after the last coordinated pod was gone"
        elif ncoord == 0:
            what = "a pod that appeared during the trace; its log: " + (text[0][:90] if text else "empty")
        else:
            what = "no SIGTERM line"
        print(f"   coordinator {name}: {ncoord} COORD lines; {what}")
    ev_coord = [x.strip() for x in console
                if re.search(r"evicting pod default/grace-operator|pod/grace-operator\S* evicted", x)]
    print('   "kubectl drain finally evicted the coordinator, which restarted on the other node": '
          + ("; ".join(ev_coord) if ev_coord else "no such line in drain_console.txt")
          + ". The recorder follows app=grace only, so the coordinator's node is not in the trace.")


# ---- 5. RQ13 beyond the cap ------------------------------------------------------------------------------

def section5(runs):
    print("\n== 5. RQ13, beyond the cap (trace_v2_beyond)")
    run = runs["beyond"]
    terms = run["terms"]
    # the termination that reached its grace: censored in the coordinator's log, else no drain_end line
    killed = next((t for t in terms if t.get("censored") == "true"), None) or \
        next((t for t in terms if "hook_end" not in t["ev"]), None)
    if killed is None:
        print("   no termination was cut off")
        DIFFERS.append("RQ13: no termination was cut off")
        return
    ev, t0 = killed["ev"], killed["evict"]
    if ev.get("hook_rate"):
        show('"a need of about 150 s against g_max=120 s" (backlog / rate in the hook\'s drain_begin line,'
             ' the configured throttle before any handoff)',
             f"{ev['hook_backlog'] / ev['hook_rate']:.0f} s", "150 s",
             f"{ev['hook_backlog']} workers at {ev['hook_rate']}/s")
    ideal = None
    if killed.get("rate_used") not in (None, "none"):
        ideal = 1 + killed["backlog"] / float(killed["rate_used"]) + 0.1 + 5  # T_d + B/rate + T_c + sigma
    show('"From the rate it had measured in the previous rollout, halved to 4.76 per second, it computed'
         ' about 320 s and clamped the grace to g_max"',
         f"{ev.get('applied')} s from {killed.get('rate_used')}/s, about"
         f" {round(ideal, -1):.0f} s unclamped" if ideal else f"{ev.get('applied')} s, {basis_text(killed)}",
         "120 s from 4.76/s, about 320 s unclamped",
         f"{basis_text(killed)}; unclamped {ideal:.1f} s" if ideal else "")
    sig, f = sigterm_notice(run["dir"], ev["ip"], t0)
    if sig:
        show('"the kubelet stopped waiting for it at 120.0 s and sent SIGTERM" (SIGTERM line in the pod log)',
             hu(cs(sig - t0), 1), "120.0", f"{sig - t0:.3f} s, {f}")
    else:
        print("  SIGTERM: no \"SIGTERM received\" line found in the pod logs")
    if "exit" in ev:
        dts = iso(ev["deletion_ts"]) if ev.get("deletion_ts") else None
        show('"the container was killed about 2 s later" (finishedAt - deletionTimestamp, whole seconds)',
             f"{ev['exit'] - dts:.0f} s" if dts else "-", "2 s",
             (f"finishedAt - SIGTERM line {ev['exit'] - sig:.3f} s, finishedAt truncated to the second, so"
              f" {ev['exit'] - sig:.1f} to {ev['exit'] - sig + 1:.1f} s" if sig else ""))
        show('"(exit code 137)"', ev.get("exit_code"), 137)
    b, a, lost = run["before"], run["after"], killed["lost"]
    share = lost / killed["backlog"] * 100 if lost is not None else None
    show('"Of the 1,500 workers, 300 (20%) had not been handed off and were lost"',
         f"{lost} of {killed['backlog']} ({hu(round(share, 6), 0)}%)" if lost is not None else "unknown",
         "300 of 1500 (20%)", f"live workers {b} -> {a}" + (f"; {share:.2f}%" if lost is not None else ""))
    i = terms.index(killed)
    nxt = terms[i + 1] if i + 1 < len(terms) else None
    show('"The coordinator recorded the termination as censored and cleared its history"',
         f"censored={killed.get('censored')}, next decision rate_hist={nxt['rate_hist'] if nxt else '-'}",
         "censored=true, next decision rate_hist=none")
    rest = terms[i + 1:]
    show('"the rest of this rollout handed off 597 and 890 workers" (hook handed_off)',
         " and ".join(str(t["ev"].get("handed_off")) for t in rest), "597 and 890")
    show('"their graces were g_max again (no history, then a computed value clamped to the cap)"',
         " and ".join(f"{t['ev'].get('applied')} ({basis_text(t)})" for t in rest),
         "120 (no history) and 120 (0.5 x 9.60/s)")
    show('"nothing more was lost"', sum(t["lost"] or 0 for t in rest), 0,
         "; ".join(f"{t['pod']}: {t['lost_src']}" for t in rest))


# ---- 6. "Fail-safe validation" and Table tab:faults ------------------------------------------------------

def section6(data):
    print('\n== 6. Paragraph "Fail-safe validation" and Table tab:faults (trace_faults_v2)')
    d = os.path.join(data, "trace_faults_v2")
    t0, kill = seconds(d, "t0.txt"), seconds(d, "F1_t_kill.txt")
    revoke, restore = seconds(d, "F2_t_revoke.txt"), seconds(d, "F2_t_restore.txt")
    snaps = snapshots(os.path.join(d, "k8s.ndjson"))
    pods = pods_api(snaps)

    def log(name):
        for n in (name + ".txt", name + ".coord.txt"):
            if os.path.exists(os.path.join(d, n)):
                return coord_log(os.path.join(d, n))
        return []

    old, new = log("F1_log_operator_old"), log("F1_log_operator_new")
    print("   F1, coordinator pod deleted mid-rollout:")
    evs = [c for c in old if c.get("event") == "evict" and t0 <= c["t"] <= kill]
    if not evs:
        print("   no eviction of the old coordinator before the kill")
        return
    e1 = evs[-1]
    dec = [c for c in old if c.get("event") == "decide" and c["pod"] == e1["pod"] and c["t"] <= e1["t"]][-1]
    show('"we deleted the coordinator pod 0.3 s after it had evicted the first pod"',
         hu(cs(kill - e1["t"]), 1), "0.3", f"{kill - e1['t']:.3f} s (F1_t_kill.txt - evict t_ms)")
    show('"with a 38 s grace"', e1.get("grace"), "38")
    start = next((c for c in new if c.get("event") == "start"), None)
    if start:
        show('"A new coordinator started 3.0 s later" (its start line - the kill)',
             hu(cs(start["t"] - kill), 1), "3.0", f"{start['t'] - kill:.3f} s")
    inflight = pods.get(dec["uid"], {})
    if "gone" in inflight:
        g = inflight.get("del_grace")
        show('"that termination finished in 16.8 s, inside its grace" (pod gone in the API - eviction)',
             hu(cs(inflight["gone"] - e1["t"]), 1), "16.8",
             f"{inflight['gone'] - e1['t']:.3f} s; deletion grace {g}"
             + ("" if g and inflight["gone"] - e1["t"] < g else " << NOT inside the grace"))
    f1_end = revoke or float("inf")
    nd = [c for c in new if c.get("event") == "decide" and c["t"] < f1_end]
    if nd:
        show('"The new coordinator\'s first decision came 18.9 s after the kill"',
             hu(cs(nd[0]["t"] - kill), 1), "18.9", f"{nd[0]['t'] - kill:.3f} s")
    granted = [t for t in terminations(new) if t["evict"] < f1_end]
    show('"Having no rate history, it granted g_max=120 s to the second pod and then 85 s to the third,'
         ' computed from the throughput it had just measured" (new coordinator\'s evictions)',
         ", then ".join(f"{t['g']} s ({t['basis'].replace('_', ' ')})" for t in granted),
         "120 s (no history), then 85 s (history)", "; ".join(f"{t['pod']} {basis_text(t)}" for t in granted))
    count = {}
    for c in old + new:
        if c.get("event") == "evict" and t0 <= c["t"] < f1_end:
            count[c["pod"]] = count.get(c["pod"], 0) + 1
    api = {}
    for r in pods.values():
        if "deleted" in r and t0 <= r["deleted"] < f1_end:
            api[r["name"]] = api.get(r["name"], 0) + 1
    once = all(v == 1 for v in count.values()) and all(v == 1 for v in api.values())
    show('"Each outdated pod was evicted exactly once" (evict lines; deletions seen in the API)',
         "yes" if once else "no", "yes",
         f"evict lines {dict(sorted(count.items()))}; API {dict(sorted(api.items()))}")
    b, a = live(d, "counts.txt", "F1 before"), live(d, "counts.txt", "F1 after")
    show('"all 450 workers were live afterwards"', f"{a} of {b}", "450 of 450")

    print("   F2, eviction permission revoked:")
    f2 = log("F2_log_operator")
    prev, refused = None, []
    for c in f2:
        if c.get("event") == "evict_failed":
            # no t_ms on this line: the kubectl stamp of a raw log, else the line before it
            when = c["stamp"] or (prev["t"] if prev else None)
            if when is not None and revoke <= when <= restore:
                refused.append((when, c, prev))
        elif c["t"] is not None:
            prev = c
    forbidden = sum("Forbidden" in c["text"] for _, c, _ in refused)
    after_decide = sum(p is not None and p.get("event") == "decide" for _, _, p in refused)
    show('"The API server refused all 24 eviction attempts" (evict_failed lines while revoked)',
         len(refused), 24, f"first {refused[0][0] - revoke:.1f} s, last {refused[-1][0] - revoke:.1f} s after"
         f" the revocation; {after_decide} of them right after their decide line" if refused else "")
    show('"of the next 30 s" (restore - revoke)', hu(round(restore - revoke, 6), 0), "30",
         f"{restore - revoke:.3f} s")
    show('"(HTTP 403)" (refusals that say Forbidden)', f"{forbidden} of {len(refused)}", "24 of 24")
    ok_ev = [c for c in f2 if c.get("event") == "evict" and revoke <= c["t"] <= restore]
    api = [r for r in pods.values() if "deleted" in r and revoke <= r["deleted"] <= restore]
    during = None
    counts = lines(os.path.join(d, "counts.txt"))
    for line in counts:
        if line.startswith("F2 deleting during revoke:"):
            during = line.split(":", 1)[1].strip()
    show('"no pod was terminated" (evictions and deletions while revoked)', len(ok_ev) + len(api), 0,
         f"evict lines {len(ok_ev)}, deletions seen in the API {len(api)}, counts.txt {during}")
    restarts = []
    for line in counts:
        if line.startswith("F2 restarts"):
            restarts.append(line.split(":", 1)[0][len("F2 restarts "):] + " " + line.split(":", 1)[1].strip())
    n = [int(x) for x in re.findall(r"=(\d+)", " ".join(restarts))]
    show('"the coordinator did not restart" (restart count before, during, after)',
         max(n) if n else "-", 0, "; ".join(restarts))
    after = [c for c in f2 if c.get("event") == "evict" and c["t"] > restore]
    if after:
        show('"When we restored the rule, the next pass evicted the first pod" (first eviction - restore)',
             f"{after[0]['t'] - restore:.1f} s", "next pass", f"graces after restore: "
             + ", ".join(f"{c['pod']} {c['grace']}" for c in after), same=after[0]["t"] - restore <= 2.0)
    b, a = live(d, "counts.txt", "F2 before"), live(d, "counts.txt", "F2 after")
    show('"the rollout completed with no worker lost" (live workers)', f"{a} of {b}", "450 of 450")
    print('   Table tab:faults, "Probe unreadable (unit test): grace = 120 s": from the unit test'
          " code/app/test/revision_test.exs (Operator.decide(nil, _) returns g_max), not from these traces.")


# ---- 7. RQ4 overhead -------------------------------------------------------------------------------------

def section7(data):
    print("\n== 7. RQ4, overhead of the revised coordinator (k8s_coord_overhead.txt)")
    txt = "\n".join(lines(os.path.join(data, "k8s_coord_overhead.txt")))
    print("   " + txt.strip().replace("\n", "\n   "))
    head = kv(txt.splitlines()[0])
    m = re.search(r"PASS_MS median=([\d.]+)", txt)
    show('"a pass takes 206 ms (median of 30)" (upper median: element n/2 of the sorted passes)',
         f"{hu(float(m.group(1)), 0)} ms, median of {head.get('passes')}", "206 ms, median of 30",
         f"{m.group(1)} ms")
    m = re.search(r"CPU_60S_USEC (\d+)", txt)
    cpu = int(m.group(1)) / 60e6 * 100
    show('"with one pass a second the container uses 10% of one core" (CPU time over 60 s)',
         f"{hu(round(cpu, 6), 0)}%", "10%", f"{cpu:.2f}%")
    m = re.search(r"erlang_memory_total=([\d.]+)", txt)
    show('"Its BEAM allocates 73 MiB" (:erlang.memory(:total))', f"{hu(float(m.group(1)), 0)} MiB", "73 MiB",
         f"{m.group(1)} MiB")
    m = re.search(r"cgroup=(\d+)", txt)
    rss = re.search(r"beam_vmrss=(\d+)", txt)
    show('"the container is charged 110 MiB" (cgroup memory)', f"{m.group(1)} MiB", "110 MiB",
         f"BEAM VmRSS {rss.group(1) if rss else '-'} MiB")
    print('   "In the submitted version the operator\'s resident footprint on Kubernetes was approx. 73 MiB":'
          " the submitted version's figure for its operator, not from this file.")


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    data = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, "..", "..", "data"))
    print(f"data: {data}")
    runs = {}
    for key, _, dirname, start_file in RUNS:
        try:
            runs[key] = load_run(data, key, dirname, start_file)
        except Exception:
            print(f"cannot read {dirname}:")
            traceback.print_exc(limit=1, file=sys.stdout)
    for name, fn, args in (("1", section1, (runs,)), ("2", section2, (runs,)), ("3", section3, (runs,)),
                           ("4", section4, (data, runs)), ("5", section5, (runs,)), ("6", section6, (data,)),
                           ("7", section7, (data,))):
        try:
            fn(*args)
        except Exception:
            print(f"   section {name} stopped: missing or unexpected input")
            traceback.print_exc(limit=2, file=sys.stdout)
            DIFFERS.append(f"section {name} incomplete")
    print(f"\n== {len(DIFFERS)} value(s) differ from the paper" + (":" if DIFFERS else ""))
    for x in DIFFERS:
        print("   " + x)


if __name__ == "__main__":
    main()
