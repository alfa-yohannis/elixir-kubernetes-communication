#!/usr/bin/env bash
# k3s agent on the laptop (ThinkPad), joining the server on the Envy. Run on the laptop from this
# directory once setup_server.sh has finished on the Envy:
#   sudo bash setup_agent.sh
# Same steps as setup_server.sh for an agent: checksum, binary, /etc/rancher/k3s/config.yaml, image
# tarballs placed for import at start, install.sh (service k3s-agent, not enabled at boot), start, and a
# wait until flannel has the node's pod subnet. The laptop's ufw is disabled, so no firewall step.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
need_root
DL="$STAGE/dl"
IMAGES=/var/lib/rancher/k3s/agent/images

[ -e /usr/local/bin/k3s ] && die "/usr/local/bin/k3s exists; run teardown.sh first"
ip -4 -br addr show dev "$AGENT_IFACE" | grep -qw "$AGENT_IP" || die "$AGENT_IP is not on $AGENT_IFACE; update mh.env"
for f in k3s sha256sum-amd64.txt install.sh; do [ -s "$DL/$f" ] || die "missing $DL/$f (download.sh, step 2)"; done
[ -s "$TOKEN_PATH" ] || die "missing token $TOKEN_PATH (step 2)"
( cd "$DL" && grep -E '[[:space:]]k3s$' sha256sum-amd64.txt | sha256sum -c --quiet - ) || die "k3s binary checksum mismatch"
timeout 5 bash -c "exec 3<> /dev/tcp/$SERVER_IP/6443" 2> /dev/null \
  || die "cannot reach $SERVER_IP:6443 (server not running, or the Envy's ufw rules missing)"
TOKEN=$(tr -d ' \n' < "$TOKEN_PATH")

log "binary and configuration"
install -m 0755 -o root -g root "$DL/k3s" /usr/local/bin/k3s
install -d -m 0755 /etc/rancher/k3s
( umask 077
  cat > /etc/rancher/k3s/config.yaml <<EOF
# Written by code/k8s/multihost/setup_agent.sh; k3s-agent-uninstall.sh removes it.
server: "https://$SERVER_IP:6443"
token: "$TOKEN"
node-name: "$AGENT_NODE"
node-ip: "$AGENT_IP"
flannel-iface: "$AGENT_IFACE"
# kind's kubelet settings: no disk-pressure eviction, no image garbage collection (this disk is 94% full,
# above the kubelet defaults, which would evict pods and delete the imported image)
kubelet-arg:
  - "eviction-hard=nodefs.available<0%,nodefs.inodesFree<0%,imagefs.available<0%"
  - "image-gc-high-threshold=100"
EOF
)

install -d -m 0755 "$IMAGES"
for f in "$STAGE/grace-v2.tar.zst" "$DL/k3s-airgap-images-amd64.tar.zst"; do
  if [ -s "$f" ]; then install -m 0644 "$f" "$IMAGES/"; log "pre-loaded $(basename "$f")"; fi
done
[ -s "$IMAGES/grace-v2.tar.zst" ] || log "no grace-v2.tar.zst yet; load it later with load_image.sh"

log "install.sh (service k3s-agent, not enabled at boot)"
INSTALL_K3S_EXEC=agent INSTALL_K3S_SKIP_DOWNLOAD=true INSTALL_K3S_SKIP_ENABLE=true INSTALL_K3S_SYMLINK=skip \
  sh "$DL/install.sh"
systemctl daemon-reload
log "starting k3s-agent"
systemctl start k3s-agent

log "waiting for the pod subnet from the server (up to 4 minutes)"
for _ in $(seq 1 120); do
  [ -s /run/flannel/subnet.env ] && ip link show flannel.1 > /dev/null 2>&1 && break
  sleep 2
done
[ -s /run/flannel/subnet.env ] || { journalctl -u k3s-agent -n 40 --no-pager; die "the agent did not join; log above"; }
cat /run/flannel/subnet.env
ip -d link show flannel.1 | head -3

log "images in k3s's containerd"
k3s crictl images
fp=$(k3s_layers_fp)
if [ "$fp" = "$EMPTY_FP" ]; then
  echo "grace:v2 is not loaded yet (load_image.sh)"
else
  echo "grace:v2 layers_sha256=$fp (compare with ~/grace-mh/grace-v2.txt on the Envy)"
fi
log "agent joined; next: kubeconfig and apply_app.sh (README.md, steps 8 and 9)"
