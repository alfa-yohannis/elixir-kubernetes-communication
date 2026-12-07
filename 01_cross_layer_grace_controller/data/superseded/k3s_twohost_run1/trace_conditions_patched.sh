#!/usr/bin/env bash
# A coordinated rollout under conditions of a production cluster (review comment 9), on the three-node
# kind cluster (one control-plane node and two workers; three application pods; PDB maxUnavailable 1).
# Each condition is optional:
#   DELAY_MS=300    control-plane delay: netem on the control-plane node's eth0 delays every packet the
#                   API server sends to the kubelets, to the coordinator and to kubectl by DELAY_MS.
#                   etcd, the scheduler and the controller manager reach the API server over localhost,
#                   and handoffs go from worker to worker, so neither is delayed.
#   RATE_AFTER=5    rate change: once the coordinator has evicted its first pod, the pods it has not
#                   evicted yet hand off at RATE_AFTER/s instead of RATE/s, so the next grace comes from
#                   a rate measured before the change.
#   DRAIN_DURING=1  simultaneous disruption: once the coordinator has evicted its second pod, a plain
#                   `kubectl drain` starts on the node of grace-0, the pod the coordinator would evict
#                   last. The drain's evictions carry no grace of their own (a pod gets the template's
#                   g_max) and need the same disruption budget as the coordinator's. The coordinator is
#                   kept off that node (node affinity), so the drain competes with it instead of
#                   evicting it; a coordinator restart is covered by trace_faults_v2.sh.
# Every run restarts the coordinator, so the first pod gets g_max. The recorder and the trace driver's
# polling run kubectl inside the control-plane node, so they see the API server without the delay; the
# coordinator, the kubelets, the drain and `kubectl exec` do get it. Live workers are counted before and
# after, and the latency of one kubectl call from this host is sampled without and with the delay.
#   OUT=data/trace_cond_combined DELAY_MS=300 RATE_AFTER=5 DRAIN_DURING=1 bash code/k8s/trace_conditions.sh
# On a cluster that is not kind, three settings replace the `docker exec` into the control-plane node
# (revision/multihost_k8s/ sets them for the two-machine k3s cluster); unset, the script does as above:
#   OBSERVER_KUBECTL="kubectl --kubeconfig FILE"   a kubectl whose path to the API server is not delayed
#   NETEM_ON="CMD" NETEM_OFF="CMD" NETEM_SHOW="CMD"  apply (CMD DELAY_MS), remove and print the delay
set -uo pipefail
export PATH="$HOME/.local/bin:$PATH"
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
K8S="$HERE/code/k8s"
OUT="${OUT:-$HERE/data/trace_cond}"
read -r -a BL <<< "${BACKLOGS:-150 150 150}"
RATE=${RATE:-10}
RATE_AFTER=${RATE_AFTER:-}
DELAY_MS=${DELAY_MS:-0}
DRAIN_DURING=${DRAIN_DURING:-0}
TIMEOUT_S=${TIMEOUT_S:-1500}
CP=${CP:-grace2-control-plane}
rm -rf "$OUT"; mkdir -p "$OUT"

rpc() { kubectl exec "$1" -- /app/bin/grace_convergence rpc "$2" < /dev/null 2>&1; }
count_live() { # live worker processes summed over every connected node, asked from pod $1
  rpc "$1" 'ns = [Node.self() | Node.list()]
cs = for n <- ns, do: (case :rpc.call(n, DynamicSupervisor, :count_children, [GraceConvergence.WorkerSup]) do %{active: a} -> a; _ -> 0 end)
IO.puts("LIVE total=#{Enum.sum(cs)} nodes=#{length(ns)} per=#{inspect(cs)}")' | grep '^LIVE' || echo "LIVE unavailable"
}
# kubectl inside the control-plane node reaches the API server over localhost, past the netem delay
if [ -n "${OBSERVER_KUBECTL:-}" ]; then
  read -r -a KQ <<< "$OBSERVER_KUBECTL"
else
  KQ=(docker exec "$CP" kubectl --kubeconfig /etc/kubernetes/admin.conf)
