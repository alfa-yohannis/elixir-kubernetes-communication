# grace_convergence (app)

Reference implementation of the grace-convergence controller described in the paper. See
`../DESIGN.md` for the analysis, requirements, design, and validation plan.

## Modules
- `GraceConvergence.Grace`: the grace-period policy `g = clamp(T_d + B/ρ + T_c + σ, g_min, g_max)`.
- `GraceConvergence.Probe`: the convergence probe (backlog, EWMA handoff rate, `T_c` estimate).
- `GraceConvergence.StatefulWorker` / `GraceConvergence.Workers`: Horde-distributed stateful processes.
- `GraceConvergence.Handoff`: drains the local workers by moving their state to a surviving node
  (throttled). The `:handoff_mode` config selects `:basic` (read the state, then stop the worker) or
  `:quiesced` (suspend the worker first, so no update acknowledged during the handoff is lost).
- `GraceConvergence.Shutdown`: the termination hook; picks the grace per the configured policy.
- `GraceConvergence.ProbeHTTP`: `/probe` (readings), `/healthz`, `/readyz`, and `POST /drain` (the
  preStop hook).
- `GraceConvergence.Operator`: the Kubernetes coordinator (`GRACE_ROLE=operator`). It evicts the
  StatefulSet's out-of-date pods one at a time, each with its own grace in
  `deleteOptions.gracePeriodSeconds`, computed from the pod's `/probe` and the throughput of the
  previous coordinated termination. The module documentation describes the loop and its settings.
- `GraceConvergence.LoadClient`: client processes that send acknowledged updates to the workers
  during a handoff (`harness/concurrency.exs`).
- `GraceConvergence.Harness`: the experiment driver (`run/2`, `run_sweep/3`, `rollout/4`,
  `overhead/1`, `scale/1`, `reactive_backoff/3`).
- `GraceConvergence.Presence`: a `Phoenix.Tracker` presence (the CRDT engine behind
  Phoenix.Presence), used to measure the real convergence time `T_c`.

## Running the tests and experiments

### 1. Unit tests (fast, no cluster)
```bash
mix deps.get
mix compile
mix test                 # 24 unit tests; the :cluster suite is excluded by default
```
They cover the grace policy (including property tests), the probe, the workers, and the coordinator's
decision function.

### 2. Multi-node integration test: a real two-node BEAM cluster
The primary must be a distributed node, so launch it explicitly (it starts the survivor peer itself
through `:peer`):
```bash
MIX_ENV=test elixir --name primary@127.0.0.1 --cookie ck -S mix test --only cluster
```
Asserts that (a) a graceful drain hands off **all** local workers to the survivor with their state
preserved, and (b) a grace that is too short truncates the handoff (`{:timeout, remaining>0}`, the
state-loss case). The BEAM starts `epmd` automatically.

### 3. Manual two-node probe (watch a handoff live)
```bash
MIX_ENV=test elixir --name primary@127.0.0.1 --cookie ck -S mix run scripts/cluster_probe.exs
```
Prints the worker placement before and after, and the drain result, e.g.
`BEFORE local_primary=20 local_peer=20 … drain result=:ok … AFTER local_primary=0 local_peer=40`.

### 4. Single-node REPL
```bash
iex -S mix
iex> GraceConvergence.start_many(500)    # create 500 stateful workers
iex> GraceConvergence.reading()          # probe reading (backlog, rate, T_c)
iex> GraceConvergence.drain_and_await()  # run the adaptive drain
```

### 5. Experiment suite (real data in `../../data/`, figures through `../analysis/plot.py`)
Every harness runs with a distributed primary and starts its own survivor. **Never run
`pkill -f '…@127.0.0.1'`**: the pattern matches your own shell's command line and kills it (exit 144).
Kill stray BEAM processes by PID.
```bash
P="MIX_ENV=test elixir --name primary@127.0.0.1 --cookie ck -S mix run"
$P harness/run.exs             # two table loads                     -> results_runs.csv
$P harness/sweep.exs           # sweep, rollout, overhead, sensitivity -> results_{sweep,rollout,overhead,sensitivity}.csv
$P harness/repeats.exs         # 10 and 5 repeats (CIs)              -> results_runs_ci.csv, results_rollout_ci.csv
$P harness/overhead_clean.exs  # overhead medians (RQ4)              -> standard output
$P harness/scale.exs           # |H| 1k to 80k                       -> results_scale.csv
$P harness/noisy.exs           # unthrottled, idle vs contended      -> results_noisy.csv
$P harness/presence.exs        # Phoenix.Presence convergence        -> results_presence.csv
$P harness/multinode.exs       # four nodes; reactive baseline       -> results_multinode*.csv, results_reactive.csv
$P harness/prospective.exs     # estimators tested prospectively     -> results_prospective.csv
$P harness/concurrency.exs     # clients during the handoff          -> results_concurrency*.csv
$P harness/baselines.exs       # tuned fixed grace, drain until done -> results_baselines.csv
python3 ../analysis/plot.py    # render all figures
```
`noisy.exs` and `prospective.exs` pin the two nodes to cores 0-7 and 8-15; set `LEAVER_CPUS` and
`SURV_CPUS` on a machine with fewer cores. `harness/twohost.exs` (RQ16) runs the survivor on a second
machine; its header gives the commands for both machines.

The Kubernetes experiments live in `../k8s/` (see `../k8s/README.md`).

## Termination policies (config `:grace_policy`)
`:m3` (adaptive, default) · `:until_done` (drain until the backlog is empty, capped at `:hook_cap`) ·
`:prestop_sleep` (fixed `:static_grace`) · `:static30` · `:static300`. Switch per run, e.g.
`config :grace_convergence, grace_policy: :static30`. In the release, `GRACE_POLICY` and
`GRACE_HANDOFF_MODE` set them at boot (`config/runtime.exs`).
