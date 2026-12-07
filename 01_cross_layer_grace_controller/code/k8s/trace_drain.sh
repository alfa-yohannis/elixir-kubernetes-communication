#!/usr/bin/env bash
# Event trace of NODE DRAINS (review comment 2). Two drains of worker nodes, each hosting one
# application pod that holds a throttled backlog of B workers (B/RATE s of handoff):
#   phase 1  plain `kubectl drain NODE_A`: its evictions carry no grace, so the pod gets the template
#            value (g_max) and the preStop hook drains until done;
#   phase 2  coordinated drain of NODE_B (grace-drain.sh): the coordinator evicts the pod with its own
#            grace (deleteOptions.gracePeriodSeconds), then `kubectl drain` handles the rest.
# The recorder captures deletionGracePeriodSeconds vs spec, endpoints, container exit; live workers are
# counted before and after each phase.
#
# Requires: the three-node kind cluster (kind-3node.yaml) with code/k8s/{rbac,app,operator}.yaml applied.
#   OUT=data/trace_drain bash code/k8s/trace_drain.sh
set -uo pipefail
export PATH="$HOME/.local/bin:$PATH"
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
K8S="$HERE/code/k8s"
OUT="${OUT:-$HERE/data/trace_drain}"
B=${B:-200}
RATE=${RATE:-10}
rm -rf "$OUT"; mkdir -p "$OUT"
rpc() { kubectl exec "$1" -- /app/bin/grace_convergence rpc "$2" 2>&1; }
count_live() {
  rpc "$1" 'ns = [Node.self() | Node.list()]
cs = for n <- ns, do: (case :rpc.call(n, DynamicSupervisor, :count_children, [GraceConvergence.WorkerSup]) do %{active: a} -> a; _ -> 0 end)
IO.puts("LIVE total=#{Enum.sum(cs)} nodes=#{length(ns)} per=#{inspect(cs)}")' | grep '^LIVE' || echo "LIVE unavailable"
}
wait_ready() { for i in 0 1 2; do kubectl wait --for=condition=Ready "pod/grace-$i" --timeout=300s >/dev/null; done; }
node_of() { kubectl get pod "$1" -o jsonpath='{.spec.nodeName}'; }
other_pod() { for i in 0 1 2; do [ "grace-$i" != "$1" ] && { echo "grace-$i"; return; }; done; }

wait_ready; sleep 5
kubectl get pods -l app=grace -o wide | tee "$OUT/pods_before.txt"
python3 "$K8S/k8s_recorder.py" "$OUT/k8s.ndjson" app=grace 0.5 &
REC=$!
# Follow the log of every application and coordinator pod that appears during the trace: a drain can
# evict the coordinator itself, and the replacement pods carry the hook lines of later terminations.
follow_all() {
  # A pod is followed once its container has started: while the container is still being created,
  # `kubectl logs -f` fails at once and the pod would never be followed again.
  declare -A seen=()
  while [ ! -e "$OUT/k8s.ndjson.stop" ]; do
    for e in $(kubectl get pods -l 'app in (grace,grace-operator)' \
                 -o jsonpath='{range .items[*]}{.metadata.name}/{.metadata.uid}/{.status.containerStatuses[0].started}{" "}{end}'); do
      p=${e%/*}
      if [ "${e##*/}" = true ] && [ -z "${seen[$p]:-}" ]; then
        seen[$p]=1
        kubectl logs -f --timestamps "${p%%/*}" > "$OUT/log_${p%%/*}_${p##*/}.txt" 2>&1 &
      fi
    done
    sleep 1
  done
  kill $(jobs -p) 2>/dev/null
}
follow_all &
FOLLOW=($!)
date +%s.%N > "$OUT/t0.txt"

phase() { # $1 = label, $2 = pod to load, $3 = drain command
  local label=$1 pod=$2 node
  node=$(node_of "$pod")
  echo "== $label: $pod on $node ($(date -Is))" | tee -a "$OUT/phases.txt"
  for i in 0 1 2; do rpc "grace-$i" "Application.put_env(:grace_convergence, :handoff_rate_limit, $RATE)" >/dev/null; done
  rpc "$pod" "GraceConvergence.Workers.start_many_local($B, \"$label-$pod-\")
IO.puts(\"BACKLOG #{GraceConvergence.Workers.local_count()}\")" | grep BACKLOG | sed "s/^/  $pod /"
  sleep 3
  echo "$label before: $(count_live "$(other_pod "$pod")")" | tee -a "$OUT/counts.txt"
  date +%s.%N > "$OUT/t_$label.txt"
  eval "$3 $node"
  kubectl uncordon "$node" >/dev/null
  wait_ready; sleep 8
  echo "$label after: $(count_live grace-0)" | tee -a "$OUT/counts.txt"
  for i in 0 1 2; do rpc "grace-$i" 'GraceConvergence.Workers.stop_all()' >/dev/null; done
  sleep 3
}

# phase 1: plain kubectl drain (no grace on the evictions)
phase plain grace-2 "kubectl drain --ignore-daemonsets --delete-emptydir-data --timeout=300s"
# phase 2: coordinated drain, then kubectl drain for whatever else runs there
coordinated() {
  bash "$K8S/grace-drain.sh" "$1"
  # wait until the coordinator has evicted the marked pod and its replacement is Ready elsewhere
  for _ in $(seq 1 300); do
    n=$(kubectl get pods -l app=grace --field-selector "spec.nodeName=$1" -o name | wc -l)
    [ "$n" -eq 0 ] && break
    sleep 1
  done
  kubectl drain "$1" --ignore-daemonsets --delete-emptydir-data --timeout=300s
}
phase coordinated grace-1 coordinated

touch "$OUT/k8s.ndjson.stop"; sleep 2
# stop the log followers too: if follow_all is killed before it sees the stop file, its `kubectl logs -f`
# children would keep appending to this trace's logs during later runs
pkill -P "${FOLLOW[0]}" 2>/dev/null
kill "$REC" "${FOLLOW[@]}" 2>/dev/null
wait 2>/dev/null
grep -h 'COORD event' "$OUT"/log_grace-operator-*.txt | sort | sed 's/^[^ ]* //' > "$OUT/coord_events.txt"
grep -h 'HOOK event\|TERM event' "$OUT"/log_grace-[0-9]_*.txt | sort | sed 's/^[^ ]* //' > "$OUT/hook_events.txt"
python3 "$K8S/trace_analyze.py" "$OUT/k8s.ndjson" --t0 "$(cat "$OUT/t0.txt")" | tee "$OUT/analysis.txt"
python3 "$K8S/trace_events.py" "$OUT" | tee "$OUT/events.txt"
for i in 0 1 2; do rpc "grace-$i" 'Application.put_env(:grace_convergence, :handoff_rate_limit, nil)' >/dev/null; done
echo "== done: $OUT"
