#!/usr/bin/env bash
# The revised design's Kubernetes traces on the two-machine k3s cluster, in the order of
# code/k8s/run_traces_v2.sh and code/k8s/run_conditions.sh, written to traces/SESSION/ in this directory
# under the directory names used in data/. Do not point those two runners at this cluster: they write
# fixed paths under data/, and every trace script begins with rm -rf "$OUT". Run on the laptop, no sudo.
#   bash run_multihost.sh [GROUP ...]   GROUP: v2 faults drain overhead conditions (default: all, in order)
#   SESSION=name       output in traces/name (default: date and time)
#   STEER=0            do not move grace-0 to the Envy before the two DRAIN_DURING runs (README.md, layout)
#   NETEM_MODE=manual  type the delay commands on the Envy yourself (no sudoers rule); follow the log
# Unattended, with the laptop kept awake (lid open, on mains power):
#   setsid nohup systemd-inhibit --what=sleep:idle --why=grace-traces bash run_multihost.sh \
#     > ~/grace-mh/run.log 2>&1 < /dev/null &
set -uo pipefail
. "$(dirname "$0")/lib.sh"
need_nonroot
use_cluster
K8S="$ROOT/code/k8s"
SESSION=${SESSION:-$(date +%Y%m%d_%H%M)}
T="$MH/traces/$SESSION"
mkdir -p "$T"
if [ $# -gt 0 ]; then SEL=("$@"); else SEL=(v2 faults drain overhead conditions); fi
TUNNEL=0

finish() {
  if [ "$TUNNEL" = 1 ]; then
    bash "$MH/netem_remote.sh" off > /dev/null 2>&1 || true
    bash "$MH/tunnel.sh" stop > /dev/null 2>&1 || true
  fi
  log "session $SESSION ended; output in $T"
}
trap finish EXIT

context() { # before each trace: placement, clock offset, link and load (traces/SESSION/context.txt)
  {
    echo "== $1 $(date -Is)"
    kubectl get nodes -o wide
    kubectl get pods -A -o wide
    clock_offset
    echo "ping: $(ping -c 5 -q "$SERVER_IP" | tail -1)"
    echo "load: laptop $(cut -d' ' -f1-3 /proc/loadavg), envy $(envy 'cut -d" " -f1-3 /proc/loadavg')"
    iw dev "$AGENT_IFACE" link 2> /dev/null | grep -E 'signal|bitrate'
  } >> "$T/context.txt" 2>&1
  log "$1"
}

# Before a DRAIN_DURING run: grace-0 onto node $1. trace_conditions.sh keeps the coordinator off
# grace-0's node, so with grace-0 on the Envy the coordinator runs on the laptop, behind the delay.
steer_grace0() {
  local want=$1 other node
  node=$(kubectl get pod grace-0 -o jsonpath='{.spec.nodeName}')
  [ "$node" = "$want" ] && return 0
  other=$AGENT_NODE
  [ "$want" = "$AGENT_NODE" ] && other=$SERVER_NODE
  echo "== steer grace-0 from $node to $want $(date -Is)" >> "$T/context.txt"
  kubectl cordon "$other" > /dev/null
  kubectl delete pod grace-0 --wait=true > /dev/null   # no backlog yet, so the hook returns at once
  for _ in $(seq 1 150); do kubectl get pod grace-0 > /dev/null 2>&1 && break; sleep 2; done
  kubectl wait --for=condition=Ready pod/grace-0 --timeout=300s > /dev/null
  kubectl uncordon "$other" > /dev/null
}

# trace_conditions.sh with the hooks of patches/trace_conditions.sh.patch: the repository's copy if the
# patch has been applied, otherwise a patched copy in traces/SESSION/.work/code/k8s next to links to the
# helpers it calls (the script finds them two directories above itself).
prepare_conditions_script() {
  if grep -q OBSERVER_KUBECTL "$K8S/trace_conditions.sh"; then COND="$K8S/trace_conditions.sh"; return; fi
  local w="$T/.work/code/k8s" f
  mkdir -p "$w"
  for f in k8s_recorder.py trace_analyze.py trace_events.py trace_conditions_summary.py; do ln -sf "$K8S/$f" "$w/$f"; done
  patch -s -o "$w/trace_conditions.sh" "$K8S/trace_conditions.sh" < "$MH/patches/trace_conditions.sh.patch" \
    || die "patches/trace_conditions.sh.patch does not apply to code/k8s/trace_conditions.sh"
  COND="$w/trace_conditions.sh"
}

netem_ready() {
  envy "test -x $NETEM_HELPER" || die "no $NETEM_HELPER on the Envy (README.md, step 10)"
  [ "${NETEM_MODE:-sudo}" = manual ] && return 0
  envy "sudo -n -l $NETEM_HELPER > /dev/null 2>&1" \
    || die "no sudoers rule for $NETEM_HELPER on the Envy; install it, or run with NETEM_MODE=manual"
}

cond() { # $1 = trace name, then the run's settings (as in run_conditions.sh)
  local name=$1
  shift
  ensure_coordinator_preference   # trace_conditions.sh's cleanup removes the whole affinity after a drain run
  case " $* " in *" DRAIN_DURING=1 "*) [ "${STEER:-1}" = 1 ] && steer_grace0 "$SERVER_NODE" ;; esac
  context "$name"
  env "$@" OUT="$T/$name" \
    OBSERVER_KUBECTL="kubectl --kubeconfig $KCFG_TUNNEL" \
    NETEM_ON="bash $MH/netem_remote.sh on" NETEM_OFF="bash $MH/netem_remote.sh off" \
    NETEM_SHOW="bash $MH/netem_remote.sh show" \
    bash "$COND"
}

