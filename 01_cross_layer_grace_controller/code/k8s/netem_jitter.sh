#!/usr/bin/env bash
# REAL fluctuating-latency experiment on a live kind cluster (RQ7, jitter extension). The companion
# netem.sh injects only a CONSTANT delay, so the achievable rate rho is flat and the EWMA that smooths it
# is never stressed. Here we inject VARIABLE latency (normal-distributed jitter, correlated/bursty jitter,
# and packet loss) and drive the grace policy from the ACTUAL EWMA (alpha=0.3) over per-sample RTTs. For
# each condition we run REPEATS independent repeats and check the safety property the controller must keep:
# the granted grace stays >= the realized handoff need even as the RTT fluctuates.
#
# Requires: a live kind cluster "grace" (app pods + operator), docker, kubectl on PATH.
# Writes data/results_netem_jitter.csv. Run:  bash code/k8s/netem_jitter.sh
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"

NODE=grace-control-plane
BACKLOG=800                 # representative per-pod backlog (need ~40 s at 50 ms base, below g_max=120)
SAMPLES=60                  # RTT samples per measurement (feeds the EWMA)
REPEATS=5                   # independent repeats per condition -> reported in the paper
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
CSV="$HERE/data/results_netem_jitter.csv"

# netem conditions: label -> tc netem argument string. "const50" is the flat-delay control; the other
# three fluctuate the RTT in three different ways (Gaussian jitter, correlated/bursty jitter, loss).
CONDS=(
  "const50|delay 50ms"
  "normal|delay 50ms 10ms distribution normal"
  "bursty|delay 50ms 10ms 25%"
  "loss|delay 50ms 10ms loss 1%"
)

# Temporarily disable the operator: otherwise the backlog signal makes it patch the Deployment grace and
# trigger a rolling update that kills the leaver mid-measurement. Restored on exit.
echo "pausing operator (replicas=0)"
kubectl scale deploy/grace-operator --replicas=0 >/dev/null
trap 'echo "restoring operator"; kubectl scale deploy/grace-operator --replicas=1 >/dev/null' EXIT
kubectl rollout status deploy/grace --timeout=120s >/dev/null 2>&1 || true
sleep 3

PODS=($(kubectl get pods -l app=grace --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}'))
LEAVER=${PODS[0]}
SURVIVORS=("${PODS[@]:1}")
echo "leaver=$LEAVER  survivors=${#SURVIVORS[@]}  backlog=$BACKLOG  samples=$SAMPLES  repeats=$REPEATS"

# Inject on the SURVIVORS' egress (the handoff RPC reply path), not the leaver (that would break the
# temporary rpc node's distribution link). Resolve each survivor's host-side netns PID once.
pid_of() { docker exec "$NODE" bash -c "crictl inspect \$(crictl ps -q --label io.kubernetes.pod.name=$1 | head -1) | grep -m1 '\"pid\":' | grep -o '[0-9]\+'"; }
SURV_PIDS=()
for s in "${SURVIVORS[@]}"; do SURV_PIDS+=("$(pid_of "$s")"); done
echo "survivor netns pids=${SURV_PIDS[*]}"

netem() { # $1=add|del|change ; remaining args = tc netem spec applied to each survivor netns
  local op="$1"; shift
  for p in "${SURV_PIDS[@]}"; do
    docker exec "$NODE" nsenter -t "$p" -n tc qdisc "$op" dev eth0 root "$@" 2>/dev/null || true
  done
}

# Elixir measurement: take SAMPLES single-call RTTs to a survivor, smooth the per-sample instantaneous
# rate (1000/RTT) with the ACTUAL EWMA (alpha=0.3), and size the grace from that smoothed rate. The
# realized need is BACKLOG times the MEAN RTT (the wall-clock a full handoff would take at this latency).
# The controller is safe iff grace >= need despite the fluctuation. Lightweight (no worker churn) so it
# does not trip the liveness probe.
read -r -d '' EXPR <<'ELIXIR' || true
surv = hd(Node.list())
b = 800
n = 60
rtts =
  for _ <- 1..n do
    {us, _} = :timer.tc(fn -> :rpc.call(surv, :erlang, :system_time, [:millisecond]) end)
    us / 1000
  end
cnt = length(rtts)
mean = Enum.sum(rtts) / cnt
var = Enum.reduce(rtts, 0.0, fn x, a -> a + (x - mean) * (x - mean) end) / cnt
std = :math.sqrt(var)
mx = Enum.max(rtts)
# EWMA over the per-sample instantaneous rates -> the rate the probe would actually report.
rate =
  Enum.reduce(rtts, nil, fn rtt, acc ->
    inst = 1000 / max(rtt, 0.001)
    if acc == nil, do: inst, else: 0.3 * inst + 0.7 * acc
  end)
need = Float.round(b * mean / 1000, 2)
g = GraceConvergence.Grace.compute(%{backlog: b, rate_eps: rate, t_c_ms: 0},
      sigma: 5, g_min: 5, g_max: 120, t_d: 1, fallback: 120)
safe = if g >= need, do: 1, else: 0
IO.puts("JIT mean=#{Float.round(mean, 3)} std=#{Float.round(std, 3)} max=#{Float.round(mx, 3)} " <>
        "rate=#{Float.round(rate, 2)} need=#{need} grace=#{g} safe=#{safe}")
ELIXIR

echo "condition,repeat,mean_rtt_ms,std_rtt_ms,max_rtt_ms,rate_eps,need_s,grace_s,safe" > "$CSV"
for entry in "${CONDS[@]}"; do
  cond="${entry%%|*}"; spec="${entry#*|}"
  netem del
  netem add netem $spec
  echo "--- condition=$cond ($spec) ---"
  for r in $(seq 1 "$REPEATS"); do
    line=$(kubectl exec "$LEAVER" -- /app/bin/grace_convergence rpc "$EXPR" 2>&1 | grep '^JIT ' || true)
    mean=$(echo "$line" | sed -n 's/.*mean=\([0-9.]*\).*/\1/p')
    std=$(echo  "$line" | sed -n 's/.*std=\([0-9.]*\).*/\1/p')
    mx=$(echo   "$line" | sed -n 's/.*max=\([0-9.]*\).*/\1/p')
    rate=$(echo "$line" | sed -n 's/.*rate=\([0-9.]*\).*/\1/p')
    need=$(echo "$line" | sed -n 's/.*need=\([0-9.]*\).*/\1/p')
    g=$(echo    "$line" | sed -n 's/.*grace=\([0-9]*\).*/\1/p')
    safe=$(echo "$line" | sed -n 's/.*safe=\([0-9]*\).*/\1/p')
    echo "  rep=$r $line"
    echo "${cond},${r},${mean:-},${std:-},${mx:-},${rate:-},${need:-},${g:-},${safe:-}" >> "$CSV"
  done
done
netem del
echo "=== done; wrote $CSV ==="
cat "$CSV"
