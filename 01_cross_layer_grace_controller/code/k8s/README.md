# k8s/ — the Kubernetes deployment

The controller's actual Kubernetes integration. (The core grace/handoff/probe logic was first
validated on a pure BEAM cluster **without** Kubernetes — that is the cheap way to test it. These
manifests put the controller on a real cluster; running them requires a local cluster.)

## Contents of this directory
- `rbac.yaml` — ServiceAccount + Role: the app lists pods/endpoints (libcluster discovery);
  the operator reads pods and **patches the app Deployment's `terminationGracePeriodSeconds`**.
- `app.yaml` — a headless `Service` (BEAM distribution discovery), the stateful `Deployment`
  (readiness/liveness on `/healthz`; an adaptive `preStop` hook that `POST`s to `/drain` so
  termination is **blocked until the handoff completes**), a distribution-cookie `Secret`, and a
  `PodDisruptionBudget`.
- `operator.yaml` — the cross-layer coordinator `Deployment` (same image, `GRACE_ROLE=operator`;
  `GraceConvergence.Operator` reads each pod's `/probe`, computes the grace via
  `Grace.compute/2`, and patches the Deployment). The operator is just a plain GenServer that
  shells out to `kubectl` (System.cmd) — **not** Bonny.
- `netem.sh` — **the real-network-latency experiment.** Injects `tc netem` delay on the survivor
  pod's egress (nsenter into the pod netns from the kind node) and measures, via the release's
  `rpc`, the inter-pod RTT, the achievable handoff rate ρ≈1/RTT, and the resulting grace →
  `../../data/results_netem.csv`.
  **Pause the operator first** (otherwise the backlog the experiment creates triggers a rolling
  update that kills the leaving node).
- `faults.sh` — **fail-safe validation.** Injects three faults (operator crash, unusable probe,
  revoked RBAC patch permission) and shows the conservative response (recovery / g_max fallback /
  no crash).
- `../Dockerfile` — one image for both roles (`GRACE_ROLE` switches between app and operator; the
  runtime is `elixir:1.16-alpine` to match the builder's OpenSSL — a mismatch once caused a
  CrashLoopBackOff in the crypto NIF).

## How the cross-layer loop maps to the paper
- **Convergence probe** → `/probe` on each app pod (`GraceConvergence.Probe`).
- **Adaptive termination hook** → `preStop` → `POST /drain` → `GraceConvergence.Shutdown` (blocked
  until `GraceConvergence.Handoff` empties the backlog, bounded by `g_max`).
- **Coordinator** → `GraceConvergence.Operator` patches `terminationGracePeriodSeconds`.
- **Membership layer** → the libcluster Kubernetes strategy (`config/prod.exs`) via the headless
  service.

## Running it — needs `kind` + `kubectl` on the PATH and `docker`
```bash
kind create cluster --name grace
docker build -t grace:dev code/             # build the image
kind load docker-image grace:dev --name grace
kubectl apply -f code/k8s/rbac.yaml -f code/k8s/app.yaml -f code/k8s/operator.yaml
kubectl rollout status deploy/grace
kubectl logs deploy/grace-operator          # "operator: pods=N grace=Ms"
bash code/k8s/netem.sh                       # real latency -> rate/grace
bash code/k8s/faults.sh                       # fail-safe validation (table in the paper)
kind delete cluster --name grace             # tear down
```

> Status: **this deployment ran on a `kind` cluster.** A 3-replica Deployment formed a BEAM
> cluster via the libcluster Kubernetes strategy, and the operator patched the Deployment's
> `terminationGracePeriodSeconds` from 6 s (idle) to 26 s once ~190 stateful processes/pod had
> accumulated at a handoff rate of 10/s — the cross-layer loop confirmed on a real orchestrator.
> The quantitative loss/efficiency numbers in the paper come from the controlled BEAM-cluster
> experiments; this deployment validates the manifests and the operator's control loop. The
> cluster was also scaled to **6 replicas** (the operator handled all six probes), and both the
> **real-latency** experiment (`netem.sh`) and the **fail-safe** injection (`faults.sh`) ran on
> it. Tear down with `kind delete cluster --name grace`.