fi
"${KQ[@]}" get --raw /readyz > /dev/null 2>&1 || KQ=(kubectl)
kq() { "${KQ[@]}" "$@"; }
pods_state() { # name|uid|revision|ready|deletionTimestamp|node, one line per application pod
  kq get pods -l app=grace -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.uid}|{.metadata.labels.controller-revision-hash}|{.status.conditions[?(@.type=="Ready")].status}|{.metadata.deletionTimestamp}|{.spec.nodeName}{"\n"}{end}' 2> /dev/null
}
kubectl_ms() { # median of 7 calls of `kubectl get --raw /readyz` from this host, in ms
  local xs=() s
  for _ in 1 2 3 4 5 6 7; do
    s=$(date +%s%N); kubectl get --raw /readyz > /dev/null 2>&1; xs+=($(( ($(date +%s%N) - s) / 1000000 )))
  done
  printf '%s\n' "${xs[@]}" | sort -n | sed -n 4p
}
run_hook() { local c; read -r -a c <<< "$1"; shift; "${c[@]}" "$@"; } # runs NETEM_ON/NETEM_OFF/NETEM_SHOW
netem_on() {
  if [ -n "${NETEM_ON:-}" ]; then run_hook "$NETEM_ON" "$1"
  else docker exec "$CP" tc qdisc replace dev eth0 root netem delay "${1}ms"; fi
}
netem_off() {
  if [ -n "${NETEM_OFF:-}" ]; then run_hook "$NETEM_OFF" 2> /dev/null || true
  else docker exec "$CP" tc qdisc del dev eth0 root 2> /dev/null || true; fi
}
netem_show() {
  if [ -n "${NETEM_SHOW:-}" ]; then run_hook "$NETEM_SHOW"
  else docker exec "$CP" tc qdisc show dev eth0; fi
}
DRAINED=""
AFFINITY=0
cleanup() {
  netem_off
  [ -n "$DRAINED" ] && kubectl uncordon "$DRAINED" > /dev/null 2>&1
  [ "$AFFINITY" = 1 ] && kubectl patch deploy grace-operator --type json \
    -p '[{"op":"remove","path":"/spec/template/spec/affinity"}]' > /dev/null 2>&1
  touch "$OUT/k8s.ndjson.stop"
}
trap cleanup EXIT
netem_off
echo "conditions: delay_ms=$DELAY_MS rate=$RATE rate_after=${RATE_AFTER:-none} drain_during=$DRAIN_DURING" \
     "backlogs=${BL[*]} observer=$(IFS=,; echo "${KQ[*]}")" | tee "$OUT/conditions.txt"

echo "== 0. fresh coordinator, pods Ready ($(date -Is))"
if [ "$DRAIN_DURING" = 1 ]; then
  # Keep the coordinator off grace-0's node, the node the drain will empty, with node affinity. Pod
  # anti-affinity to grace-0 would also keep grace-0's replacement off the coordinator's node, and with
  # the drained node cordoned the replacement could then not be scheduled anywhere.
  N0=$(kubectl get pod grace-0 -o jsonpath='{.spec.nodeName}')
  kubectl patch deploy grace-operator --type merge -p "{\"spec\":{\"template\":{\"spec\":{\"affinity\":{\"nodeAffinity\":{\"requiredDuringSchedulingIgnoredDuringExecution\":{\"nodeSelectorTerms\":[{\"matchExpressions\":[{\"key\":\"kubernetes.io/hostname\",\"operator\":\"NotIn\",\"values\":[\"$N0\"]}]}]}}}}}}}" > /dev/null \
    && AFFINITY=1
fi
kubectl rollout restart deploy/grace-operator > /dev/null && kubectl rollout status deploy/grace-operator --timeout=180s
for _ in $(seq 1 120); do # until the old coordinator is gone, so that only the fresh one's log is followed
  [ "$(kubectl get pods -l app=grace-operator --no-headers 2> /dev/null | wc -l)" -eq 1 ] && break
  sleep 1
done
for i in 0 1 2; do kubectl wait --for=condition=Ready pod/grace-$i --timeout=300s > /dev/null; done
sleep 10
kubectl get pods -o wide | tee "$OUT/pods_before.txt"
kubectl get pods -n kube-system -o wide > "$OUT/pods_kube-system.txt" 2>&1

