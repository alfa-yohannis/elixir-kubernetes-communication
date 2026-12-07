# k8s/: the Kubernetes deployment

The manifests in this directory deploy the revised design. The design submitted first, whose operator
patched the Deployment template's `terminationGracePeriodSeconds`, is kept in `legacy/` because the
paper traces it (RQ11) and because the latency experiments ran on it.

## The revised design (this directory)
- `rbac.yaml`: ServiceAccounts and Roles. The application lists pods and endpoints for libcluster
  discovery. The coordinator may read pods and the StatefulSet and create `pods/eviction`; it may not
  edit any workload or template. It also holds `delete` on pods, used only by the alternative
  actuation mode (`GRACE_ACTUATION=delete`), which bypasses the disruption budget.
- `app.yaml`: the headless `Service` for BEAM discovery, the distribution-cookie `Secret`, the
  `PodDisruptionBudget` (`maxUnavailable: 1`), and the `StatefulSet` with `updateStrategy: OnDelete`
  and a template grace of 120 s (g_max, used for terminations the coordinator does not start). The
  `preStop` hook POSTs to `/drain`, which returns when the handoff is complete; its `wget` timeout of
  900 s exceeds any grace, so the kubelet's deadline is the one that binds. Readiness reads `/readyz`,
  which fails as soon as a drain starts.
- `operator.yaml`: the coordinator, a one-replica Deployment of the same image with
  `GRACE_ROLE=operator`. `GraceConvergence.Operator` replaces the StatefulSet's out-of-date pods, and
  pods marked `grace.io/evict=requested`, one at a time and only when every replica is Ready. For each
  pod it reads `/probe`, computes the grace with `Grace.compute/2` from the backlog and half the
  throughput of its previous coordinated termination (g_max with no usable history), and evicts the
  pod with that grace in `deleteOptions.gracePeriodSeconds`. It records the throughput once the pod
  object with that UID is gone; a termination that reached its grace is censored and clears the
  history. It calls `kubectl` (System.cmd); it does not use an operator framework.
- `grace-drain.sh NODE`: coordinated node drain. Cordons the node and marks its application pods; the
  coordinator evicts them with their own grace, then `kubectl drain` removes the rest.
- `kind-3node.yaml`: one control-plane node and two workers.

## Scripts for the revised design
- `setup_v2.sh`: builds `grace:v2`, creates the kind cluster `grace2`, loads the image, applies the
  manifests.
- `run_traces_v2.sh`: runs the following in the order of the paper's runs.
- `trace_v2.sh`: a coordinator-driven rollout over three pods with given backlogs (`BACKLOGS`), traced
  (cold and warm rollouts, and the run beyond g_max).
- `trace_drain.sh`: a plain `kubectl drain` and a coordinated drain, traced. It does not save the
  drain's own output; for the paper's run it is in `data/trace_drain/drain_console.txt`, taken from the
  console log of the run.
- `trace_faults_v2.sh`: fail-safe checks (coordinator deleted mid-rollout; eviction permission
  revoked).
- `coord_overhead.sh`: the coordinator's pass time, memory, and CPU at steady state.
- `run_conditions.sh`: runs `trace_conditions.sh` five times after `run_traces_v2.sh`: a rollout with
  no control-plane delay, with 100 ms and with 300 ms, with a `kubectl drain` during the rollout, and
  with all of 300 ms, a drop in the handoff rate from 10/s to 5/s after the first eviction, and the
  drain. `trace_conditions_summary.py` then writes `results_k8s_conditions.csv` (one row per
  termination) and `results_k8s_conditions_runs.csv` (one row per run).
- `trace_conditions.sh`: one such rollout. `DELAY_MS` adds `tc netem` delay on the control-plane
  node's `eth0`, which delays what the API server sends to the kubelets, the coordinator, and kubectl
  (etcd, the scheduler, and the controller manager reach it over localhost, and handoffs go from worker
  to worker). `RATE_AFTER` lowers the handoff rate of the pods not yet evicted once the first eviction
  has happened. `DRAIN_DURING=1` starts `kubectl drain` on grace-0's node at the second eviction and
  keeps the coordinator off that node with a node affinity, so the drain competes with it for the
  disruption budget instead of evicting it. A first version used a pod anti-affinity to grace-0; the
  scheduler applies that rule in both directions, so it also kept grace-0's replacement off the
  coordinator's node, and with the drained node cordoned the replacement stayed Pending
  (`data/superseded/trace_cond_drain_antiaffinity/`). The recorder and the script's polling run kubectl inside the
  control-plane node, so the delay does not slow the observation.
