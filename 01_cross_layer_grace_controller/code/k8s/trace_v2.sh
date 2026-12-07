#!/usr/bin/env bash
# Event trace of the REVISED actuation (review comments 1, 2, 5, 7): a coordinator-driven rolling update
# of the StatefulSet. Each pod gets its own grace on its eviction; the recorder captures, for every pod,
# metadata.deletionGracePeriodSeconds next to spec.terminationGracePeriodSeconds, the EndpointSlice
# conditions, and the container exit; the pod logs carry the hook's HOOK/TERM lines (wall-clock ms) and
# the coordinator logs its COORD decide/evict/gone/ready lines. Live workers are counted cluster-wide
# before and after.
#
# Backlogs: BACKLOGS="b0 b1 b2" workers on grace-0, grace-1, grace-2 (throttled to RATE/s on every pod),
# created before the rollout starts. Default "50 150 300" (unequal: needs of 5/15/30 s). With
# BACKLOGS="0 0 1500" the first termination needs ~150 s > g_max (comment 5).
#
# Requires: kind cluster with code/k8s/{rbac,app,operator}.yaml applied (image grace:v2), all pods Ready.
#   OUT=data/trace_v2 BACKLOGS="50 150 300" bash code/k8s/trace_v2.sh
set -uo pipefail
export PATH="$HOME/.local/bin:$PATH"
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
K8S="$HERE/code/k8s"
OUT="${OUT:-$HERE/data/trace_v2}"
read -r -a BL <<< "${BACKLOGS:-50 150 300}"
RATE=${RATE:-10}
TIMEOUT_S=${TIMEOUT_S:-1200}
RESTART_COORD=${RESTART_COORD:-1}   # 1 = fresh coordinator (no rate history), as after a deploy
rm -rf "$OUT"; mkdir -p "$OUT"
rpc() { kubectl exec "$1" -- /app/bin/grace_convergence rpc "$2" 2>&1; }

count_live() { # live worker processes summed over every connected node, asked from pod $1
  rpc "$1" 'ns = [Node.self() | Node.list()]
cs = for n <- ns, do: (case :rpc.call(n, DynamicSupervisor, :count_children, [GraceConvergence.WorkerSup]) do %{active: a} -> a; _ -> 0 end)
IO.puts("LIVE total=#{Enum.sum(cs)} nodes=#{length(ns)} per=#{inspect(cs)}")' | grep '^LIVE' || echo "LIVE unavailable"
}

echo "== 0. baseline: $(date -Is)"
if [ "$RESTART_COORD" = 1 ]; then
  kubectl rollout restart deploy/grace-operator >/dev/null && kubectl rollout status deploy/grace-operator --timeout=120s
fi
for i in 0 1 2; do kubectl wait --for=condition=Ready pod/grace-$i --timeout=300s >/dev/null; done
sleep 10
kubectl get pods -l app=grace -o wide | tee "$OUT/pods_before.txt"
kubectl get sts grace -o jsonpath='{.status.currentRevision} {.status.updateRevision}{"\n"}' | tee "$OUT/sts_before.txt"

python3 "$K8S/k8s_recorder.py" "$OUT/k8s.ndjson" app=grace 0.5 &
REC=$!
kubectl logs -f --timestamps deploy/grace-operator > "$OUT/log_operator.txt" 2>&1 &
FOLLOW=($!)
for i in 0 1 2; do
  kubectl logs -f --timestamps "grace-$i" > "$OUT/log_grace-$i.before.txt" 2>&1 &
  FOLLOW+=($!)
done
sleep 2

echo "== 1. backlogs ${BL[*]} at $RATE/s ($(date -Is))"
for i in 0 1 2; do
  rpc "grace-$i" "Application.put_env(:grace_convergence, :handoff_rate_limit, $RATE)" >/dev/null
done
for i in 0 1 2; do
  b=${BL[$i]}
  if [ "$b" -gt 0 ]; then
    rpc "grace-$i" "GraceConvergence.Workers.start_many_local($b, \"g$i-$(date +%s)-\")
IO.puts(\"BACKLOG #{GraceConvergence.Workers.local_count()}\")" | grep BACKLOG | sed "s/^/  grace-$i /"
  fi
done
sleep 3
echo "before: $(count_live grace-0)" | tee "$OUT/count_before.txt"

echo "== 2. template change -> coordinator-driven rollout ($(date -Is))"
REV0=$(kubectl get sts grace -o jsonpath='{.status.updateRevision}')
date +%s.%N > "$OUT/t_rollout.txt"
kubectl patch sts grace --type merge -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"grace.io/rev\":\"$(date +%s)\"}}}}}" >/dev/null
# the StatefulSet controller computes the new revision asynchronously: wait until it shows
for _ in $(seq 1 60); do
  UPD=$(kubectl get sts grace -o jsonpath='{.status.updateRevision}')
  [ "$UPD" != "$REV0" ] && break
  sleep 0.5
done
echo "  revision $REV0 -> $UPD" | tee "$OUT/revisions.txt"
# new pods inherit the throttle only via env, so set it again on each replacement once it is Ready
deadline=$(( $(date +%s) + TIMEOUT_S ))
declare -A throttled=()
nthr=0
while [ "$(date +%s)" -lt "$deadline" ]; do
  for i in 0 1 2; do
    rev=$(kubectl get pod "grace-$i" -o jsonpath='{.metadata.labels.controller-revision-hash}' 2>/dev/null)
    ready=$(kubectl get pod "grace-$i" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
    if [ "$rev" = "$UPD" ] && [ "$ready" = "True" ] && [ -z "${throttled[$i]:-}" ]; then
      rpc "grace-$i" "Application.put_env(:grace_convergence, :handoff_rate_limit, $RATE)" >/dev/null && throttled[$i]=1 && nthr=$((nthr + 1))
      kubectl logs -f --timestamps "grace-$i" > "$OUT/log_grace-$i.after.txt" 2>&1 &
      FOLLOW+=($!)
      echo "  grace-$i replaced and Ready ($(date -Is))"
    fi
  done
  [ "$nthr" -eq 3 ] && break
  sleep 1
done
sleep 10

echo "== 3. final state ($(date -Is))"
echo "after: $(count_live grace-0)" | tee "$OUT/count_after.txt"
kubectl get pods -l app=grace -o wide | tee "$OUT/pods_after.txt"
touch "$OUT/k8s.ndjson.stop"; sleep 1
kill "$REC" "${FOLLOW[@]}" 2>/dev/null
wait 2>/dev/null
grep -h 'COORD event' "$OUT/log_operator.txt" | sed 's/^[^ ]* //' > "$OUT/coord_events.txt"
grep -h 'HOOK event\|TERM event' "$OUT"/log_grace-*.txt | sed 's/^[^ ]* //' > "$OUT/hook_events.txt"
python3 "$K8S/trace_analyze.py" "$OUT/k8s.ndjson" --t0 "$(cat "$OUT/t_rollout.txt")" | tee "$OUT/analysis.txt"
for i in 0 1 2; do rpc "grace-$i" 'GraceConvergence.Workers.stop_all(); Application.put_env(:grace_convergence, :handoff_rate_limit, nil)' >/dev/null; done
echo "== done: $OUT"
