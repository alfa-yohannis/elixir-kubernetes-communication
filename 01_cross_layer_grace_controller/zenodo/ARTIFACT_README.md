# Artifact for "Closing the Grace Gap: Sizing Shutdown Deadlines for Stateful Clustered Applications on Kubernetes"

Version 1.1.0. This snapshot accompanies the revised manuscript submitted to *Software: Practice and
Experience*. It holds the reference implementation, the experiment harnesses, every measurement and
Kubernetes trace behind the paper, the figure pipeline, and the manuscript sources. Version 1.0.0, the
snapshot of the version first submitted, stays in the same Zenodo record as
`grace-controller-artifact-v1.0.0.tar.gz`; the paper's trace of the submitted design and its latency
experiments use an image built from it.

**Authors:** Alfa Yohannis (Universitas Pradita) and Alexander Waworuntu (Universitas Multimedia
Nusantara). **License:** Apache-2.0 (`code/LICENSE`).

## What this is

Kubernetes gives a terminating pod a fixed grace period and then kills it. A stateful Erlang/BEAM
cluster (Elixir with libcluster and Horde) spends that time moving the departing pod's in-memory state
to the pods that stay. The time needed grows with the backlog and shrinks with the handoff rate, so a
fixed grace either cuts the handoff short and loses state, or lets a stalled termination hold up a
rollout.

The coordinator in this artifact sizes the grace period of each termination:

```
g = clamp(T_d + B/ρ̂ + T_c + σ, g_min, g_max)
```

`B` is the departing pod's handoff backlog, read from its probe; `ρ̂` is half the throughput of the
previous coordinated termination; `T_c` is the cluster's re-convergence time, `T_d` the
connection-drain time, and `σ` a safety margin. The coordinator sends `g` with the eviction request
(`deleteOptions.gracePeriodSeconds`), so the kubelet enforces it for that pod alone. A blocking
`preStop` hook hands the pod's workers off and returns when the backlog is empty.

## Changes since version 1.0.0

- Where the grace is applied. In 1.0.0 the operator wrote the computed grace into the Deployment's pod
  template. Kubernetes fixes a pod's grace when the pod is created, unless the deletion request carries
  its own value, so the patched value reached only pods created afterwards, and each patch started a
  rollout. `data/trace_legacy/` records this. In 1.1.0 the application runs as a StatefulSet with
  `updateStrategy: OnDelete`, and the coordinator evicts each pod itself, one at a time and only when
  every replica is Ready, with that pod's own grace. A pod counts as gone when the pod object with its
  UID disappears from the API server. With no usable rate history, or when the probe cannot be read,
  the pod gets `g_max`.
- The handoff can suspend each worker (`:sys.suspend/2`) before reading its state, so an update that
  reaches the worker during the handoff is never acknowledged and then lost. The Kubernetes manifests
  use this mode (`GRACE_HANDOFF_MODE=quiesced`).
- The drain loop ends only when the node's own supervisor holds no worker. Across machines the
  registry's view on the leaving node can miss live workers for a while (RQ16); the loop hands such a
  worker off by its process identifier, and the probe counts it as `unlisted`.
- New harnesses: `prospective.exs` (RQ12), `concurrency.exs` (RQ14), `baselines.exs` (RQ15), and
  `twohost.exs` (RQ16).
- New Kubernetes scripts and traces for the revised design (RQ4, RQ11, RQ13, the fail-safe checks,
  and RQ17: control-plane delay, a drop in the handoff rate, and a `kubectl drain` during a rollout).
  The 1.0.0 manifests are in `code/k8s/legacy/`.
- Scripts that set up a two-node k3s cluster on two machines, run the Kubernetes traces on it, and
  remove it (`code/k8s/multihost/`, RQ18). Its traces are in `data/k3s_twohost/`.
- The experiments added in 1.1.0, apart from the trace of the submitted design, ran one at a time with
  the host's other services stopped, and so did reruns of the noisy-machine experiment and of the overhead
  medians. `data/superseded/` keeps earlier runs that the paper mentions.
- `code_guide/`, a guide to the code written for students, is left out of this version because it
  describes the 1.0.0 design. Version 1.0.0 still contains it.

## Layout

