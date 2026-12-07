# Helpers shared by the scripts in code/k8s/multihost (sourced, never run on its own).
# shellcheck shell=bash
MH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$MH/../../.." && pwd)"   # project root: code/, data/
# shellcheck source=mh.env
. "$MH/mh.env"

log() { printf '%s  %s\n' "$(date '+%F %T')" "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || die "this step needs root: sudo bash $0 $*"; }
need_nonroot() { [ "$(id -u)" -ne 0 ] || die "run this step as your own user, without sudo"; }

# The user who started the script, also under sudo (which sets HOME to /root on Ubuntu).
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
  USER_NAME=$SUDO_USER
  USER_HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
else
  USER_NAME=$(id -un)
  USER_HOME=$HOME
fi
USER_GROUP=$(id -gn "$USER_NAME")
STAGE="$USER_HOME/$STAGE_DIR"
TOKEN_PATH="$USER_HOME/$TOKEN_FILE"
KCFG="$USER_HOME/.kube/grace-mh.yaml"
KCFG_TUNNEL="$USER_HOME/.kube/grace-mh-tunnel.yaml"
SNAPSHOT="$STAGE/before.txt"
ENVY="$SSH_USER@$SERVER_IP"
NETEM_HELPER=/usr/local/sbin/grace-netem
IMAGE_REF=docker.io/library/grace:v2

# Kernel settings that the kubelet (vm.*, kernel.*) and kube-proxy (conntrack, route_localnet) change,
# and the forwarding switches k3s turns on. preflight.sh saves them once; teardown.sh writes them back.
SYSCTL_KEYS="net.ipv4.ip_forward net.ipv4.conf.all.forwarding net.ipv6.conf.all.forwarding
net.ipv4.conf.all.route_localnet net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables
net.netfilter.nf_conntrack_max net.netfilter.nf_conntrack_tcp_timeout_established
net.netfilter.nf_conntrack_tcp_timeout_close_wait vm.overcommit_memory vm.panic_on_oom kernel.panic
kernel.panic_on_oops kernel.keys.root_maxkeys kernel.keys.root_maxbytes fs.inotify.max_user_instances
fs.inotify.max_user_watches"

# ssh to the Envy over one shared connection, opened on first use and closed 10 minutes after the last.
envy() {
  [ -d "$STAGE" ] || mkdir -p "$STAGE"
  ssh -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=auto -o ControlPath="$STAGE/ssh-%C" \
      -o ControlPersist=600 "$ENVY" "$@"
}

# kubectl 1.30 (bin/kubectl) against the two-machine cluster, without touching ~/.kube/config (kind).
use_cluster() {
  [ -r "$KCFG" ] || die "no $KCFG yet (README.md, step 8)"
  export KUBECONFIG="$KCFG"
  case ":$PATH:" in *":$MH/bin:"*) ;; *) export PATH="$MH/bin:$PATH" ;; esac
}

# Offset of the Envy's clock from this one in ms (positive: the Envy is ahead), from the ssh sample with
# the shortest round trip out of 7; bound_ms is half that round trip.
clock_offset() {
  local best_rtt="" best_off="" t0 r t1 rtt
  envy true || { echo "clock_offset_ms=unavailable"; return 0; }
  for _ in 1 2 3 4 5 6 7; do
    t0=$(date +%s%N); r=$(envy 'date +%s%N'); t1=$(date +%s%N)
    rtt=$(( t1 - t0 ))
    if [ -z "$best_rtt" ] || [ "$rtt" -lt "$best_rtt" ]; then best_rtt=$rtt; best_off=$(( r - (t0 + t1) / 2 )); fi
  done
  awk -v o="$best_off" -v r="$best_rtt" 'BEGIN { printf "clock_offset_ms=%.1f bound_ms=%.1f\n", o / 1e6, r / 2e6 }'
}

# The coordinator prefers the laptop. It is only a preference, so in drain runs the required node
# affinity that trace_conditions.sh adds (keep the coordinator off grace-0's node) still decides; a merge
# patch keeps both. That script's cleanup removes the whole affinity, this preference included, so
# run_multihost.sh calls this before every condition. Patched only when missing, because the patch
# restarts the coordinator and clears its rate history.
ensure_coordinator_preference() {
  local cur
  cur=$(kubectl get deploy grace-operator -o jsonpath='{.spec.template.spec.affinity.nodeAffinity.preferredDuringSchedulingIgnoredDuringExecution[0].preference.matchExpressions[0].values[0]}' 2> /dev/null)
  [ "$cur" = "$AGENT_NODE" ] && return 0
  kubectl patch deploy grace-operator --type merge -p "{\"spec\":{\"template\":{\"spec\":{\"affinity\":{\"nodeAffinity\":{\"preferredDuringSchedulingIgnoredDuringExecution\":[{\"weight\":100,\"preference\":{\"matchExpressions\":[{\"key\":\"kubernetes.io/hostname\",\"operator\":\"In\",\"values\":[\"$AGENT_NODE\"]}]}}]}}}}}}" > /dev/null
  kubectl rollout status deploy/grace-operator --timeout=300s > /dev/null
}

# The coordinator's liveness probe runs `bin/grace_convergence pid`, which boots a second BEAM to ask the
# running one for its pid. On the laptop under load that took longer than the kubelet's default timeout
# of 1 s, and in the first run (traces/k3s_20261207_2217) the kubelet restarted the coordinator five times,
# each time clearing its rate history. On kind the probe never timed out. Raised to PROBE_TIMEOUT_S here,
# for this cluster only; patched only when different, because the patch restarts the coordinator.
PROBE_TIMEOUT_S=10
ensure_coordinator_probe_timeout() {
  local cur
  cur=$(kubectl get deploy grace-operator -o jsonpath='{.spec.template.spec.containers[0].livenessProbe.timeoutSeconds}' 2> /dev/null)
  [ "$cur" = "$PROBE_TIMEOUT_S" ] && return 0
  kubectl patch deploy grace-operator --type json -p "[{\"op\":\"add\",\"path\":\"/spec/template/spec/containers/0/livenessProbe/timeoutSeconds\",\"value\":$PROBE_TIMEOUT_S}]" > /dev/null
  kubectl rollout status deploy/grace-operator --timeout=300s > /dev/null
}

# sha256 over the image's uncompressed layer digests: the same for Docker on the Envy and for k3s's
# containerd, whatever the compression or manifest format of the tarball.
docker_layers_fp() {
  docker image inspect grace:v2 --format '{{range .RootFS.Layers}}{{println .}}{{end}}' | sed '/^$/d' | sha256sum | cut -d' ' -f1
}
k3s_layers_fp() { # root only
  k3s crictl inspecti -o json "$IMAGE_REF" 2> /dev/null | python3 -c '
import json, sys
try:
    print("\n".join(json.load(sys.stdin)["info"]["imageSpec"]["rootfs"]["diff_ids"]))
except Exception:
    pass' | sed '/^$/d' | sha256sum | cut -d' ' -f1
}
EMPTY_FP=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855   # sha256 of nothing
