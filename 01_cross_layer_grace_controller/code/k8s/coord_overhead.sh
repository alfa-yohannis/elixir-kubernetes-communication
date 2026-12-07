#!/usr/bin/env bash
# Overhead of the revised coordinator at steady state (RQ4): the wall time of one pass
# (Operator.step/1, which reads the StatefulSet and its pods through kubectl) over N passes, and the
# memory of the coordinator's container (cgroup) and of its BEAM process (VmRSS, :erlang.memory), and the
# CPU time the container uses over 60 s.
# Run it only when every pod is at the update revision and none is marked for a drain, so that no pass
# makes a decision; the script checks this and exits otherwise.
#   OUT=data/k8s_coord_overhead.txt bash code/k8s/coord_overhead.sh
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT:-$HERE/data/k8s_coord_overhead.txt}"
N=${N:-30}

upd=$(kubectl get sts grace -o jsonpath='{.status.updateRevision}')
for p in $(kubectl get pods -l app=grace -o name); do
  rev=$(kubectl get "$p" -o jsonpath='{.metadata.labels.controller-revision-hash}')
  ann=$(kubectl get "$p" -o jsonpath='{.metadata.annotations.grace\.io/evict}')
  if [ "$rev" != "$upd" ] || [ -n "$ann" ]; then
    echo "not at steady state: $p rev=$rev evict=$ann"; exit 1
  fi
done

POD=$(kubectl get pods -l app=grace-operator -o jsonpath='{.items[0].metadata.name}')
{
  echo "pod=$POD date=$(date -Is) passes=$N"
  kubectl exec "$POD" -- /app/bin/grace_convergence rpc "
ts = for _ <- 1..$N, do: elem(:timer.tc(fn -> GraceConvergence.Operator.step(%{inflight: nil, history: nil}) end), 0) / 1000
s = Enum.sort(ts)
IO.puts(\"PASS_MS median=#{Float.round(Enum.at(s, div($N, 2)), 1)} min=#{Float.round(hd(s), 1)} max=#{Float.round(List.last(s), 1)}\")
IO.puts(\"BEAM_MEMORY_MIB erlang_memory_total=#{Float.round(:erlang.memory(:total) / 1048576, 1)}\")"
  kubectl exec "$POD" -- sh -c '
    if [ -r /sys/fs/cgroup/memory.current ]; then c=$(cat /sys/fs/cgroup/memory.current);
    else c=$(cat /sys/fs/cgroup/memory/memory.usage_in_bytes); fi
    r=$(grep VmRSS /proc/$(pidof beam.smp)/status | tr -s " " | cut -d" " -f2)
    echo "CONTAINER_MEMORY_MIB cgroup=$((c / 1048576)) beam_vmrss=$((r / 1024))"'
  # CPU time the container used over 60 s of normal operation (one pass a second)
  kubectl exec "$POD" -- sh -c '
    a=$(grep usage_usec /sys/fs/cgroup/cpu.stat | cut -d" " -f2); sleep 60
    b=$(grep usage_usec /sys/fs/cgroup/cpu.stat | cut -d" " -f2); echo "CPU_60S_USEC $((b - a))"'
} | tee "$OUT"
