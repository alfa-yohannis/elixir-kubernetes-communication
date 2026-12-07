#!/usr/bin/env python3
"""Generate evaluation figures from data/*.csv into figures/ (for the paper).

This script reads the experiment result CSV files in ../../data and plots them with
matplotlib, then saves them as PDFs in ../../figures. Each `*_fig`/`*_curves` function
produces one (or a pair of) figures for a single research question.

Run:  python3 code/analysis/plot.py   (paths are computed relative to this file)
Only plots figures whose data exists; CSVs that have not been generated are skipped."""
import csv
import os
import statistics as st

import matplotlib
# "Agg" = non-interactive backend (draws to a file, not to a screen) — required on a headless server.
matplotlib.use("Agg")
import matplotlib.pyplot as plt

# Key paths, computed relative to this file's location, so the script can be run from anywhere.
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
DATA = os.path.join(ROOT, "data")
FIGS = os.path.join(ROOT, "figures")

# The four policies being compared, with consistent labels, colors, and marker shapes
# across all plots so they are easy to recognize.
POLICIES = ["static30", "static300", "prestop_sleep", "m3"]
LABELS = {"static30": "fixed 30 s", "static300": "fixed 300 s",
          "prestop_sleep": "preStop 30 s", "m3": "adaptive (ours)"}
COLORS = {"static30": "#C0504D", "static300": "#9BBB59",
          "prestop_sleep": "#E8A33D", "m3": "#1F3B73"}
MARK = {"static30": "o", "static300": "s", "prestop_sleep": "^", "m3": "D"}


def rows(name):
    """Read a single CSV file in the data/ folder into a list of dicts (one dict per row).

    Returns None if the file does not exist yet, so main() can skip figures whose data
    has not been generated."""
    p = os.path.join(DATA, name)
    if not os.path.exists(p):
        return None
    with open(p) as f:
        return list(csv.DictReader(f))


def save(fig, name):
    """Save a matplotlib figure as a PDF in the figures/ folder, then close it (to free
    memory) and print the path of the file written."""
    os.makedirs(FIGS, exist_ok=True)
    fig.savefig(os.path.join(FIGS, name))
    plt.close(fig)
    print("wrote", os.path.join(FIGS, name))


def agg(rs, pol, xkey, ykey):
    """Compute the mean and standard deviation of `ykey` grouped by `xkey` value, for a
    single `pol` (policy), across all repeats. Returns (xs, means, stds)."""
    # Collect the unique (sorted) x-values that appear for this policy.
    xs = sorted({float(r[xkey]) for r in rs if r["policy"] == pol})
    means, stds = [], []
    for x in xs:
        # All y-values at a given (policy, x) -> mean + population standard deviation.
        vals = [float(r[ykey]) for r in rs if r["policy"] == pol and float(r[xkey]) == x]
        means.append(st.mean(vals))
        stds.append(st.pstdev(vals) if len(vals) > 1 else 0.0)
    return xs, means, stds


def sweep_curves(rs):
    """Plot two load-sweep curves (RQ1 & RQ2): state lost vs. handoff need, and
    grace granted vs. handoff need, for all four policies (with error bars)."""
    for ykey, ylabel, title, fname, log in [
        ("lost", "stateful processes lost", "State loss vs. handoff need (RQ1)", "eval_sweep_loss.pdf", False),
        ("grace_s", "grace granted (s)", "Grace granted vs. handoff need (RQ2)", "eval_sweep_grace.pdf", True),
    ]:
        fig, ax = plt.subplots(figsize=(6.0, 3.6))
        # One line per policy; error bars from the standard deviation across repeats.
        for pol in POLICIES:
            xs, m, s = agg(rs, pol, "need_target", ykey)
            if xs:
                ax.errorbar(xs, m, yerr=s, marker=MARK[pol], color=COLORS[pol],
                            label=LABELS[pol], capsize=3, linewidth=1.6)
        # Dashed line marks the fixed 30 s grace as a reference.
        ax.axvline(30, ls=":", color="gray", lw=1)
        ax.text(30, ax.get_ylim()[1] * 0.5, " fixed 30 s", color="gray", fontsize=8)
        ax.set_xlabel("handoff need  $|H|/\\rho$  (s)")
        ax.set_ylabel(ylabel)
        ax.set_title(title)
        if log:
            ax.set_yscale("log")
        ax.legend(fontsize=8)
        ax.grid(alpha=0.3)
        fig.tight_layout()
        save(fig, fname)