RECORDER_KUBECTL="${KQ[*]}" python3 "$K8S/k8s_recorder.py" "$OUT/k8s.ndjson" app=grace 0.5 &
REC=$!
follow_all() { # the log of every application and coordinator pod that appears during the trace
  # A pod is followed once its container has started: while the container is still being created,
  # `kubectl logs -f` fails at once and the pod would never be followed again.
  declare -A seen=()
  while [ ! -e "$OUT/k8s.ndjson.stop" ]; do
    for e in $(kubectl get pods -l 'app in (grace,grace-operator)' \
                 -o jsonpath='{range .items[*]}{.metadata.name}/{.metadata.uid}/{.status.containerStatuses[0].started}{" "}{end}' 2> /dev/null); do
      p=${e%/*}
      if [ "${e##*/}" = true ] && [ -z "${seen[$p]:-}" ]; then
        seen[$p]=1
        kubectl logs -f --timestamps "${p%%/*}" > "$OUT/log_${p%%/*}_${p##*/}.txt" 2>&1 &
      fi
    done
    sleep 1
  done
  kill $(jobs -p) 2> /dev/null
}
follow_all &
FOLLOW=$!
sleep 3

echo "== 1. backlogs ${BL[*]} at $RATE/s ($(date -Is))"
for i in 0 1 2; do rpc "grace-$i" "Application.put_env(:grace_convergence, :handoff_rate_limit, $RATE)" > /dev/null; done
for i in 0 1 2; do
  rpc "grace-$i" "GraceConvergence.Workers.start_many_local(${BL[$i]}, \"c$i-$(date +%s)-\")
