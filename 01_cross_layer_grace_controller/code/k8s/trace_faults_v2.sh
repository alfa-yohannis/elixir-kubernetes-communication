#!/usr/bin/env bash
# Fail-safe checks of the REVISED coordinator (the revision's fault table):
#   F1  coordinator killed mid-rollout. Every pod holds a throttled backlog of B workers (B/RATE s of
#       handoff). A template change starts a coordinator-driven rollout; as soon as the first eviction is
#       in flight, the coordinator pod is deleted. Expected: the new coordinator waits for the in-flight
#       termination, evicts each remaining outdated pod exactly once, its first decision has no rate
#       history (g = g_max), and no worker is lost.
#   F2  eviction permission revoked. The pods/eviction rule is removed from the coordinator's Role and a
#       rollout is started. Expected: every eviction attempt fails and is logged, no pod is terminated,
#       the coordinator does not restart; once the rule is restored the rollout completes.
# (An unreadable probe is covered by the unit tests of Operator.decide/2: it yields g = g_max.)
#
# Requires the cluster of trace_v2.sh (code/k8s/{rbac,app,operator}.yaml applied, all pods Ready).
#   OUT=data/trace_faults_v2 bash code/k8s/trace_faults_v2.sh
set -uo pipefail
export PATH="$HOME/.local/bin:$PATH"
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
K8S="$HERE/code/k8s"
OUT="${OUT:-$HERE/data/trace_faults_v2}"
B=${B:-150}
RATE=${RATE:-10}
REVOKE_S=${REVOKE_S:-30}
rm -rf "$OUT"; mkdir -p "$OUT"
rpc() { kubectl exec "$1" -- /app/bin/grace_convergence rpc "$2" 2>&1; }
count_live() {
  rpc "$1" 'ns = [Node.self() | Node.list()]
cs = for n <- ns, do: (case :rpc.call(n, DynamicSupervisor, :count_children, [GraceConvergence.WorkerSup]) do %{active: a} -> a; _ -> 0 end)
IO.puts("LIVE total=#{Enum.sum(cs)} nodes=#{length(ns)} per=#{inspect(cs)}")' | grep '^LIVE' || echo "LIVE unavailable"
}
wait_ready() { for i in 0 1 2; do kubectl wait --for=condition=Ready "pod/grace-$i" --timeout=600s >/dev/null; done; }
restarts() { kubectl get pods -l app=grace-operator -o jsonpath='{range .items[*]}{.metadata.name}={.status.containerStatuses[0].restartCount} {end}'; }
load() { # throttle every pod to RATE/s and give each a backlog of B workers
  for i in 0 1 2; do rpc "grace-$i" "Application.put_env(:grace_convergence, :handoff_rate_limit, $RATE)" >/dev/null; done
  for i in 0 1 2; do rpc "grace-$i" "GraceConvergence.Workers.start_many_local($B, \"$1-$i-$(date +%s)-\")" >/dev/null; done
  sleep 3
}
start_rollout() {
  kubectl patch sts grace --type merge \
    -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"grace.io/rev\":\"$(date +%s)\"}}}}}" >/dev/null
}
wait_rollout() { # every pod at updateRevision and Ready
  local upd deadline n
  upd=$(kubectl get sts grace -o jsonpath='{.status.updateRevision}')
  deadline=$(( $(date +%s) + ${1:-900} ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    n=0
    for i in 0 1 2; do
      rev=$(kubectl get pod "grace-$i" -o jsonpath='{.metadata.labels.controller-revision-hash}' 2>/dev/null)
      ready=$(kubectl get pod "grace-$i" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
      [ "$rev" = "$upd" ] && [ "$ready" = True ] && n=$((n + 1))
    done
    [ "$n" -eq 3 ] && return 0
    sleep 1
  done
  return 1
}

wait_ready; sleep 5
python3 "$K8S/k8s_recorder.py" "$OUT/k8s.ndjson" app=grace 0.5 &
REC=$!
date +%s.%N > "$OUT/t0.txt"

# ---- F1 ------------------------------------------------------------------------------------------
echo "== F1 coordinator killed mid-rollout ($(date -Is))" | tee -a "$OUT/phases.txt"
OLD=$(kubectl get pods -l app=grace-operator -o jsonpath='{.items[0].metadata.name}')
kubectl logs -f --timestamps "$OLD" > "$OUT/F1_log_operator_old.txt" 2>&1 &
FOLLOW=($!)
load F1
echo "F1 before: $(count_live grace-0)" | tee -a "$OUT/counts.txt"
start_rollout
for _ in $(seq 1 240); do
  n=$(kubectl get pods -l app=grace -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"\n"}{end}' | grep -c .)
  [ "$n" -gt 0 ] && break
  sleep 0.5
done
date +%s.%N > "$OUT/F1_t_kill.txt"
echo "F1 first eviction in flight; deleting coordinator pod $OLD ($(date -Is))" | tee -a "$OUT/phases.txt"
kubectl delete pod "$OLD" --wait=false
for _ in $(seq 1 120); do
  NEW=$(kubectl get pods -l app=grace-operator -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.phase}{"\n"}{end}' \
        | awk -v old="$OLD" '$1 != old && $2 == "Running" {print $1}' | head -1)
  [ -n "$NEW" ] && break
  sleep 1
done
echo "F1 new coordinator: $NEW" | tee -a "$OUT/phases.txt"
kubectl logs -f --timestamps "$NEW" > "$OUT/F1_log_operator_new.txt" 2>&1 &
FOLLOW+=($!)
wait_rollout 900 || echo "F1 rollout did not complete" | tee -a "$OUT/phases.txt"
sleep 8
echo "F1 after: $(count_live grace-0)" | tee -a "$OUT/counts.txt"
for i in 0 1 2; do rpc "grace-$i" 'GraceConvergence.Workers.stop_all()' >/dev/null; done
sleep 3

# ---- F2 ------------------------------------------------------------------------------------------
echo "== F2 eviction permission revoked ($(date -Is))" | tee -a "$OUT/phases.txt"
kubectl logs -f --timestamps deploy/grace-operator > "$OUT/F2_log_operator.txt" 2>&1 &
FOLLOW+=($!)
load F2
echo "F2 before: $(count_live grace-0)" | tee -a "$OUT/counts.txt"
echo "F2 restarts before: $(restarts)" | tee -a "$OUT/counts.txt"
kubectl get role grace-operator -o json > "$OUT/F2_role_before.json"
idx=$(python3 -c "import json,sys; r=json.load(open('$OUT/F2_role_before.json'))['rules']; print([i for i,x in enumerate(r) if 'pods/eviction' in x.get('resources',[])][0])")
kubectl patch role grace-operator --type json -p "[{\"op\":\"remove\",\"path\":\"/rules/$idx\"}]"
date +%s.%N > "$OUT/F2_t_revoke.txt"
start_rollout
sleep "$REVOKE_S"
kubectl get pods -l app=grace -o wide | tee "$OUT/F2_pods_during.txt"
echo "F2 deleting during revoke: $(kubectl get pods -l app=grace -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"\n"}{end}' | grep -c .)" | tee -a "$OUT/counts.txt"
echo "F2 restarts during: $(restarts)" | tee -a "$OUT/counts.txt"
kubectl apply -f "$K8S/rbac.yaml" >/dev/null
date +%s.%N > "$OUT/F2_t_restore.txt"
echo "F2 eviction permission restored ($(date -Is))" | tee -a "$OUT/phases.txt"
wait_rollout 900 || echo "F2 rollout did not complete" | tee -a "$OUT/phases.txt"
sleep 8
echo "F2 after: $(count_live grace-0)" | tee -a "$OUT/counts.txt"
echo "F2 restarts after: $(restarts)" | tee -a "$OUT/counts.txt"

touch "$OUT/k8s.ndjson.stop"; sleep 1
kill "$REC" "${FOLLOW[@]}" 2>/dev/null
wait 2>/dev/null
for f in "$OUT"/F*_log_operator*.txt; do
  grep -h 'COORD event' "$f" | sed 's/^[^ ]* //' > "${f%.txt}.coord.txt"
done
python3 "$K8S/trace_analyze.py" "$OUT/k8s.ndjson" --t0 "$(cat "$OUT/t0.txt")" | tee "$OUT/analysis.txt"
for i in 0 1 2; do rpc "grace-$i" 'GraceConvergence.Workers.stop_all(); Application.put_env(:grace_convergence, :handoff_rate_limit, nil)' >/dev/null; done
echo "== done: $OUT"