- `k8s_recorder.py` records API snapshots every 0.5 s (`RECORDER_KUBECTL` replaces the kubectl
  command, e.g. to run it inside the control-plane node); `trace_analyze.py` lists every pod that
  received a DELETE with its applied and spec grace; `trace_events.py` merges the coordinator's log,
  the hook's log, and the snapshots into the order of events of each coordinated termination
  (`events.csv`). The trace scripts follow a pod's log only once its container has started; an earlier
  version followed it from ContainerCreating, `kubectl logs -f` failed, and the hook lines of that pod
  were lost.
- `summarize_v2.py [DATA_DIR]` prints the numbers that the paper's Kubernetes passages take from these
  traces (RQ4, RQ11, RQ13, the order of events, the node drains, and the fail-safe checks), each next to
  the value the paper states. With `data/k3s_twohost` it prints the same numbers for the two-machine
  cluster (RQ18); its "paper:" lines still give the kind values, so it marks those numbers as
  differing.

## Two machines (`multihost/`)
`multihost/` sets up a two-node k3s cluster on two machines, the evaluation host as server and a laptop
as agent, joined over Wi-Fi, and runs the traces above on it with the same manifests, image, and
scripts (RQ18). Its README is the runbook: why k3s, the layout, what the control-plane delay reaches
on that cluster, the setup and teardown steps, the firewall rules, and how the traces differ from the
kind ones. `run_multihost.sh` writes to `multihost/traces/SESSION/`; the paper's session is in
`data/k3s_twohost/`. Four things differ from the kind runs: `trace_conditions.sh` gets its observer and
its delay through settings (`multihost/patches/trace_conditions.sh.patch`, applied to a copy at run
time); the coordinator's liveness probe gets a timeout of 10 s instead of 1 s; `apply_app.sh` gives the
coordinator a preferred node affinity for the laptop and runs CoreDNS with two replicas; and before the
two runs with a drain, `run_multihost.sh` moves grace-0 to the evaluation host, so that the drain
empties that node while the coordinator runs on the laptop behind the delay.

## The submitted design (`legacy/`) and the latency experiments
`legacy/{rbac,app,operator}.yaml` deploy the submitted design (a Deployment whose template grace the
operator patches) on a one-node cluster `grace`. Its image `grace:dev` is built from version 1.0.0 of
the artifact (`grace-controller-artifact-v1.0.0.tar.gz`, in the same Zenodo record as this version),
not from this tree, whose coordinator expects a StatefulSet. `legacy/trace_legacy.sh`
traces it. `netem.sh` and `netem_jitter.sh` (RQ7, real inter-pod latency) and `faults.sh` (the
submitted version's fault checks) run on that cluster; `netem.sh` pauses the operator while it runs,
since the backlog it creates would otherwise start a rollout.

```bash
# grace-controller-artifact-v1.0.0.tar.gz is the version 1.0.0 file of the same Zenodo record
kind create cluster --name grace
mkdir -p /tmp/grace-v1 && tar -xzf grace-controller-artifact-v1.0.0.tar.gz -C /tmp/grace-v1
docker build -t grace:dev /tmp/grace-v1/code/
kind load docker-image grace:dev --name grace
kubectl apply -f code/k8s/legacy/rbac.yaml -f code/k8s/legacy/app.yaml -f code/k8s/legacy/operator.yaml
bash code/k8s/legacy/trace_legacy.sh
bash code/k8s/netem.sh
bash code/k8s/netem_jitter.sh
kind delete cluster --name grace
```

`../Dockerfile` builds one image for both roles (`GRACE_ROLE` selects the application or the
coordinator). The runtime stage uses `elixir:1.16-alpine` to match the builder's OpenSSL; a mismatch
once caused a CrashLoopBackOff in the crypto NIF.
