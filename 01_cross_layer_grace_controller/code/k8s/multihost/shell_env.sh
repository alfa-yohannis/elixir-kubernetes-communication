# Source this in a laptop shell to run single traces by hand against the two-machine cluster:
#   source code/k8s/multihost/shell_env.sh
#   OUT=$MH/traces/manual/trace_v2_cold BACKLOGS="50 150 300" RESTART_COORD=1 bash code/k8s/trace_v2.sh
# It sets KUBECONFIG (~/.kube/grace-mh.yaml) and puts bin/ (kubectl 1.30) first in PATH, for this shell
# only; ~/.kube/config and the kind contexts stay as they are. For trace_conditions.sh it also exports
# OBSERVER_KUBECTL and the NETEM_* hooks, which only the patched script reads (start tunnel.sh first).
# shellcheck shell=bash
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# (lib.sh's die() would exit this shell, so check here and return instead)
if [ ! -r "$KCFG" ]; then echo "no $KCFG yet (README.md, step 8)"; return 1; fi
use_cluster
export MH
export OBSERVER_KUBECTL="kubectl --kubeconfig $KCFG_TUNNEL"
export NETEM_ON="bash $MH/netem_remote.sh on"
export NETEM_OFF="bash $MH/netem_remote.sh off"
export NETEM_SHOW="bash $MH/netem_remote.sh show"
echo "KUBECONFIG=$KUBECONFIG; kubectl: $(kubectl version --client 2> /dev/null | head -1)"