```
code/           Elixir/OTP reference implementation and experiment harnesses
  app/          the grace_convergence application: probe, policy, handoff, shutdown hook, coordinator
  app/harness/  one script per experiment; each writes CSV files under data/
  k8s/          manifests and scripts of the revised design; legacy/ holds those of version 1.0.0,
                multihost/ the two-machine k3s cluster
  analysis/     plot.py renders every figure from data/*.csv; summarize_*.py print the numbers of
                RQ12, RQ14 to RQ16 and the noisy-machine run (k8s/summarize_v2.py and
                k8s/trace_conditions_summary.py do the same for the Kubernetes traces)
  Dockerfile    one image; GRACE_ROLE selects the application or the coordinator
data/           every CSV file and Kubernetes trace behind the paper (real measurements only)
figures/        diagram sources and the rendered plots
paper/          manuscript sources (Wiley NJD v5 class; build with XeLaTeX)
Makefile        reproduction targets (make help)
```

Each directory has a README: `code/README.md`, `code/app/README.md`, `code/k8s/README.md`,
`data/README.md` (which script produced which file), `figures/README.md`, and `paper/README.md`.
`code/DESIGN.md` records the analysis, requirements, design, and validation of the prototype.

## Requirements

- Elixir 1.16 or later on Erlang/OTP 26 or later. The experiments outside Kubernetes ran on
  Erlang/OTP 29 with Elixir 1.20; the container image uses `elixir:1.16-alpine`.
- Python 3 with matplotlib (`code/analysis/requirements.txt`) for the figures.
- Docker, kind, and kubectl for the Kubernetes experiments (we used kind 0.23 with Kubernetes 1.30).
  RQ18 needs two Linux machines on one network and k3s (we used v1.30.14+k3s2); see
  `code/k8s/multihost/README.md`.
- XeLaTeX for the manuscript.
- `noisy.exs` and `prospective.exs` pin the two nodes to disjoint cores with Linux `taskset` and
  expect 16 logical cores; set `LEAVER_CPUS` and `SURV_CPUS` (for example `0-3` and `4-7`) on other
  machines.

## Quick start

```sh
cd code/app && mix deps.get && mix test      # 24 unit tests, no cluster needed
MIX_ENV=test elixir --name primary@127.0.0.1 --cookie ck -S mix test --only cluster   # two-node handoff tests
```

## Reproducing each result

Every harness runs from `code/app` with a named node and starts its own survivor node:

```sh
MIX_ENV=test elixir --name primary@127.0.0.1 --cookie ck -S mix run harness/<script>.exs
```

