# code/: artifact and experiment harnesses

Reference implementation of the grace-convergence controller and the harnesses that produce `../data/`
and `../figures/`. `DESIGN.md` records the analysis, requirements, design, and validation;
`app/README.md` and `k8s/README.md` explain how to run everything.

## Layout
```
code/
├── app/                        # Elixir/OTP mix project `grace_convergence`
│   ├── lib/grace_convergence/  #   grace (policy), probe, workers, stateful_worker, handoff, shutdown
│   │                           #   (preStop drain), probe_http, operator (the coordinator), load_client,
│   │                           #   presence, harness
│   ├── harness/                #   one script per experiment (run, sweep, repeats, overhead_clean, scale,
│   │                           #   noisy, presence, multinode, prospective, concurrency, baselines, twohost)
│   ├── test/                   #   24 unit tests; 2 two-node cluster tests (:peer)
│   └── config/                 #   config/test/prod (prod = libcluster Kubernetes strategy) + runtime.exs
├── k8s/                        # manifests and scripts of the revised design; legacy/ = version 1.0.0
├── analysis/plot.py            # data/*.csv -> figures/*.pdf (matplotlib)
├── analysis/summarize_*.py    # the numbers of RQ12, RQ14 to RQ16 and the noisy-machine run, from data/
└── Dockerfile                  # one multi-stage image; GRACE_ROLE selects the application or the coordinator
```

## The coordinator
`lib/grace_convergence/operator.ex` is a GenServer that calls `kubectl`; it does not use an operator
framework. The application runs as a StatefulSet with `updateStrategy: OnDelete`. The coordinator evicts
out-of-date pods, and pods a coordinated drain marked, one at a time and only when every replica is
Ready, each with its own grace in `deleteOptions.gracePeriodSeconds`. The grace comes from the pod's
backlog (its `/probe`) and half the throughput of the previous coordinated termination; with no usable
history, or when the probe cannot be read, the pod gets g_max. Version 1.0.0 patched the Deployment
template's `terminationGracePeriodSeconds` instead, which reached only pods created afterwards; its
manifests are in `k8s/legacy/`.

## Policies compared
A fixed 30 s grace, an over-provisioned 300 s grace, a fixed `preStop` sleep, a fixed grace tuned on
past terminations, a hook that drains until done under a 300 s cap, and the adaptive controller, over
the handoff backlog `|H|`, the handoff rate `ρ`, load spikes, slowdowns, and stalled handoffs.

## Reproduction
```bash
# BEAM experiments, from code/app; each harness writes its CSV under data/:
MIX_ENV=test elixir --name primary@127.0.0.1 --cookie ck -S mix run harness/run.exs   # and the other harnesses
python3 ../analysis/plot.py      # the figures, into figures/
# Kubernetes (the scripts change to their own directory, so they run from anywhere):
bash ../k8s/setup_v2.sh && bash ../k8s/run_traces_v2.sh && bash ../k8s/run_conditions.sh   # see k8s/README.md
```
Toolchain: Elixir, Erlang, and mix; Docker, `kind`, and `kubectl` on the PATH for Kubernetes.
**Never run `pkill -f '…@127.0.0.1'`** around the harnesses: the pattern matches your own shell's
command line and kills it (exit 144).
