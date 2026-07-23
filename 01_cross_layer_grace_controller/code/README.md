# code/ — artifact & experiment harnesses

Reference implementation of the grace-convergence controller together with the harnesses that
produce `../data/` and `../figures/`. See `DESIGN.md` for the analysis → requirements → design →
validation trail, and `app/README.md` / `k8s/README.md` for how to run everything.

## Layout (as built)
```
code/
├── app/                        # Elixir/OTP mix project `grace_convergence`
│   ├── lib/grace_convergence/  #   grace (policy), probe, workers, stateful_worker, handoff,
│   │                           #   shutdown (preStop), probe_http, operator (kubectl-based), harness
│   ├── harness/                #   run.exs, sweep.exs, repeats.exs (CIs), scale.exs (scalability) + scripts/
│   ├── test/                   #   grace_test (6 unit), cluster_handoff_test (2, :peer 2-node)
│   └── config/                 #   config/test/prod (prod = libcluster Kubernetes strategy)
├── k8s/                        # rbac.yaml, app.yaml, operator.yaml + netem.sh (real latency), faults.sh
├── analysis/plot.py            # data/*.csv -> figures/*.pdf (matplotlib)
└── Dockerfile                  # one multi-stage image; GRACE_ROLE switches app vs operator
```

## Experiment scenarios (baselines)
- (a) static 30 s, (b) over-provisioned 300 s, (c) preStop fixed sleep, (d) the **adaptive
  controller** — swept over the handoff backlog `|H|` and the rate `ρ`.

## Status
- **Local BEAM:** 6/6 unit + 2/2 two-node cluster integration tests pass; the full experiment
  suite produces the real `../data/*.csv`.
- **Kubernetes (kind):** app + operator deployed; the operator patches
  `terminationGracePeriodSeconds` from the runtime backlog; the real-latency (`tc netem`) and
  fail-safe injection experiments ran on the cluster.
- The coordinator is a **`kubectl`-based GenServer operator**
  (`lib/grace_convergence/operator.ex`), **not** Bonny.

## Reproduction
```bash
# BEAM experiments (from code/app), then figures:
MIX_ENV=test elixir --name primary@127.0.0.1 --cookie ck -S mix run harness/run.exs   # + sweep/repeats/scale
python3 analysis/plot.py
# Kubernetes: see k8s/README.md, then bash k8s/netem.sh and bash k8s/faults.sh
```
Toolchain: Elixir/Erlang/mix + Docker; `kind` + `kubectl` on the PATH.
**Never run `pkill -f '…@127.0.0.1'`** around the harnesses (the pattern matches your own running
shell's command line → exit 144).