| Script | Writes (under `data/`) | Paper |
|---|---|---|
| `run.exs` | `results_runs.csv` | RQ1, RQ2: the two table loads |
| `sweep.exs` | `results_sweep.csv`, `results_rollout.csv`, `results_overhead.csv`, `results_sensitivity.csv` | RQ1 to RQ5: load sweep, rolling update, overhead, sensitivity |
| `repeats.exs` | `results_runs_ci.csv`, `results_rollout_ci.csv` | confidence intervals (10 and 5 repeats) |
| `overhead_clean.exs` | standard output | RQ4: overhead medians |
| `scale.exs` | `results_scale.csv` | RQ6 |
| `noisy.exs` | `results_noisy.csv` | unthrottled drains, idle and under CPU contention |
| `presence.exs` | `results_presence.csv` | RQ8 |
| `multinode.exs` | `results_multinode.csv`, `results_multinode_dist.csv`, `results_reactive.csv` | RQ9, RQ10 |
| `prospective.exs` | `results_prospective.csv` | RQ12 |
| `concurrency.exs` | `results_concurrency.csv`, `results_concurrency_hot.csv` | RQ14 |
| `baselines.exs` | `results_baselines.csv` | RQ15 |
| `twohost.exs` | `results_twohost_*.csv` | RQ16, run with `BACKLOG=800 HOG_MS=350`; needs a second machine (commands in the script's header) |

`python3 code/analysis/plot.py` then renders the figures into `figures/`. `summarize_reruns.py`,
`summarize_baselines.py`, and `summarize_twohost.py` in the same folder print the numbers the paper
reports for RQ12, RQ14, RQ15, RQ16, and the noisy-machine run. For the Kubernetes traces, run from the
project root:

```sh
python3 code/k8s/summarize_v2.py data                          # RQ4, RQ11, RQ13, fail-safe checks
python3 code/k8s/trace_conditions_summary.py data/trace_cond_*  # RQ17
python3 code/k8s/summarize_v2.py data/k3s_twohost              # RQ18 (its "paper:" lines are the kind values)
python3 code/k8s/trace_conditions_summary.py data/k3s_twohost/trace_cond_*   # RQ18, conditions
```

Re-running a harness overwrites its CSV file with your machine's measurements. Absolute times depend on
the hardware. The pattern should reproduce: a fixed short grace loses state once the handoff outlasts
it, and the adaptive grace loses none while granting far less time than a defensive cap.

### Kubernetes (kind)

```sh
bash code/k8s/setup_v2.sh        # builds grace:v2, creates the three-node kind cluster grace2, applies the manifests
bash code/k8s/run_traces_v2.sh   # rollout traces, the run beyond g_max, fail-safe checks, node drains, overhead
bash code/k8s/run_conditions.sh  # control-plane delay, rate drop, and a kubectl drain during a rollout
kind delete cluster --name grace2
```

They write `data/trace_v2_cold/`, `trace_v2_warm/`, `trace_v2_beyond/`, `trace_drain/`,
`trace_faults_v2/`, and `k8s_coord_overhead.txt` (RQ4, RQ11, RQ13, and the fail-safe table), then
`data/trace_cond_*/`, `results_k8s_conditions.csv`, `results_k8s_conditions_runs.csv`, and
`trace_cond_summary.txt` (RQ17).

The trace of the submitted design (RQ11) and the latency experiments (RQ7) run on a one-node cluster
with the manifests in `code/k8s/legacy/` and an image built from version 1.0.0. `code/k8s/README.md`
gives the commands.

### Kubernetes across two machines (k3s)

`code/k8s/multihost/README.md` gives the steps: it installs a k3s server on one machine and an agent
on the other, deploys the same manifests and image, and removes everything afterwards.
`bash code/k8s/multihost/run_multihost.sh` then runs all the traces of the revised design above on that cluster and writes
them to `code/k8s/multihost/traces/SESSION/` under the same names (RQ18). The paper's session is in
`data/k3s_twohost/`.

> Never clean up experiment nodes with `pkill -f '...@127.0.0.1'`: the pattern matches your own
> shell's command line and kills it. Kill stray `beam.smp` processes by PID.

## Headline results

All measured; the paper's Evaluation section gives the details.

- A fixed 30 s grace loses 25% of the state in transit once the handoff outlasts it, and a grace tuned
  to past handoffs loses 41% when the backlog doubles. The coordinator loses none.
- A drain hook capped at 300 s is equally safe and fast, but the coordinator ends a stalled termination
  after 86 s instead of 300 s.
- On a three-node kind cluster every pod the coordinator evicted got the grace computed for it. On a
  one-node cluster, a grace written into the pod template, as in version 1.0.0, reached only pods
  created afterwards.
- The same held with the control plane's answers delayed by 100 or 300 ms, with a twofold drop in the
  handoff rate during the rollout, and with a `kubectl drain` competing with the coordinator. The 300 ms
  delay lengthened the rollout from 87 to 114 s, the disruption budget let one termination through at a
  time, and a pod that the drain itself evicted got the template's 120 s.
- On a two-node k3s cluster across two machines every pod the coordinator evicted again got the grace
  computed for it, under the same faults and conditions, and no worker was lost below the cap. The
  network lowered the handoff rate, so the graces were longer, and beyond the cap 33% of the backlog was
  lost instead of 20%. In one run a competing drain evicted a pod before the coordinator did, and that
  pod got the template's 120 s.
- Halving the measured rate prevented loss when the rate fell by up to twofold, on one host, across
  two machines, and on Kubernetes, but not after a sudden larger slowdown: three- to fourfold on one
  host, and more than 2.2-fold in a first, stopped session across two machines
  (`data/superseded/twohost_aborted/`).
- Beyond the 120 s cap the coordinator loses state like any bounded policy.
- Clients writing during the handoff lost no acknowledged update. A handoff left a worker unreachable
  for up to 0.6 s on one host and 2.7 s across two machines on Wi-Fi (one worker there had not answered
  again when the load stopped), where the link also bounded the handoff rate at 34 to 44 workers per
  second.

## Building the manuscript

```sh
cd paper && latexmk -xelatex main.tex
```