def rollout_fig(rs):
    """Bar chart of end-to-end rolling-update time per policy (RQ2), annotated with how many
    processes were lost in each bar."""
    pols = [r["policy"] for r in rs]
    secs = [float(r["rollout_ms"]) / 1000 for r in rs]
    lost = [int(float(r["lost"])) for r in rs]
    fig, ax = plt.subplots(figsize=(5.2, 3.4))
    bars = ax.bar([LABELS.get(p, p) for p in pols], secs,
                  color=[COLORS.get(p, "#888") for p in pols])
    # Write "lost N" above each bar (red if any were lost, blue if 0).
    for b, l in zip(bars, lost):
        tag = f"lost {l}" if l else "lost 0"
        ax.text(b.get_x() + b.get_width() / 2, b.get_height(), tag,
                ha="center", va="bottom", fontsize=8,
                color=("#C0504D" if l else "#1F3B73"))
    ax.set_ylabel("end-to-end rollout time (s)")
    ax.set_title("Rolling-update time, 3 pods")
    ax.grid(axis="y", alpha=0.3)
    fig.tight_layout()
    save(fig, "eval_rollout.pdf")


def sensitivity_fig(rs):
    """Three grace-sensitivity panels (RQ5): how grace changes with the safety margin sigma, the
    upper bound g_max, and the rate-estimate error (rho_hat/rho)."""
    kinds = [("sigma", "safety margin $\\sigma$ (s)"),
             ("g_max", "upper bound $g_{max}$ (s)"),
             ("rho_error", "rate estimate factor ($\\hat\\rho/\\rho$)")]
    fig, axes = plt.subplots(1, 3, figsize=(8.2, 2.8))
    # One panel per kind of "knob"; points are sorted by x-value.
    for ax, (kind, xlab) in zip(axes, kinds):
        pts = sorted([(float(r["x"]), float(r["grace_s"])) for r in rs if r["kind"] == kind])
        if pts:
            ax.plot([p[0] for p in pts], [p[1] for p in pts], marker="o", color="#1F3B73")
        ax.set_xlabel(xlab, fontsize=9)
        ax.set_ylabel("grace (s)", fontsize=9)
        ax.grid(alpha=0.3)
    fig.suptitle("Grace sensitivity", fontsize=11)
    fig.tight_layout()
    save(fig, "eval_sensitivity.pdf")


def invariant_fig(rs):
    """Invariant validation (RQ1): grace granted vs. handoff need, with the safety line
    g = |H|/rho. Points ABOVE the line = safe (grace covers the handoff); a fixed grace falls
    BELOW the line once the need exceeds it (state loss marked with a red circle)."""
    fig, ax = plt.subplots(figsize=(6.2, 3.8))
    needs = sorted({float(r["need_target"]) for r in rs})
    hi = max(needs)
    # Diagonal line = safety floor; the area below it (unsafe) is lightly shaded.
    ax.plot([0, hi * 1.12], [0, hi * 1.12], ls="--", color="gray", lw=1.3,
            label="safety floor $g=|H|/\\rho$", zorder=1)
    ax.fill_between([0, hi * 1.12], [0, hi * 1.12], 0, color="#C0504D", alpha=0.06)
    ax.text(hi * 0.62, hi * 0.30, "unsafe\n(handoff truncated)", color="#C0504D",
            fontsize=8, ha="center")
    for pol in POLICIES:
        if pol == "static300":
            continue  # its value is 300 s, off-chart; annotated separately
        xs, m, _ = agg(rs, pol, "need_target", "grace_s")
        if not xs:
            continue
        ax.plot(xs, m, marker=MARK[pol], color=COLORS[pol], label=LABELS[pol], lw=1.7, zorder=3)
        # Circle the points that suffered state loss (lossy) with a red ring.
        for x, g in zip(xs, m):
            lossy = any(float(r["lost"]) > 0 for r in rs
                        if r["policy"] == pol and float(r["need_target"]) == x)
            if lossy:
                ax.scatter([x], [g], s=140, facecolors="none", edgecolors="#C0504D",
                           linewidths=2.2, zorder=5)
    # The fixed 300 s grace lies far above the plotted range, so it gets a legend entry only.
    ax.plot([], [], ls="none", marker=MARK.get("static300", "s"),
            color=COLORS.get("static300", "#5F7530"),
            label="fixed 300 s (off-chart): 7.5 to 30$\\times$ the need")
    ax.set_xlim(0, hi * 1.12)
    ax.set_ylim(0, hi * 1.3)  # headroom for the legend above the data
    ax.set_xlabel("handoff need  $|H|/\\rho$  (s)")
    ax.set_ylabel("granted grace  $g$  (s)")
    ax.set_title("Invariant validation: grace vs. required handoff (RQ1)")
    ax.legend(fontsize=8, loc="upper left")
    ax.grid(alpha=0.3)
    fig.tight_layout()
    save(fig, "eval_invariant.pdf")


