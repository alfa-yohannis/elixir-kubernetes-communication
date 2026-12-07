#!/usr/bin/env bash
# Deploys the revised design on the two-machine cluster with the manifests used on kind
# (code/k8s/{rbac,app,operator}.yaml), raises the coordinator's liveness-probe timeout (lib.sh,
# PROBE_TIMEOUT_S; the only change to the manifests), gives the coordinator a preference for the laptop, runs
# CoreDNS with two replicas (kubeadm's number, so kind's), waits for every pod, and checks the cluster.
# Run on the laptop, no sudo, after step 8 of README.md:
#   bash apply_app.sh            # deploy, wait, check, record
#   bash apply_app.sh --check    # check and record only
# Checks: both nodes Ready; the three BEAM nodes connected across the machines (libcluster, Erlang
# distribution over VXLAN); the coordinator reaches /healthz of every application pod over the pod network.
# Record: traces/cluster_<date>.txt with versions, nodes, placement, image ids, clock offset and ping.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
need_nonroot
use_cluster
K8S="$ROOT/code/k8s"

if [ "${1:-}" != --check ]; then
  kubectl wait --for=condition=Ready "node/$SERVER_NODE" "node/$AGENT_NODE" --timeout=180s
  kubectl -n kube-system scale deploy/coredns --replicas=2
  kubectl apply -f "$K8S/rbac.yaml" -f "$K8S/app.yaml" -f "$K8S/operator.yaml"
  ensure_coordinator_probe_timeout
  ensure_coordinator_preference
  for i in 0 1 2; do
    until kubectl get pod "grace-$i" > /dev/null 2>&1; do sleep 2; done
    kubectl wait --for=condition=Ready "pod/grace-$i" --timeout=600s
  done
  kubectl rollout status deploy/grace-operator --timeout=300s
  kubectl -n kube-system rollout status deploy/coredns --timeout=300s
fi

fail=0
echo "== nodes and pods"
kubectl get nodes -o wide
kubectl get pods -A -o wide
[ "$(kubectl get nodes --no-headers | awk '$2 == "Ready"' | wc -l)" -eq 2 ] || { echo "FAIL: not both nodes Ready"; fail=1; }

echo "== BEAM cluster (expect 3 nodes)"
n=0
for _ in $(seq 1 30); do
  n=$(kubectl exec grace-0 -- /app/bin/grace_convergence rpc 'IO.puts("BEAM_NODES #{length([Node.self() | Node.list()])}")' \
        < /dev/null 2> /dev/null | grep -o 'BEAM_NODES [0-9]*' | cut -d' ' -f2 || true)
  [ "${n:-0}" -eq 3 ] && break
  sleep 2
done
echo "BEAM nodes connected: ${n:-0}"
[ "${n:-0}" -eq 3 ] || fail=1

echo "== coordinator -> application pods over the pod network"
op=$(kubectl get pods -l app=grace-operator -o jsonpath='{.items[0].metadata.name}')
echo "coordinator $op on $(kubectl get pod "$op" -o jsonpath='{.spec.nodeName}')"
while read -r name ip node; do
  [ -n "$name" ] || continue
  if kubectl exec "$op" -- wget -q -T 3 -O /dev/null "http://$ip:4000/healthz" < /dev/null; then
    echo "  ok    $name $ip on $node"
  else
    echo "  FAIL  $name $ip on $node"; fail=1
  fi
done <<< "$(kubectl get pods -l app=grace -o jsonpath='{range .items[*]}{.metadata.name} {.status.podIP} {.spec.nodeName}{"\n"}{end}')"

mkdir -p "$MH/traces"
REC="$MH/traces/cluster_$(date +%Y%m%d_%H%M%S).txt"
{
  echo "date: $(date -Is)"
  echo "repository: $(git -C "$ROOT" rev-parse --short HEAD 2> /dev/null), files changed or new under code/: $(git -C "$ROOT" status --short code 2> /dev/null | wc -l)"
  kubectl version
  echo "coordinator liveness probe timeout: $(kubectl get deploy grace-operator -o jsonpath='{.spec.template.spec.containers[0].livenessProbe.timeoutSeconds}') s"
  kubectl get nodes -o wide
  kubectl get pods -A -o wide
  echo "image ids:"
  kubectl get pods -l 'app in (grace,grace-operator)' \
    -o jsonpath='{range .items[*]}{.metadata.name} {.spec.nodeName} {.status.containerStatuses[0].imageID}{"\n"}{end}'
  clock_offset
  ping -c 10 -q "$SERVER_IP" | tail -2
  echo "checks: $([ "$fail" -eq 0 ] && echo passed || echo FAILED)"
} > "$REC" 2>&1
echo "record: $REC"
[ "$fail" -eq 0 ] && echo "cluster checks passed" || { echo "cluster checks FAILED"; exit 1; }
