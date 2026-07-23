# Prototype: Analysis → Requirements → Design → Validation

Reference implementation of the paper's **grace-convergence controller**. This document is the
engineering basis for the code under `code/`. The build order is bottom-up and
**can be validated locally first** (multi-node BEAM on one host, no Kubernetes), then on Kubernetes.

---

## 1. Analysis

**Problem (from the paper).** During a rolling update or node drain, a pod being shut down must
*drain*, *hand off* its stateful processes, and let the cluster *re-converge* within the fixed
`terminationGracePeriodSeconds` deadline. If that fixed grace is shorter than the (load-dependent)
time actually required, `SIGKILL` truncates the handoff and state is lost; if it is set defensively
high, every rollout becomes slow. The information that should size the deadline lives in the
runtime; the control that enforces it lives in the orchestrator; nothing connects the two.

**What the prototype must demonstrate (mapped to the paper's research questions).**
- **RQ1 (correctness):** a fixed 30 s grace truncates handoffs and loses state under load;
  the controller eliminates that loss.
- **RQ2 (efficiency):** the controller's grace/rollout time is far below an over-provisioned
  300 s grace.
- **RQ3 (adaptivity):** the controller tracks load changes (backlog spikes, rate drops) without
  deadlock or zombie pods.
- **RQ4 (overhead):** probe latency, per-process memory, handoff throughput, operator footprint.
- **RQ5 (robustness):** the grace's sensitivity to σ, the g bounds, and ρ-estimation error.
- **RQ6 (scalability):** how the handoff cost scales with per-node \|H\|, and where the per-node
  ceiling sits.
- **RQ7 (network realism):** under real inter-pod latency, does ρ (and the grace) track the
  degraded handoff throughput? Backed by `Proposition 1`: the policy provably satisfies the
  grace-safety invariant under a conservative rate estimate.
- **RQ8 (realistic workload):** does the mechanism hold on an unmodified distributed Phoenix
  feature (Phoenix.Presence / Phoenix.Tracker), and what real convergence time `T_c` must the
  grace cover?

**Measured quantities we must produce (real data → `../data/`):** stateful processes lost,
total rolling-update duration, p50/p99 handoff completion time, premature `SIGKILL` count,
grace actually used vs. the safety floor.

**Environment reality.** Elixir/Erlang/Docker are available. The core handoff/convergence/grace
logic can be validated on a **local multi-node BEAM cluster** (several `iex`/release nodes on one
host via EPMD) before Kubernetes is involved — this de-risks the hardest logic early.

---

## 2. Requirements

### Functional
- **FR1 — Stateful workload.** A Horde-distributed registry of stateful processes
  (`StatefulWorker`) whose in-memory state must survive a node leaving via a Horde handoff.
  The count `|H|` is configurable.
- **FR2 — Convergence probe.** A read-only endpoint exposing, per node: the handoff backlog `B`
  (processes still to be moved), the observed handoff rate `ρ` (EWMA), the
  membership/convergence state, and the convergence-time estimate `T_c`. (HTTP + in-VM API.)
- **FR3 — Grace computation.** Given the probe values, compute
  `g = clamp(T_d + B/ρ + T_c + σ, g_min, g_max)` (the paper's Equation 2 with the margin σ and
  the bounds).
- **FR4 — Adaptive termination.** On `SIGTERM`, drain, then **block until the handoff backlog is
  empty** (not a fixed sleep), bounded by `g_max`; report completion.
- **FR5 — Coordinator/operator.** Set `terminationGracePeriodSeconds = g` per pod and pace the
  rollout (admit the next pod only when the current one reports the handoff complete or `g` has
  elapsed).
- **FR6 — Baselines.** A selectable termination policy: `static30`, `static300`, `prestop_sleep`,
  `m3` (adaptive) — so the harness can compare all four.
- **FR7 — Harness.** Run repeated rolling updates / drains, inject faults (kill a node, throttle
  the CPU to lower ρ, spike `|H|`), and collect the §1 metrics into CSVs under `../data/`.

### Non-functional
- **NFR1 — Fail-safe:** an unavailable/nonsensical probe ⇒ fall back to the configured
  conservative grace (safe by default). `g_min`/`g_max` bound both directions; setting is
  idempotent.
- **NFR2 — Low overhead:** the probe is side-effect free; rate smoothing is O(1).
- **NFR3 — Reproducibility:** `make reproduce` regenerates every CSV and figure; dependencies are
  pinned.
- **NFR4 — Runs on a dev machine:** single-host kind/k3s on an ordinary workstation suffices.
- **NFR5 — No fabricated data:** every CSV row comes from a real run.

---

## 3. Design

### Role → component (matches the paper's `tab:roles`)
| Role | Component (module / artifact) |
|---|---|
| Membership layer | `libcluster` topology (`Cluster.Strategy.Kubernetes` in-cluster; `Epmd`/`Gossip` locally) |
| Registry & handoff layer | `Horde.Registry` + `Horde.DynamicSupervisor` hosting `StatefulWorker` |
| Convergence probe | `GraceConvergence.Probe` (+ the Plug/Bandit endpoint `GraceConvergence.ProbeHTTP`) |
| Adaptive termination hook | `GraceConvergence.Shutdown` (traps the shutdown, blocks until the backlog drains) |
| Coordinator (operator) | `GraceConvergence.Operator` — a GenServer reconcile loop that shells out to `kubectl` (System.cmd) to read pods and patch TGPS (**not** Bonny) |
| Grace-convergence controller | `GraceConvergence.Grace` (the policy `g = clamp(...)`) |

### Key data structures / interfaces
- **Probe reading** (JSON + struct): `{node, backlog, rate_eps, converged?, t_c_ms, in_flight}`.
- **Grace policy:** `Grace.compute(reading, %{sigma, g_min, g_max, t_d}) -> g_seconds`.
- **Shutdown protocol:** on `:terminate`/SIGTERM → `Shutdown.drain()` then
  `Shutdown.await_handoff(timeout: g_max)` loops on `Probe.backlog/0` until 0.
- **Policy switch (FR6):** the `:grace_policy` config = `:static30 | :static300 | :prestop_sleep | :m3`.

### Local-first cluster formation
- Locally: the libcluster Epmd/Gossip strategy forms a cluster of `n` named nodes on one host;
  Horde spreads the `StatefulWorker`s; killing a node triggers the handoff — letting us measure
  `ρ`, `B`, `T_c` **without Kubernetes**.
- On Kubernetes: swap libcluster to the Kubernetes strategy; the operator patches TGPS and paces
  the rollout.

### The grace formula (single source of truth)
```
g* = T_d + B/ρ + T_c + σ
g  = min(g_max, max(g_min, g*))
```
`T_d` is measured at drain start; `B`,`ρ`,`T_c` come from the probe; `σ` is the safety margin.

---

## 4. Validation plan (design validation before/alongside development)

- **V1 — Logic, local, no k8s:** unit tests for `Grace.compute` (bounds, fallback) plus an
  integration test that runs `n` local BEAM nodes, registers `|H|` workers, kills one node, and
  asserts that (a) Horde hands off every worker, (b) `Probe.backlog` returns to 0, (c)
  `await_handoff` returns before `g_max`. This validates the core invariant cheaply.
- **V2 — Policy-comparison harness, local:** run all four policies (FR6) against scripted
  kill/handoff scenarios with varying `|H|` and throttled `ρ`; emit CSVs; confirm `static30`
  loses state when `B/ρ > 30 s` while `m3` does not — the central claim.
- **V3 — Kubernetes:** deploy the app + operator on `kind`, run a rolling update, and reproduce
  V2 on a real cluster (declared as single-host emulation — a threat to validity). **DONE**
  (including the 6-replica scale-up).
- **V4 — Statistical rigor:** repeat the headline scenarios (N=10 table, N=5 rollout,
  `repeats.exs`) and report mean ± 95% CI. **DONE** — loss/grace exactly reproducible (CI=0),
  drain ±0.005 s.
- **V5 — Real network latency:** inject `tc netem` on kind pods (`k8s/netem.sh`) and confirm the
  measured RTT drives ρ and the grace. **DONE** — ρ≈1/RTT collapses; the grace saturates at
  g_max past ~100 ms.
- **V6 — Fail-safe injection:** crash the operator, present an unusable probe, revoke the RBAC
  API (`k8s/faults.sh`); confirm conservative degradation. **DONE** — recovery / g_max fallback /
  no crash.
- **V7 — Realistic workload (Phoenix.Presence):** track N presences on `Phoenix.Tracker`, drain a
  node, measure the real re-convergence T_c (`harness/presence.exs`). **DONE** — T_c ≈ 1.5 s,
  ~constant in N (set by the CRDT broadcast period); ~30× the naive 50 ms heuristic, covered by σ.
- **Exit criteria:** V1 green; V2 shows the predicted state-loss/rollout-time separation on real
  measurements; V3 reproduces the trend; V4–V6 confirm determinism, latency tracking, and
  fail-safety. **All met.**

---

## 5. Build milestones (this prototype)
1. **Milestone 1 — DONE:** the `app/` mix project — Horde + libcluster + `StatefulWorker` +
   `Probe` + `Grace` + `Shutdown` + the HTTP probe; `Grace` unit tests (6/6). *(the locally
   validatable core)*
2. **Milestone 2 — DONE:** the local 2-node integration test (V1, 2/2 pass) + the policy switch
   (FR6). V1's exit criteria met: a graceful handoff completes with state preserved; a too-short
   grace truncates it. Hosting uses a local `DynamicSupervisor` + `Horde.Registry` (controlled
   survivor placement).
3. **Milestone 3 — DONE:** `harness/run.exs` → real `data/results_runs.csv`; `analysis/plot.py`
   → figures. V2 confirmed: a fixed 30 s loses 40/160 once need>grace; the adaptive policy loses
   0, grace 16→46 s vs a fixed 300 s.
4. **Milestone 4 — DONE (incl. V3):** `GraceConvergence.Operator` (patches
   `terminationGracePeriodSeconds` from `/probe`), the `k8s/` manifests (preStop→`/drain`, PDB,
   headless service, RBAC), the `Dockerfile`. V3 ran on a `kind` cluster: a 3-replica BEAM
   cluster via libcluster; the operator patched the grace 6→26 s from the runtime backlog. (The
   quantitative numbers still come from Milestone 3; V3 validates the deployment + loop.)
5. **Milestone 5 — DONE:** the extended evaluation — `harness/sweep.exs` adds overhead
   (probe ~4 µs, ~6 KB/process, ~8k handoffs/s), a repeated load sweep, and grace sensitivity.
6. **Milestone 6 — DONE:** scalability — `harness/scale.exs` sweeps \|H\| 1k→80k →
   `results_scale.csv`; per-node ceiling ≈30–35k (under a 600 s budget: 5,632/40k & 69,038/80k
   lost); memory linear.
7. **Milestone 7 — DONE (rigor hardening):** statistical rigor (V4, `repeats.exs`), real network
   latency (V5, `k8s/netem.sh`), fail-safe injection (V6, `k8s/faults.sh`), the realistic
   Phoenix.Presence workload (V7, `harness/presence.exs`), and `Proposition 1` (the safety
   proof). The paper gained an §Implementation (with code listings), Appendices, and a
   Practitioner-guidance subsection; every float is referenced, 0 undefined references.

> Keep dependencies pinned in `app/mix.exs`.
> **Gotcha:** never run `pkill -f '…@127.0.0.1'` around the harnesses — the pattern matches the
> running shell's own command line (exit 144, no output). Kill orphan beams by PID. For
> `netem.sh`, pause the operator first (its rollout would kill the leaving node
> mid-measurement).