def presence_fig(rs):
    """Phoenix.Tracker/Presence convergence vs. the number of presences (RQ8: realistic Phoenix workload).
    Shows the real T_c (re-convergence after a node departs) compared to a naive 50 ms estimate."""
    n = [int(float(r["n"])) for r in rs]
    add = [float(r["add_ms"]) / 1000 for r in rs]
    rec = [float(r["reconverge_ms"]) / 1000 for r in rs]
    fig, ax = plt.subplots(figsize=(6.0, 3.6))
    ax.plot(n, add, marker="o", color="#3C7D3C", label="add-convergence")
    ax.plot(n, rec, marker="D", color="#1F3B73",
            label="re-convergence after departure ($T_c$)")
    # Reference line = the 50 ms heuristic estimate, to show its gap from the real value.
    ax.axhline(0.05, ls=":", color="#C0504D", lw=1.2)
    ax.text(n[0], 0.075, "naive estimate (50 ms)", color="#C0504D", fontsize=8)
    ax.set_xlabel("tracked presences $N$")
    ax.set_ylabel("convergence time (s)")
    ax.set_title("Phoenix.Presence convergence (realistic workload)")
    ax.legend(fontsize=8)
    ax.grid(alpha=0.3)
    fig.tight_layout()
    save(fig, "eval_presence.pdf")


def reactive_fig(rs):
    """Adaptive "reactive" baseline (exponential-backoff grace): each attempt with insufficient grace
    loses state BEFORE the grace is doubled to a safe value. Contrast with the model-based controller
    that is correct right away (lost=0 in a single shot)."""
    att = [int(float(r["attempt"])) for r in rs]
    grace = [float(r["grace_s"]) for r in rs]
    lost = [int(float(r["lost"])) for r in rs]
    fig, ax = plt.subplots(figsize=(6.2, 3.6))
    bars = ax.bar(att, lost, color="#C0504D", width=0.55)
    # Mark the grace used on each bar.
    for b, g in zip(bars, grace):
        ax.text(b.get_x() + b.get_width() / 2, b.get_height() + 1, f"g={int(g)}s",
                ha="center", va="bottom", fontsize=8, color="#333333")
    ax.set_xlabel("termination attempt (reactive backoff)")
    ax.set_ylabel("stateful processes lost", color="#C0504D")
    ax.set_xticks(att)
    axb = ax.twinx()
    axb.plot(att, grace, marker="D", color="#1F3B73")
    axb.set_ylabel("grace used (s, doubling)", color="#1F3B73")
    total = sum(lost)
    ax.set_title(f"Reactive baseline: {total} lost before converging\n(model-based controller: 0, one-shot)",
                 fontsize=10)
    ax.grid(axis="y", alpha=0.3)
    fig.tight_layout()
    save(fig, "eval_reactive.pdf")


def netem_fig(rs):
    """REAL inter-pod latency (tc netem in kind, RQ7): injected delay vs. measured RTT, then
    how the achievable handoff rate (~1/RTT) and the resulting grace change with it."""
    d = [float(r["delay_ms"]) for r in rs]
    rtt = [float(r["rtt_ms"]) for r in rs]
    rate = [float(r["rate_eps"]) for r in rs]
    grace = [float(r["grace_s"]) for r in rs]
    fig, (a1, a2) = plt.subplots(1, 2, figsize=(8.4, 3.3))
    # Left panel: injected delay vs. measured RTT (the y=x line proves the injection is real).
    a1.plot(d, rtt, marker="o", color="#1F3B73")
    a1.plot([0, max(d)], [0, max(d)], ls="--", color="gray", lw=1, label="$y=x$")
    a1.set_xlabel("injected one-way delay (ms)")
    a1.set_ylabel("measured inter-pod RTT (ms)")
    a1.set_title("Latency injection is real")
    a1.legend(fontsize=8)
    a1.grid(alpha=0.3)
    # Right panel: rate (log scale, collapsing) and grace (right axis, rising to the g_max cap).
    a2.plot(rtt, rate, marker="s", color="#C0504D")
    a2.set_yscale("log")
    a2.set_xlabel("inter-pod RTT (ms)")
    a2.set_ylabel("achievable rate $\\rho$ (proc/s)", color="#C0504D")
    a2b = a2.twinx()
    a2b.plot(rtt, grace, marker="D", color="#1F3B73")
    a2b.axhline(120, ls=":", color="gray", lw=1)
    a2b.text(max(rtt) * 0.05, 121, "$g_{\\max}$", fontsize=8, color="gray")
    a2b.set_ylabel("projected grace, 2000 backlog (s)", color="#1F3B73")
    a2b.set_ylim(0, 135)
    a2.set_title("Rate collapses $\\to$ grace rises to cap")
    a2.grid(alpha=0.3)
    fig.tight_layout()
    save(fig, "eval_netem.pdf")


