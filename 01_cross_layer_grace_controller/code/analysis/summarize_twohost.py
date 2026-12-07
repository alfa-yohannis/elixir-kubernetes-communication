"""Summaries of the two-machine run (RQ16) for the paper, from data/results_twohost_*.csv.
Run with python3 code/analysis/summarize_twohost.py [data dir]."""
import csv
import statistics as st
import sys
from pathlib import Path

D = Path(sys.argv[1] if len(sys.argv) > 1 else Path(__file__).resolve().parents[2] / "data")


def rows(name):
    with open(D / name) as f:
        return list(csv.DictReader(f))


def pct(xs, p):
    s = sorted(xs)
    return s[min(len(s) - 1, int(p * len(s)))]


rtt = [int(r["rtt_us"]) / 1000 for r in rows("results_twohost_rtt.csv")]
print(f"RTT ms (n={len(rtt)}): p50 {pct(rtt, .5):.1f}  p90 {pct(rtt, .9):.1f}  p99 {pct(rtt, .99):.1f}  "
      f"max {max(rtt):.1f}  min {min(rtt):.1f}")

dr = rows("results_twohost_drains.csv")
thr = [float(r["throughput"]) for r in dr]
ms = [int(r["drain_ms"]) for r in dr]
print(f"drains: n={len(dr)} started {sorted({r['started'] for r in dr})} on_survivor "
      f"{[r['on_survivor'] for r in dr]} lost {[r['lost'] for r in dr]} unlisted {[r['unlisted'] for r in dr]}")
print(f"  drain s {min(ms)/1000:.1f}-{max(ms)/1000:.1f}  throughput/s {min(thr):.1f}-{max(thr):.1f} "
      f"(mean {st.mean(thr):.1f})")

pr = rows("results_twohost_prospective.csv")
for est in sorted({r["estimator"] for r in pr}):
    rs = [r for r in pr if r["estimator"] == est]
    q = [r for r in rs if r["phase"] == "quiet"]
    c = [r for r in rs if r["phase"] != "quiet"]
    def desc(xs):
        return (f"n={len(xs)} grace {min(int(r['grace_s']) for r in xs)}-{max(int(r['grace_s']) for r in xs)} "
                f"drain_s {min(int(r['drain_ms']) for r in xs)/1000:.1f}-{max(int(r['drain_ms']) for r in xs)/1000:.1f} "
                f"lost {[int(r['lost']) for r in xs]} unlisted {[int(r['unlisted']) for r in xs]} "
                f"thr {min(float(r['throughput_after']) for r in xs):.1f}-{max(float(r['throughput_after']) for r in xs):.1f}")
    print(f"{est}\n  quiet     {desc(q)}\n  contended {desc(c)}")
    print("  per k: " + "; ".join(f"k{r['k']} g={r['grace_s']} d={int(r['drain_ms'])/1000:.1f} lost={r['lost']}"
                                  for r in rs))
    if q and c:
        qd = st.mean(int(r["drain_ms"]) for r in q if int(r["lost"]) == 0)
        cd = [int(r["drain_ms"]) for r in c if int(r["lost"]) == 0]
        if cd:
            print(f"  slowdown (loss-free contended / quiet drains): {st.mean(cd)/qd:.2f}x "
                  f"(quiet mean {qd/1000:.1f} s, contended {min(cd)/1000:.1f}-{max(cd)/1000:.1f} s)")
        qt = st.mean(float(r["throughput_after"]) for r in q)
        ct = [float(r["throughput_after"]) for r in c]
        print(f"  throughput quiet mean {qt:.1f}/s, contended {min(ct):.1f}-{max(ct):.1f}/s")

cc = rows("results_twohost_concurrency.csv")
one = rows("results_concurrency.csv")
for label, data in (("two machines", cc), ("one host", one)):
    for mode in ("basic", "quiesced"):
        rs = [r for r in data if r["mode"] == mode]
        req = sum(int(r["requests"]) for r in rs)
        fail = sum(int(r["failed"]) for r in rs)
        la = [int(r["lost_acks"]) for r in rs]
        p50 = [int(r["outage_up_p50_ms"]) for r in rs]
        p99 = [int(r["outage_up_p99_ms"]) for r in rs]
        mx = max(int(r["outage_up_max_ms"]) for r in rs)
        miss = sum(int(r["workers_missing"]) for r in rs)
        extra = f" unlisted {[r.get('unlisted') for r in rs]}" if "unlisted" in rs[0] else ""
        dms = [int(r["drain_ms"]) for r in rs]
        print(f"{label:12s} {mode:8s} runs={len(rs)} requests {req} failed {100*fail/req:.1f}% lost_acks {la} "
              f"missing {miss} unavailable p50 {min(p50)}-{max(p50)} p99 {min(p99)}-{max(p99)} max {mx} ms "
              f"drain {min(dms)/1000:.1f}-{max(dms)/1000:.1f} s{extra}")
