#!/usr/bin/env bash
# ufw rules on the HP Envy for the two-machine k3s cluster, each tagged with the comment grace-mh.
# The laptop's ufw is disabled (masked), so it needs none.
#   sudo bash firewall_envy.sh open     # setup_server.sh runs this
#   sudo bash firewall_envy.sh close    # teardown.sh runs this; deletes every rule tagged grace-mh
#   sudo bash firewall_envy.sh status
set -euo pipefail
. "$(dirname "$0")/lib.sh"
need_root
RULES=(
  "from $AGENT_IP to any port 6443 proto tcp"    # agent and the laptop's kubectl: k3s supervisor and API server
  "from $AGENT_IP to any port 8472 proto udp"    # flannel VXLAN: pod traffic between the machines
  "from $AGENT_IP to any port 10250 proto tcp"   # kubelet; the k3s docs list it between all nodes
  "from 10.42.0.0/16 to any"                     # pods on the Envy reaching the API server (k3s docs)
  "from 10.43.0.0/16 to any"                     # service addresses (k3s docs)
)
case "${1:-}" in
  open)
    for r in "${RULES[@]}"; do
      # shellcheck disable=SC2086 # the rule is meant to be split into ufw's arguments
      ufw allow $r comment grace-mh
    done ;;
  close)
    # by number: re-read the list after each deletion, because the numbers shift
    while n=$(ufw status numbered | grep -m1 '# grace-mh' | sed -E 's/^\[ *([0-9]+)\].*/\1/') && [ -n "$n" ]; do
      ufw --force delete "$n"
    done ;;
  status) ;;
  *) die "usage: sudo bash $0 open | close | status" ;;
esac
ufw status numbered | grep -E '^Status|grace-mh' || true