IO.puts(\"BACKLOG #{GraceConvergence.Workers.local_count()}\")" | grep BACKLOG | sed "s/^/  grace-$i /"
done
sleep 3
echo "before: $(count_live grace-0)" | tee "$OUT/count_before.txt"

OP=$(kq get pods -l app=grace-operator -o jsonpath='{.items[0].metadata.name}')
pass_ms() { # median wall time of 5 coordinator passes (Operator.step/1); no pod is outdated yet, so none decides
  kubectl exec "$OP" -- /app/bin/grace_convergence rpc "ts = for _ <- 1..5, do: elem(:timer.tc(fn -> GraceConvergence.Operator.step(%{inflight: nil, history: nil}) end), 0) / 1000
IO.puts(\"PASS_MS median=#{Float.round(Enum.at(Enum.sort(ts), 2), 1)}\")" < /dev/null 2>&1 | grep -o 'median=[0-9.]*' | cut -d= -f2
}
echo "kubectl_ms_without_delay=$(kubectl_ms)" | tee "$OUT/api_latency.txt"
echo "coordinator_pass_ms_without_delay=$(pass_ms)" | tee -a "$OUT/api_latency.txt"
if [ "$DELAY_MS" -gt 0 ]; then
  netem_on "$DELAY_MS" || { echo "netem failed"; exit 1; }
  sleep 2
  echo "kubectl_ms_with_delay=$(kubectl_ms)" | tee -a "$OUT/api_latency.txt"
  echo "coordinator_pass_ms_with_delay=$(pass_ms)" | tee -a "$OUT/api_latency.txt"
fi
netem_show >> "$OUT/api_latency.txt" 2>&1

echo "== 2. template change -> coordinator-driven rollout ($(date -Is))"
REV0=$(kq get sts grace -o jsonpath='{.status.updateRevision}')
date +%s.%N > "$OUT/t_rollout.txt"
kq patch sts grace --type merge -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"grace.io/rev\":\"$(date +%s)\"}}}}}" > /dev/null
for _ in $(seq 1 120); do
  UPD=$(kq get sts grace -o jsonpath='{.status.updateRevision}')
  [ "$UPD" != "$REV0" ] && break
  sleep 0.5
done
echo "  revision $REV0 -> $UPD" | tee "$OUT/revisions.txt"

cur_rate=$RATE
rate_changed=0
DRAIN_PID=""
declare -A started_old=() rate_set=()
deadline=$(( $(date +%s) + TIMEOUT_S ))
finished=0
while [ "$(date +%s)" -lt "$deadline" ]; do
  st=$(pods_state)
  # old-revision pods whose termination has started (by the coordinator, or later by the drain)
  while IFS='|' read -r name uid rev ready del node; do
    [ -n "$name" ] && [ "$rev" = "$REV0" ] && [ -n "$del" ] && started_old[$uid]=1
  done <<< "$st"
  ne=${#started_old[@]}
  if [ -n "$RATE_AFTER" ] && [ "$rate_changed" = 0 ] && [ "$ne" -ge 1 ]; then
    t=$(date +%s.%N); on=""
    while IFS='|' read -r name uid rev ready del node; do
      if [ -n "$name" ] && [ "$rev" = "$REV0" ] && [ -z "$del" ]; then
        rpc "$name" "Application.put_env(:grace_convergence, :handoff_rate_limit, $RATE_AFTER)" > /dev/null && on+=" $name"
      fi
    done <<< "$st"
    cur_rate=$RATE_AFTER; rate_changed=1
    echo "rate $RATE -> $RATE_AFTER from $t on:$on" | tee "$OUT/rate_change.txt"
  fi
  if [ "$DRAIN_DURING" = 1 ] && [ -z "$DRAINED" ] && [ "$ne" -ge 2 ]; then
    DRAINED=$(grep '^grace-0|' <<< "$st" | cut -d'|' -f6)
    echo "drain of $DRAINED (node of grace-0) from $(date +%s.%N)" | tee "$OUT/drain_start.txt"
    ( kubectl drain "$DRAINED" --ignore-daemonsets --delete-emptydir-data --timeout=900s > "$OUT/drain.txt" 2>&1
      echo "exit=$? t_end=$(date +%s.%N)" > "$OUT/drain_end.txt" ) &
    DRAIN_PID=$!
  fi
  # replacements: set the handoff rate in effect (new pods start without one)
  while IFS='|' read -r name uid rev ready del node; do
    if [ -n "$name" ] && [ "$rev" = "$UPD" ] && [ "$ready" = "True" ] && [ -z "$del" ] && [ -z "${rate_set[$uid]:-}" ]; then
      rpc "$name" "Application.put_env(:grace_convergence, :handoff_rate_limit, $cur_rate)" > /dev/null \
        && rate_set[$uid]=1 && echo "  $name at the new revision and Ready on $node ($(date -Is))"
    fi
  done <<< "$st"
  all_new=$(awk -F'|' -v u="$UPD" 'NF >= 5 { n++; if ($3 == u && $4 == "True" && $5 == "") ok++ }
                                    END { print (n == 3 && ok == 3) ? 1 : 0 }' <<< "$st")
  if [ "$all_new" = 1 ] && { [ -z "$DRAIN_PID" ] || ! kill -0 "$DRAIN_PID" 2> /dev/null; }; then
    finished=1; break
  fi
  sleep 1
done
date +%s.%N > "$OUT/t_end.txt"
[ "$finished" = 1 ] || echo "timeout after $TIMEOUT_S s" | tee "$OUT/timeout.txt"
[ -n "$DRAIN_PID" ] && wait "$DRAIN_PID" 2> /dev/null
netem_off
[ -n "$DRAINED" ] && kubectl uncordon "$DRAINED" > /dev/null && DRAINED=""
for i in 0 1 2; do kubectl wait --for=condition=Ready pod/grace-$i --timeout=300s > /dev/null; done
sleep 10

echo "== 3. final state ($(date -Is))"
echo "after: $(count_live grace-0)" | tee "$OUT/count_after.txt"
kubectl get pods -o wide | tee "$OUT/pods_after.txt"
touch "$OUT/k8s.ndjson.stop"; sleep 2
pkill -P "$FOLLOW" 2> /dev/null # the `kubectl logs -f` children, in case follow_all has not stopped them
kill "$REC" "$FOLLOW" 2> /dev/null
wait 2> /dev/null
grep -h 'COORD event' "$OUT"/log_grace-operator-*.txt | sort | sed 's/^[^ ]* //' > "$OUT/coord_events.txt"
grep -h 'HOOK event\|TERM event' "$OUT"/log_grace-[0-9]_*.txt | sort | sed 's/^[^ ]* //' > "$OUT/hook_events.txt"
python3 "$K8S/trace_analyze.py" "$OUT/k8s.ndjson" --t0 "$(cat "$OUT/t_rollout.txt")" | tee "$OUT/analysis.txt"
python3 "$K8S/trace_events.py" "$OUT" > "$OUT/events.txt" 2>&1
python3 "$K8S/trace_conditions_summary.py" "$OUT" | tee "$OUT/summary.txt"
for i in 0 1 2; do rpc "grace-$i" 'GraceConvergence.Workers.stop_all(); Application.put_env(:grace_convergence, :handoff_rate_limit, nil)' > /dev/null; done
echo "== done: $OUT"
