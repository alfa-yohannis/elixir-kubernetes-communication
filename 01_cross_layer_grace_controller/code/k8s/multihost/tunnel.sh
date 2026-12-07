#!/usr/bin/env bash
# The undelayed observer of trace_conditions.sh on the two-machine cluster. An ssh tunnel from the laptop
# (127.0.0.1:16443) to the API server on the Envy (127.0.0.1:6443), and ~/.kube/grace-mh-tunnel.yaml that
# uses it. Its replies leave the Envy from port 22, which the control-plane delay (grace-netem, source
# port 6443 only) does not match; on kind the same role was played by kubectl inside the control-plane
# node. run_multihost.sh starts and stops it. No sudo.
#   bash tunnel.sh start | stop | status
set -euo pipefail
. "$(dirname "$0")/lib.sh"
need_nonroot
use_cluster
SOCK="$STAGE/tunnel.sock"
up() { ssh -S "$SOCK" -O check "$ENVY" 2> /dev/null; }
case "${1:-}" in
  start)
    if ! up; then
      ssh -o BatchMode=yes -o ConnectTimeout=10 -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 \
          -o ServerAliveCountMax=4 -M -S "$SOCK" -f -N -L "127.0.0.1:$TUNNEL_PORT:127.0.0.1:6443" "$ENVY"
    fi
    sed -E "s#^( *server: ).*#\1https://127.0.0.1:$TUNNEL_PORT#" "$KCFG" > "$KCFG_TUNNEL"
    chmod 600 "$KCFG_TUNNEL"
    kubectl --kubeconfig "$KCFG_TUNNEL" get --raw /readyz > /dev/null && echo "tunnel up: $KCFG_TUNNEL"
    ;;
  stop)
    ssh -S "$SOCK" -O exit "$ENVY" 2> /dev/null || true
    rm -f "$KCFG_TUNNEL"
    echo "tunnel down"
    ;;
  status) up && echo "tunnel up" || echo "tunnel down" ;;
  *) die "usage: bash $0 start | stop | status" ;;
esac
