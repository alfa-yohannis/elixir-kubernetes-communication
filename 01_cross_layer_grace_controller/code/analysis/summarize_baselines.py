"""RQ15 table cells from data/results_baselines.csv: workers lost / seconds held, and the grace, per
scenario and policy, as ranges over the runs. Run with python3 code/analysis/summarize_baselines.py [csv]."""
import csv
import sys
from pathlib import Path
from collections import defaultdict

path = sys.argv[1] if len(sys.argv) > 1 else Path(__file__).resolve().parents[2] / "data" / "results_baselines.csv"
rows = list(csv.DictReader(open(path)))
cells = defaultdict(list)
for r in rows:
    cells[(r["scenario"], r["policy"])].append(r)


def rng(xs):
    lo, hi = min(xs), max(xs)
    return f"{lo}" if lo == hi else f"{lo}--{hi}"


scen = list(dict.fromkeys(r["scenario"] for r in rows))
pols = list(dict.fromkeys(r["policy"] for r in rows))
print("policies:", pols)
print("tuned_s:", sorted({r["tuned_s"] for r in rows}), "hist_throughput:", sorted({r["hist_throughput"] for r in rows}))
for s in scen:
    need = sorted({r["need_s"] for r in rows if r["scenario"] == s})
    backlog = sorted({r["backlog"] for r in rows if r["scenario"] == s})
    lost_held = []
    grace = []
    for p in pols:
        rs = cells[(s, p)]
        if not rs:
            lost_held.append("-"); grace.append("-"); continue
        lost = rng([int(r["lost"]) for r in rs])
        held = rng([round(int(r["termination_ms"]) / 1000) for r in rs])
        lost_held.append(f"{lost} / {held}")
        grace.append(rng([int(r["grace_s"]) for r in rs]))
    print(f"{s:10s} need {need} backlog {backlog} runs {len(cells[(s, pols[0])])}")
    print("   lost/held: " + " & ".join(lost_held))
    print("   grace:     " + " & ".join(grace))
    handed = [f"{p}:{rng([int(r['handed_off']) for r in cells[(s, p)]])}" for p in pols if cells[(s, p)]]
    print("   handed:    " + " ".join(handed))
