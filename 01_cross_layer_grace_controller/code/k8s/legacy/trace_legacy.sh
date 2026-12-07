#!/usr/bin/env bash
# Event trace of the ORIGINAL (legacy) actuation, in response to review comment 2: when the coordinator
# patches the Deployment's pod-template terminationGracePeriodSeconds, which value governs the pods that
# are actually terminated? Runs the unmodified v1 artifact (Deployment + template-patching operator).
#
# Procedure: 3 idle replicas (template grace = the operator's idle value), then a throttled backlog of
# B workers per pod (handoff rate RATE/s, so each pod needs ~B/RATE s to drain). The operator sees the
# backlog and patches the template; the Deployment controller starts a rollout. The recorder captures,
# for every pod, metadata.deletionGracePeriodSeconds (the grace the API server actually applied) next to
# spec.terminationGracePeriodSeconds, and we count live workers cluster-wide before and after.
#
# Requires: kind cluster "grace" with code/k8s/legacy/{rbac,app,operator}.yaml applied (image grace:dev built
# from the v1.0.0 artifact); kubectl, python3.
# Writes data/trace_legacy/*. Run from anywhere:  bash code/k8s/legacy/trace_legacy.sh
set -uo pipefail
export PATH="$HOME/.local/bin:$PATH"
HERE="$(cd "$(dirname "$0")/../../.." && pwd)"
K8S="$HERE/code/k8s"  # shared tools (k8s_recorder.py)
OUT="$HERE/data/trace_legacy"
B=${B:-200}
RATE=${RATE:-10}
OBSERVE_S=${OBSERVE_S:-420}
rm -rf "$OUT"; mkdir -p "$OUT"
rpc() { kubectl exec "$1" -- /app/bin/grace_convergence rpc "$2" 2>&1; }

count_live() { # live worker processes summed over every connected node, asked from pod $1
  rpc "$1" 'ns = [Node.self() | Node.list()]
cs = for n <- ns, do: (case :rpc.call(n, DynamicSupervisor, :count_children, [GraceConvergence.WorkerSup]) do %{active: a} -> a; _ -> 0 end)
IO.puts("LIVE total=#{Enum.sum(cs)} nodes=#{length(ns)} per=#{inspect(cs)}")' | grep '^LIVE' || echo "LIVE unavailable"
}

echo "== 0. baseline: $(date -Is)"
kubectl scale deploy/grace-operator --replicas=1 >/dev/null
kubectl scale deploy/grace --replicas=3 >/dev/null
kubectl rollout status deploy/grace --timeout=300s
sleep 20
kubectl get rs -l app=grace -o custom-columns='RS:.metadata.name,REVISION:.metadata.annotations.deployment\.kubernetes\.io/revision,TEMPLATE_GRACE:.spec.template.spec.terminationGracePeriodSeconds,REPLICAS:.spec.replicas,CREATED:.metadata.creationTimestamp' | tee "$OUT/rs_before.txt"
kubectl get pods -l app=grace -o custom-columns='POD:.metadata.name,SPEC_GRACE:.spec.terminationGracePeriodSeconds,IP:.status.podIP' | tee "$OUT/pods_before.txt"

python3 "$K8S/k8s_recorder.py" "$OUT/k8s.ndjson" app=grace 0.5 &
REC=$!
kubectl logs -f --timestamps deploy/grace-operator > "$OUT/log_operator.txt" 2>&1 &
FOLLOW=($!)
PODS=($(kubectl get pods -l app=grace --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}'))
for p in "${PODS[@]}"; do
  kubectl logs -f --timestamps "$p" > "$OUT/log_$p.txt" 2>&1 &
  FOLLOW+=($!)
done
sleep 3

echo "== 1. create a throttled backlog: B=$B per pod at $RATE/s ($(date -Is))"
for p in "${PODS[@]}"; do
  rpc "$p" "Application.put_env(:grace_convergence, :handoff_rate_limit, $RATE)
GraceConvergence.Workers.start_many_local($B, \"L#{System.unique_integer([:positive])}_\")
IO.puts(\"BACKLOG #{GraceConvergence.Workers.local_count()} \")" | grep BACKLOG | sed "s/^/  $p /"
done
date +%s.%N > "$OUT/t_backlog.txt"
echo "before: $(count_live "${PODS[0]}")" | tee "$OUT/count_before.txt"

echo "== 2. observe the operator patch and the rollout it triggers (${OBSERVE_S}s)"
sleep "$OBSERVE_S"
kubectl rollout status deploy/grace --timeout=300s
sleep 10

echo "== 3. final state ($(date -Is))"
NOW=($(kubectl get pods -l app=grace --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}'))
echo "after: $(count_live "${NOW[0]}")" | tee "$OUT/count_after.txt"
kubectl get rs -l app=grace -o custom-columns='RS:.metadata.name,REVISION:.metadata.annotations.deployment\.kubernetes\.io/revision,TEMPLATE_GRACE:.spec.template.spec.terminationGracePeriodSeconds,REPLICAS:.spec.replicas,CREATED:.metadata.creationTimestamp' | tee "$OUT/rs_after.txt"

touch "$OUT/k8s.ndjson.stop"; sleep 1
kill "$REC" "${FOLLOW[@]}" 2>/dev/null
wait 2>/dev/null
# clean the backlog so the next experiment starts from zero
for p in "${NOW[@]}"; do rpc "$p" 'GraceConvergence.Workers.stop_all(); Application.put_env(:grace_convergence, :handoff_rate_limit, nil)' >/dev/null; done
echo "== done: $OUT"
