# data/ — experiment results (real measurements only)

CSV outputs from `../code/harness/` (BEAM experiments) and `../code/k8s/` (cluster experiments).
**Every row comes from a real run — no fabricated data.** Regenerate figures with
`python3 ../code/analysis/plot.py`.

| File | Produced by | Contents |
|---|---|---|
| `results_runs.csv` | `harness/run.exs` | two-load matrix (Table 1): policy, need, grace, drain, lost |
| `results_runs_ci.csv` | `harness/repeats.exs` | the two table loads × 4 policies × **10 repeats** (confidence intervals) |
| `results_sweep.csv` | `harness/sweep.exs` | load sweep, need ∈ {10,25,40}s × 4 policies × 3 repeats (RQ1/RQ2 curves) |
| `results_rollout.csv` | `harness/sweep.exs` | three-pod rolling-update time per policy (RQ2) |
| `results_rollout_ci.csv` | `harness/repeats.exs` | rolling-update time × 4 policies × **5 repeats** (reproducibility) |
| `results_overhead.csv` | `harness/sweep.exs` | controller overhead: probe latency, per-process memory, throughput (RQ4) |
| `results_sensitivity.csv` | `harness/sweep.exs` | grace sensitivity to σ, g-bounds, ρ-estimate error (RQ5) |
| `results_scale.csv` | `harness/scale.exs` | per-node scalability, \|H\| 1k→80k: start, mem, drain, throughput, lost (RQ6) |
| `results_noisy.csv` | `harness/noisy.exs` | **unthrottled** drains, idle vs CPU-contended (8+8 repeats, nodes pinned to disjoint cores): drain, lost, EWMA rate, next-grace (noise robustness) |
| `results_netem.csv` | `k8s/netem.sh` | **real** inter-pod latency on kind: injected delay → RTT, ρ, grace (RQ7) |
| `results_netem_jitter.csv` | `k8s/netem_jitter.sh` | **real** fluctuating latency (Gaussian/correlated jitter, 1% loss) × 5 repeats: RTT mean/std/max, EWMA rate, need, grace, safe flag (RQ7 jitter) |
| `results_presence.csv` | `harness/presence.exs` | Phoenix.Presence (Phoenix.Tracker) convergence vs N: add/re-converge (T_c) (RQ8) |
| `results_multinode.csv`, `results_multinode_dist.csv` | `harness/multinode.exs` | four-node cluster: loss and grace per policy, and how the handoff spreads over the survivors (RQ9) |
| `results_reactive.csv` | `harness/multinode.exs` | reactive doubling baseline: grace and loss per attempt (RQ10) |
| `results_prospective.csv` | `harness/prospective.exs` | estimators tested prospectively: every termination gets the grace computed beforehand and is cut off at it; idle, then CPU-contended (RQ12); console output in `prospective_console.out` |
| `results_concurrency.csv`, `results_concurrency_hot.csv` | `harness/concurrency.exs` | client requests during the handoff, basic vs quiesced handoff, normal and hot-key load: acknowledged, failed, lost acknowledgements, outage per worker (RQ14) |
| `results_baselines.csv` | `harness/baselines.exs` | fixed 30 s, tuned fixed, adaptive (x1, x0.5), drain-until-done capped at 300 s, in five scenarios, two runs each (RQ15); console output in `baselines_console.out` |
| `k8s_coord_overhead.txt` | `k8s/coord_overhead.sh` | revised coordinator at steady state: pass time, memory, CPU over 60 s (RQ4) |

## Kubernetes traces (directories)

Each holds the recorder's API snapshots (`k8s.ndjson`), the pod and template tables
(`pods.csv`, `templates.csv`), the summary of `k8s/trace_analyze.py` (`analysis.txt`), the logs of the
coordinator and of the application pods, and, for the revised design, the merged order of events
(`events.csv`, from `k8s/trace_events.py`).

| Directory | Produced by | Contents |
|---|---|---|
| `trace_legacy/` | `k8s/legacy/trace_legacy.sh` | the submitted design: template patches, rollouts, the grace each deleted pod got (RQ11) |
| `trace_v2_cold/`, `trace_v2_warm/` | `k8s/trace_v2.sh` | the revised design: a rollout with a freshly started coordinator, then one with its rate history (RQ11) |
| `trace_v2_beyond/` | `k8s/trace_v2.sh` | a backlog whose handoff needs more than g_max (RQ13) |
| `trace_drain/` | `k8s/trace_drain.sh` | a plain `kubectl drain` and a coordinated drain (RQ11) |
| `trace_faults_v2/` | `k8s/trace_faults_v2.sh` | coordinator deleted mid-rollout; eviction permission revoked (fail-safe table) |
| `superseded/` | | runs that the paper does not use: `trace_drain_run1/` lost the coordinator's log when the drain evicted the coordinator |

Columns are self-describing (header row in each file). The scalability ceiling is near \|H\|≈30–35k
(under a 600 s budget: 5,632/40,000 and 69,038/80,000 lost); netem shows ρ≈1/RTT collapsing and the
grace saturating g_max beyond ~100 ms RTT.