run_v2() {
  ensure_coordinator_preference
  context trace_v2_cold
  OUT="$T/trace_v2_cold" BACKLOGS="50 150 300" RESTART_COORD=1 bash "$K8S/trace_v2.sh"
  context trace_v2_warm
  OUT="$T/trace_v2_warm" BACKLOGS="300 150 50" RESTART_COORD=0 bash "$K8S/trace_v2.sh"
  context trace_v2_beyond
  OUT="$T/trace_v2_beyond" BACKLOGS="0 0 1500" RESTART_COORD=0 TIMEOUT_S=900 bash "$K8S/trace_v2.sh"
}
run_faults()   { context trace_faults_v2;    OUT="$T/trace_faults_v2" bash "$K8S/trace_faults_v2.sh"; }
run_drain()    { context trace_drain;        OUT="$T/trace_drain" bash "$K8S/trace_drain.sh"; }
run_overhead() { context k8s_coord_overhead; OUT="$T/k8s_coord_overhead.txt" bash "$K8S/coord_overhead.sh"; }
run_conditions() {
  local d dirs=()
  prepare_conditions_script
  netem_ready
  bash "$MH/tunnel.sh" start || die "the observer tunnel did not start"
  TUNNEL=1
  cond trace_cond_delay0   DELAY_MS=0
  cond trace_cond_delay100 DELAY_MS=100
  cond trace_cond_delay300 DELAY_MS=300
  cond trace_cond_drain    DRAIN_DURING=1
  cond trace_cond_combined DELAY_MS=300 RATE_AFTER=5 DRAIN_DURING=1
  for d in delay0 delay100 delay300 drain combined; do
    [ -s "$T/trace_cond_$d/t_rollout.txt" ] && dirs+=("$T/trace_cond_$d")
  done
  [ ${#dirs[@]} -gt 0 ] && python3 "$K8S/trace_conditions_summary.py" --csv "$T/results_k8s_conditions" \
    "${dirs[@]}" | tee "$T/trace_cond_summary.txt"
}

{
  echo "session $SESSION started $(date -Is) on $(hostname): ${SEL[*]}"
  echo "repository $(git -C "$ROOT" rev-parse --short HEAD 2> /dev/null)"
  grep -vE '^\s*(#|$)' "$MH/mh.env"
  echo "PROBE_TIMEOUT_S=$PROBE_TIMEOUT_S (coordinator liveness probe, lib.sh)"
} > "$T/session.txt"
ensure_coordinator_probe_timeout
bash "$MH/apply_app.sh" --check > "$T/cluster_check.txt" 2>&1 \
  || die "cluster checks failed; see $T/cluster_check.txt"
for g in "${SEL[@]}"; do
  case "$g" in
    v2) run_v2 ;;
    faults) run_faults ;;
    drain) run_drain ;;
    overhead) run_overhead ;;
    conditions) run_conditions ;;
    *) die "unknown group: $g (v2 faults drain overhead conditions)" ;;
  esac
done
