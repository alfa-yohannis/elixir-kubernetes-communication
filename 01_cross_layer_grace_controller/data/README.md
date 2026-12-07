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
| `results_overhead.csv` | `harness/sweep.exs` | controller overhead: probe latency, per-process memory, throughput (RQ4); medians of five idle repeats (`harness/overhead_clean.exs`) for the submitted version. The same harness run again for the revision, one run at a time on a quiet host, is in `overhead_clean_console.out` (medians 3.63 us, 3,916 bytes, 9,076 per second) |
| `results_sensitivity.csv` | `harness/sweep.exs` | grace sensitivity to σ, g-bounds, ρ-estimate error (RQ5) |
| `results_scale.csv` | `harness/scale.exs` | per-node scalability, \|H\| 1k→80k: start, mem, drain, throughput, lost (RQ6) |
| `results_noisy.csv` | `harness/noisy.exs` | **unthrottled** drains, idle vs CPU-contended (8+8 repeats, nodes pinned to disjoint cores): drain, lost, EWMA rate, next-grace (noise robustness); rerun for the revision with the host's other services stopped, console output in `noisy_console.out` |
| `results_netem.csv` | `k8s/netem.sh` | **real** inter-pod latency on kind: injected delay → RTT, ρ, grace (RQ7) |
| `results_netem_jitter.csv` | `k8s/netem_jitter.sh` | **real** fluctuating latency (Gaussian/correlated jitter, 1% loss) × 5 repeats: RTT mean/std/max, EWMA rate, need, grace, safe flag (RQ7 jitter) |
| `results_presence.csv` | `harness/presence.exs` | Phoenix.Presence (Phoenix.Tracker) convergence vs N: add/re-converge (T_c) (RQ8) |
| `results_multinode.csv`, `results_multinode_dist.csv` | `harness/multinode.exs` | four-node cluster: loss and grace per policy, and how the handoff spreads over the survivors (RQ9) |
| `results_reactive.csv` | `harness/multinode.exs` | reactive doubling baseline: grace and loss per attempt (RQ10) |
| `results_prospective.csv` | `harness/prospective.exs` | estimators tested prospectively: every termination gets the grace computed beforehand and is cut off at it; idle, then CPU-contended (RQ12); console output in `prospective_console.out` |
| `results_concurrency.csv`, `results_concurrency_hot.csv` | `harness/concurrency.exs` | client requests during the handoff, basic vs quiesced handoff, normal and hot-key load: acknowledged, failed, lost acknowledgements, outage per worker (RQ14); console output in `concurrency_console.out` and `concurrency_hot_console.out` |
| `results_baselines.csv` | `harness/baselines.exs` | fixed 30 s, tuned fixed, adaptive (x1, x0.5), drain-until-done capped at 300 s, in five scenarios, two runs each (RQ15); console output in `baselines_console.out` |
| `results_twohost_rtt.csv` | `harness/twohost.exs` | round-trip time of a distribution call from the leaving node to the survivor on a second machine, 200 samples (RQ16) |
| `results_twohost_drains.csv` | `harness/twohost.exs` | unthrottled drains to the second machine: workers started, workers on the survivor afterwards, drain time, lost, workers moved by pid (`unlisted`), throughput, rate EWMA (RQ16) |
| `results_twohost_prospective.csv` | `harness/twohost.exs` | the halved history estimator and the submitted EWMA tested prospectively across machines, quiet link then link contention; same columns as the drains plus grace and rate used (RQ16) |
| `results_twohost_concurrency.csv` | `harness/twohost.exs` | client requests during a handoff to the second machine, basic vs quiesced, as in `results_concurrency.csv` (RQ16); console output of the whole run in `twohost_console.out` |
| `k8s_coord_overhead.txt` | `k8s/coord_overhead.sh` | revised coordinator at steady state: pass time, memory, CPU over 60 s (RQ4) |
| `results_k8s_conditions.csv`, `results_k8s_conditions_runs.csv`, `trace_cond_summary.txt` | `k8s/run_conditions.sh` (`k8s/trace_conditions_summary.py`) | rollouts under control-plane delay, a mid-rollout rate drop, and a concurrent `kubectl drain`: per termination (who started it, computed and applied grace, handed off, how the container ended) and per run (kubectl and coordinator-pass latency, rollout time, pods unavailable at once, drain, live workers before and after) (RQ17) |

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
| `trace_drain/` | `k8s/trace_drain.sh` | a plain `kubectl drain` and a coordinated drain (RQ11); `drain_console.txt` is the console output of the run, with the drains' own output |
| `trace_faults_v2/` | `k8s/trace_faults_v2.sh` | coordinator deleted mid-rollout; eviction permission revoked (fail-safe table) |
| `trace_cond_delay0/`, `trace_cond_delay100/`, `trace_cond_delay300/` | `k8s/trace_conditions.sh` | a rollout with 0, 100, and 300 ms of delay on the control-plane node (RQ17); each also holds the kubectl and coordinator-pass latency (`api_latency.txt`) |
| `trace_cond_drain/`, `trace_cond_combined/` | `k8s/trace_conditions.sh` | a rollout with a `kubectl drain` started at its second eviction, without and with 300 ms of delay and a drop of the handoff rate from 10/s to 5/s (RQ17); `drain.txt` is the drain's output |
| `superseded/` | | runs that the paper does not use as its results: `trace_drain_run1/` lost the coordinator's log when the drain evicted the coordinator; `trace_cond_drain_antiaffinity/` is the first run of `trace_cond_drain`, whose pod anti-affinity also kept grace-0's replacement off the coordinator's node, so that it stayed Pending until the drained node was uncordoned by hand (`MANUAL_UNCORDON.json`; the paper mentions it under RQ17); `before_quiet_reruns/` holds the first runs of RQ12, RQ14 and RQ15, made while other experiments or the host's other services ran, and the submitted version's noisy-machine run (`results_noisy.csv`, made in July 2026). The results above come from reruns made one at a time with those services stopped; the paper mentions the first RQ14 run, which lost one acknowledged update with the basic handoff in one run of each configuration, and the July noisy-machine run (drains of 8.2 and 36.2 s). The Kubernetes traces above were also rerun once the other experiments had finished; the earlier traces, which the paper does not use, are in the repository's history |

Columns are self-describing (header row in each file). The scalability ceiling is near \|H\|≈30–35k
(under a 600 s budget: 5,632/40,000 and 69,038/80,000 lost); netem shows ρ≈1/RTT collapsing and the
grace saturating g_max beyond ~100 ms RTT.
