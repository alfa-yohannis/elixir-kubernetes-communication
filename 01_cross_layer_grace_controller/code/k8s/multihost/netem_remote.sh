#!/usr/bin/env bash
# Switches the control-plane delay on the Envy from the laptop. The patched trace_conditions.sh calls
# it through NETEM_ON, NETEM_OFF and NETEM_SHOW (run_multihost.sh sets them). It runs
# /usr/local/sbin/grace-netem over ssh with sudo -n, which fails instead of asking for a password when
# the sudoers rule of install_netem_helper.sh is absent. NETEM_MODE=manual prints the command for you to
# run on the Envy and waits (up to 10 minutes) until the qdisc shows it.
#   bash netem_remote.sh on MS | off | show
set -uo pipefail
. "$(dirname "$0")/lib.sh"
need_nonroot
cmd=${1:-}
ms=${2:-}
qdiscs() { envy "tc qdisc show dev $SERVER_IFACE" 2> /dev/null; }
case "$cmd" in
  show)
    envy "tc qdisc show dev $SERVER_IFACE; tc filter show dev $SERVER_IFACE parent 1: 2> /dev/null || true" ;;
  on|off)
    if [ "$cmd" = on ] && ! [[ "$ms" =~ ^[0-9]+$ ]]; then echo "usage: $0 on MS" >&2; exit 2; fi
    if [ "${NETEM_MODE:-sudo}" = manual ]; then
      if [ "$cmd" = off ] && ! qdiscs | grep -q netem; then exit 0; fi
      echo ">>> on the Envy, run now:  sudo $NETEM_HELPER $cmd $ms" >&2
      for _ in $(seq 1 600); do
        if [ "$cmd" = on ] && qdiscs | grep -q "netem.*delay ${ms}"; then exit 0; fi
        if [ "$cmd" = off ] && ! qdiscs | grep -q netem; then exit 0; fi
        sleep 1
      done
      echo "netem_remote: no change on the Envy after 10 minutes" >&2
      exit 1
    fi
    envy "sudo -n $NETEM_HELPER $cmd $ms" ;;
  *) echo "usage: $0 on MS | off | show" >&2; exit 2 ;;
esac
