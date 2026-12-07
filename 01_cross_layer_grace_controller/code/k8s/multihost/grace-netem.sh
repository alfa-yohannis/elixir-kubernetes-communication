#!/bin/sh
# Control-plane delay of the two-machine k3s cluster (code/k8s/multihost), installed on the Envy as
# root-owned /usr/local/sbin/grace-netem by install_netem_helper.sh, which fills in @IFACE@ and @PEER@.
# netem goes into a prio band that receives only the packets that the API server (source port 6443)
# sends to the agent; pod traffic between the machines (VXLAN, UDP 8472), ssh (port 22, so also the
# observer tunnel) and everything else keep their path. On kind, netem sat on the control-plane node's
# eth0, which only carried the control plane's traffic.
#   grace-netem on MS     (1 <= MS <= 2000)
#   grace-netem off
#   grace-netem show
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
IFACE=@IFACE@
PEER=@PEER@
PORT=6443
case "${1:-}" in
  on)
    ms=${2:-}
    case "$ms" in '' | *[!0-9]*) echo "usage: grace-netem on MS" >&2; exit 2 ;; esac
    if [ "$ms" -lt 1 ] || [ "$ms" -gt 2000 ]; then echo "MS must be 1..2000" >&2; exit 2; fi
    tc qdisc del dev "$IFACE" root 2> /dev/null || true
    # bands 1:1..1:3 keep the default priomap; band 1:4 only gets what the filter sends there
    tc qdisc add dev "$IFACE" root handle 1: prio bands 4 priomap 1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1
    tc qdisc add dev "$IFACE" parent 1:4 handle 40: netem delay "${ms}ms" limit 10000
    tc filter add dev "$IFACE" parent 1: protocol ip prio 1 u32 \
      match ip dst "$PEER/32" match ip sport "$PORT" 0xffff flowid 1:4
    ;;
  off)
    tc qdisc del dev "$IFACE" root 2> /dev/null || true
    ;;
  show)
    tc qdisc show dev "$IFACE"
    tc filter show dev "$IFACE" parent 1: 2> /dev/null || true
    ;;
  *) echo "usage: grace-netem on MS | off | show" >&2; exit 2 ;;
esac
