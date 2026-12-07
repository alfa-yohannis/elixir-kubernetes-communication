#!/usr/bin/env bash
# Three-node kind cluster for the revised design (traces of RQ11 and RQ13, fail-safe checks, RQ4
# overhead): builds the image, creates the cluster "grace2" from kind-3node.yaml, loads the image, and
# applies the manifests (StatefulSet with OnDelete, eviction-based coordinator, RBAC, PDB).
# Each kind node takes about 40 to 50 inotify instances. With fs.inotify.max_user_instances=128 a second
# kind cluster on the same host may fail to start ("inotify_init: too many open files"): stop the other
# cluster first, or raise the limit.
#   bash code/k8s/setup_v2.sh
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"
cd "$(dirname "$0")/.."
docker build -t grace:v2 .
kind create cluster --name grace2 --config k8s/kind-3node.yaml
kind load docker-image grace:v2 --name grace2
kubectl config use-context kind-grace2
kubectl apply -f k8s/rbac.yaml -f k8s/app.yaml -f k8s/operator.yaml
for i in 0 1 2; do
  until kubectl get pod "grace-$i" >/dev/null 2>&1; do sleep 2; done
  kubectl wait --for=condition=Ready "pod/grace-$i" --timeout=600s
done
kubectl rollout status deploy/grace-operator --timeout=300s
kubectl get pods -o wide