def scale_fig(rs):
    """Per-node scalability (RQ6): as the backlog |H| is increased, plot handoff time & throughput
    (left panel) and the added memory (right panel)."""
    H = [int(float(r["backlog"])) for r in rs]
    drain = [float(r["drain_ms"]) / 1000 for r in rs]
    lost = [int(float(r.get("lost", 0) or 0)) for r in rs]
    # EFFECTIVE throughput = workers actually handed off / drain time. For rows that complete
    # (lost=0) this equals backlog/drain; for rows that HIT the cap (drain maxes out at the budget,
    # lost>0) this gives the real rate, not the misleading backlog/budget (which can rise falsely as
    # the backlog grows). All from the original measured columns (backlog, lost, drain_ms).
    thr = [(h - l) / d for h, l, d in zip(H, lost, drain)]
    mem = [float(r["mem_mb"]) for r in rs]
    budget_s = round(max(drain))  # capped rows max out here (e.g. 600 s)
    fig, (a1, a2) = plt.subplots(1, 2, figsize=(8.0, 3.2))
    # Left panel: handoff time (left axis) and throughput (right axis) vs. |H|.
    a1.plot(H, drain, marker="o", color="#1F3B73")
    # Drain budget line: points touching it are backlogs that do NOT finish within the time budget
    # (that is where the per-node ceiling lies).
    a1.axhline(budget_s, ls=":", color="grey", lw=0.8)
    a1.text(H[0], budget_s, f" {budget_s:.0f} s budget", va="top", ha="left", fontsize=7, color="grey")
    a1.set_xlabel("$|H|$ (stateful processes)")
    a1.set_ylabel("handoff time (s)", color="#1F3B73")
    a1b = a1.twinx()
    a1b.plot(H, thr, marker="s", color="#C0504D")
    a1b.set_ylabel("throughput (proc/s)", color="#C0504D")
    a1.set_title("Handoff scaling")
    a1.grid(alpha=0.3)
    # Right panel: added memory vs. |H| (grows linearly & cheaply).
    a2.plot(H, mem, marker="D", color="#3C7D3C")
    a2.set_xlabel("$|H|$ (stateful processes)")
    a2.set_ylabel("memory added (MiB)")
    a2.set_title("Memory scaling")
    a2.grid(alpha=0.3)
    fig.tight_layout()
    save(fig, "eval_scale.pdf")


def main():
    """Entry point: for each CSV that exists, call the matching plotting function. CSVs that have
    not been generated are automatically skipped (see `rows`)."""
    if (rs := rows("results_scale.csv")):
        scale_fig(rs)
    if (rs := rows("results_netem.csv")):
        netem_fig(rs)
    if (rs := rows("results_presence.csv")):
        presence_fig(rs)
    if (rs := rows("results_reactive.csv")):
        reactive_fig(rs)
    if (rs := rows("results_sweep.csv")):
        sweep_curves(rs)
        invariant_fig(rs)
    if (rs := rows("results_rollout.csv")):
        rollout_fig(rs)
    if (rs := rows("results_sensitivity.csv")):
        sensitivity_fig(rs)
    # Original two-load figures (kept as a reference/early version of RQ1-RQ2).
    if (rs := rows("results_runs.csv")):
        for ykey, ylabel, title, fname, log in [
            ("lost", "lost", "State loss (RQ1)", "eval_state_loss.pdf", False),
            ("grace_s", "grace (s)", "Grace granted (RQ2)", "eval_grace_budget.pdf", True),
        ]:
            fig, ax = plt.subplots(figsize=(6.0, 3.2))
            needs = sorted({float(r["need_s"]) for r in rs})
            x = range(len(needs))
            w = 0.2
            for i, pol in enumerate(POLICIES):
                ys = [next((float(r[ykey]) for r in rs if r["policy"] == pol and float(r["need_s"]) == n), 0) for n in needs]
                ax.bar([xi + (i - 1.5) * w for xi in x], ys, w, label=LABELS[pol], color=COLORS[pol])
            ax.set_xticks(list(x)); ax.set_xticklabels([f"need≈{n:.0f}s" for n in needs])
            ax.set_ylabel(ylabel); ax.set_title(title)
            if log: ax.set_yscale("log")
            ax.legend(fontsize=8, ncol=2); ax.grid(axis="y", alpha=0.3)
            fig.tight_layout(); save(fig, fname)


if __name__ == "__main__":
    main()
