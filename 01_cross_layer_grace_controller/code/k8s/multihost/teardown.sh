#!/usr/bin/env bash
# Removes the two-machine cluster from this machine and puts back what the install changed. Run it on
# the laptop first, then on the Envy, each time from this directory:
#   sudo bash teardown.sh
# 1. k3s's own uninstall script (k3s-agent-uninstall.sh or k3s-uninstall.sh): stops k3s and every pod,
#    unmounts and deletes /var/lib/rancher/k3s, /var/lib/kubelet, /etc/rancher/k3s, /run/k3s,
#    /run/flannel, /var/lib/cni, deletes cni0, flannel.1 and the veths, drops every iptables rule that
#    contains KUBE-, CNI- or flannel (Docker's, ufw's, tailscale's and libvirt's rules stay), removes the
#    binary, the service and itself. It also runs `tailscale set --advertise-routes=` when tailscale is
#    installed (the Envy advertises no routes; on the laptop tailscaled is stopped, so it fails harmlessly).
# 2. What that script leaves: /etc/rancher/node (the node password), empty /etc/rancher and
#    /var/lib/rancher, /var/log/pods and /var/log/containers (none existed before), the kubeconfigs and
#    the token in your home directory.
# 3. Envy only: the ufw rules tagged grace-mh, the netem helper and its sudoers rule, any qdisc left on
#    the Wi-Fi interface.
# 4. Kernel settings saved by preflight.sh in ~/grace-mh/before.txt (the kubelet sets vm.overcommit_memory=1,
#    kernel.panic=10 and kernel.panic_on_oops=1; kube-proxy sets route_localnet and conntrack sizes; k3s
#    turns on forwarding), and the laptop's Wi-Fi power saving. Loaded kernel modules stay until a reboot.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
need_root

if [ -x /usr/local/bin/k3s-uninstall.sh ]; then role=server; IFACE=$SERVER_IFACE
elif [ -x /usr/local/bin/k3s-agent-uninstall.sh ]; then role=agent; IFACE=$AGENT_IFACE
elif ip -4 -br addr | grep -qw "$SERVER_IP"; then role=server-gone; IFACE=$SERVER_IFACE
else role=agent-gone; IFACE=$AGENT_IFACE
fi
log "role: $role"

case "$role" in
  server) log "k3s-uninstall.sh"; /usr/local/bin/k3s-uninstall.sh ;;
  agent)  log "k3s-agent-uninstall.sh"; /usr/local/bin/k3s-agent-uninstall.sh ;;
  *) log "k3s is not installed here; cleaning what is left" ;;
esac

log "leftovers of the uninstall script"
rm -rf /etc/rancher/node /var/log/pods /var/log/containers
rmdir /etc/rancher /var/lib/rancher 2> /dev/null || true
rm -f "$KCFG" "$KCFG_TUNNEL" "$TOKEN_PATH"
rmdir "$(dirname "$TOKEN_PATH")" 2> /dev/null || true

case "$role" in server*)
  log "ufw rules, netem helper, sudoers rule"
  bash "$MH/firewall_envy.sh" close
  rm -f "$NETEM_HELPER" /etc/sudoers.d/grace-netem
  ;;
esac
if tc qdisc show dev "$IFACE" | grep -qE 'netem|prio 1:'; then
  log "qdisc left on $IFACE removed"
  tc qdisc del dev "$IFACE" root || true
fi

if [ -s "$SNAPSHOT" ]; then
  log "kernel settings from $SNAPSHOT"
  while IFS='=' read -r k v; do
    case "$k" in
      wifi_power_save)
        if [ -n "$v" ] && command -v iw > /dev/null; then iw dev "$IFACE" set power_save "$v" && echo "wifi power_save $v"; fi ;;
      *) [ -n "$k" ] && [ "$v" != absent ] && { sysctl -q -w "$k=$v" && echo "$k=$v" || echo "could not set $k"; } ;;
    esac
  done < "$SNAPSHOT"
else
  echo "no $SNAPSHOT: kernel settings not restored (a reboot resets them)"
fi

log "check"
left=0
ip -br link | grep -E '^(cni0|flannel)' && left=1   # (Docker's own veths are not k3s's)
ip link show master cni0 2> /dev/null | grep -q . && { echo "veths still attached to cni0"; left=1; }
n=$(iptables-save 2> /dev/null | grep -cE 'KUBE-|CNI-|FLANNEL|flannel' || true)
[ "${n:-0}" -eq 0 ] || { echo "iptables: $n rules still mention KUBE-, CNI- or flannel"; left=1; }
grep -E ' /(run/k3s|var/lib/kubelet|var/lib/rancher)' /proc/self/mounts && left=1
pgrep -a -f '/usr/local/bin/k3s|k3s/data/' && left=1
ss -Hltn | awk '{print $4}' | grep -E ':(6443|6444|10250|2379|2380)$' && left=1
[ -e /usr/local/bin/k3s ] && { echo "/usr/local/bin/k3s still there"; left=1; }
case "$role" in server*)
  if systemctl is-active --quiet docker; then
    iptables -S DOCKER-USER > /dev/null 2>&1 && iptables -t nat -S DOCKER > /dev/null 2>&1 \
      && echo "Docker's iptables chains present" \
      || { echo "Docker's chains missing: sudo systemctl restart docker (restarts running containers)"; left=1; }
  fi
  echo "ufw: $(ufw status | head -1); rules tagged grace-mh: $(ufw status | grep -c grace-mh || true)"
  ;;
esac
[ "$left" = 0 ] && log "clean" || log "something is left, see above"
echo "no-sudo follow-ups: README.md, teardown (restart kind if you stopped it; rm -rf ~/grace-mh when done)"
