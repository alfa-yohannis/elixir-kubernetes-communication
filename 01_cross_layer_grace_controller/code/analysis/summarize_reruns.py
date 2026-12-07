"""Numbers for the paper from the reruns (RQ12, RQ14, RQ15, and the noisy-machine run of the Discussion),
read from a data directory. Run with python3 code/analysis/summarize_reruns.py [data dir]."""
import csv
import math
import sys
from pathlib import Path

D = Path(sys.argv[1] if len(sys.argv) > 1 else Path(__file__).resolve().parents[2] / "data")


def rows(name):
    p = D / name
    if not p.exists():
        return None
    with open(p) as f:
        return list(csv.DictReader(f))


def rng(xs, fmt="{:.0f}"):
    xs = list(xs)
    if not xs:
        return "-"
    lo, hi = min(xs), max(xs)
    return fmt.format(lo) if lo == hi else f"{fmt.format(lo)}-{fmt.format(hi)}"


pr = rows("results_prospective.csv")
if pr:
    print("RQ12 prospective")
    idle_thr, cont_thr, idle_ms, cont_ms, drops = [], [], [], [], []
    for est in ("ewma_x1", "ewma_x0.5", "history_x1", "history_x0.5"):
        rs = [r for r in pr if r["estimator"] == est]
        idle = [r for r in rs if r["phase"] == "idle"]
        cont = [r for r in rs if r["phase"] != "idle"]
        first, later = cont[0], cont[1:]
        lf = [r for r in later if int(r["lost"]) == 0]
        g_later = [int(r["grace_s"]) for r in later]
        g_after = [int(r["grace_s"]) for r in later if int(r["grace_s"]) < 120]
        n120 = sum(1 for g in g_later if g == 120)
        print(f"  {est:13s} idle {sum(int(r['lost']) == 0 for r in idle)}/{len(idle)} "
              f"(grace {rng(int(r['grace_s']) for r in idle)}) | first contended grace {first['grace_s']} "
              f"lost {first['lost']} ({100 * int(first['lost']) / int(first['backlog']):.1f}%) | later "
              f"{len(lf)}/{len(later)} loss-free, lost {sum(int(r['lost']) for r in later)}, grace "
              f"{rng(g_later)} ({n120}x120, others {rng(g_after)})")
        print(f"      later drains {rng((int(r['drain_ms']) / 1000 for r in lf), '{:.1f}')} s; slack "
              f"{rng((int(r['grace_s']) - int(r['drain_ms']) / 1000 for r in lf if int(r['grace_s']) < 120), '{:.1f}')} s; "
              f"rate_used later {rng(float(r['rate_used']) for r in later)}")
        idle_thr += [float(r["throughput_after"]) for r in idle]
        cont_thr += [float(r["throughput_after"]) for r in cont]
        idle_ms += [int(r["drain_ms"]) for r in idle]
        cont_ms += [int(r["drain_ms"]) for r in cont if int(r["lost"]) == 0]
        drops.append(float(idle[-1]["throughput_after"]) / float(first["throughput_after"]))
    print(f"  idle throughput {rng(idle_thr)}/s, contended {rng(cont_thr)}/s; idle drains "
          f"{rng((x / 1000 for x in idle_ms), '{:.1f}')} s, loss-free contended "
          f"{rng((x / 1000 for x in cont_ms), '{:.1f}')} s; drop at the first contended {rng(drops, '{:.1f}')}x")

for name, label in (("results_concurrency.csv", "200 workers, 20 clients"),
                    ("results_concurrency_hot.csv", "20 workers, 40 clients")):
    cc = rows(name)
    if not cc:
        continue
    print(f"RQ14 {label} ({name})")
    for mode in ("basic", "quiesced"):
        rs = [r for r in cc if r["mode"] == mode]
        req = sum(int(r["requests"]) for r in rs)
        fail = sum(int(r["failed"]) for r in rs)
        la = [int(r["lost_acks"]) for r in rs]
        print(f"  {mode:8s} runs={len(rs)} requests {req:,} failed {100 * fail / req:.1f}% "
              f"(per run {rng((100 * int(r['failed']) / int(r['requests']) for r in rs), '{:.1f}')}%) "
              f"lost_acks {sum(la)} in {sum(1 for x in la if x)} runs; p50 {rng(int(r['outage_up_p50_ms']) for r in rs)} "
              f"p99 {rng(int(r['outage_up_p99_ms']) for r in rs)} max {max(int(r['outage_up_max_ms']) for r in rs)} ms; "
              f"noproc {sum(int(r['noproc']) for r in rs)} shutdown {sum(int(r['shutdown']) for r in rs)} "
              f"timeout {sum(int(r['timeout']) for r in rs)} other {sum(int(r['other']) for r in rs)}; "
              f"applied_unacked {sum(int(r['applied_unacked']) for r in rs)} missing "
              f"{sum(int(r['workers_missing']) for r in rs)} unrecovered {sum(int(r['unrecovered']) for r in rs)}")

bs = rows("results_baselines.csv")
if bs:
    print("RQ15 baselines: columns", list(bs[0]))
    for r in bs:
        print("  " + " ".join(f"{k}={v}" for k, v in r.items()))

nz = rows("results_noisy.csv")
if nz:
    # means with 95% t-intervals (8 runs: t = 2.3646), the grace the end-of-drain rate would grant the
    # next drain of the same backlog (grace_next) against this drain, and the same grace at half the rate
    print("Noisy machine (results_noisy.csv)")
    for ph in ("sterile", "contended"):
        x = [r for r in nz if r["phase"] == ph]
        d = [int(r["drain_ms"]) / 1000 for r in x]
        n, m = len(d), sum(d) / len(d)
        ci = 2.3646 * math.sqrt(sum((v - m) ** 2 for v in d) / (n - 1)) / math.sqrt(n)
        bad = [(int(r["grace_next"]), v) for r, v in zip(x, d) if int(r["grace_next"]) < v]
        half = [min(120, max(5, round(1 + 6000 / (0.5 * float(r["rate_eps"])) + 5))) for r in x]
        print(f"  {ph:9s} drain {m:.2f} +- {ci:.2f} s; mean end-of-drain rate "
              f"{sum(float(r['rate_eps']) for r in x) / n:.0f}/s; lost {sum(int(r['lost']) for r in x)}; "
              f"grace covers {n - len(bad)}/{n}" + (f" (failing: grace {rng(g for g, _ in bad)} s vs drain "
              f"{rng((v for _, v in bad), '{:.1f}')} s)" if bad else "")
              + f"; halved {rng(half)} s covers {sum(1 for h, v in zip(half, d) if h >= v)}/{n}")
