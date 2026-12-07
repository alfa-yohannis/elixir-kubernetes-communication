#!/usr/bin/env bash
# k3s server on the HP Envy: control plane with embedded etcd (kind runs etcd too) and a schedulable
# node. Run on the Envy from this directory, after preflight.sh passed:
#   sudo bash setup_server.sh
# Steps: ufw rules (firewall_envy.sh open); /usr/local/bin/k3s from ~/grace-mh/dl after a checksum check;
# /etc/rancher/k3s/config.yaml; the image tarballs in ~/grace-mh (grace-v2.tar.zst, and the airgap archive
# if downloaded) placed where k3s imports them at start; install.sh without downloads, without boot-time
# enabling and without kubectl/crictl/ctr links; start; wait for the node; ~/.kube/grace-mh.yaml for you.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
need_root
DL="$STAGE/dl"
IMAGES=/var/lib/rancher/k3s/agent/images

[ -e /usr/local/bin/k3s ] && die "/usr/local/bin/k3s exists; run teardown.sh first"
ip -4 -br addr show dev "$SERVER_IFACE" | grep -qw "$SERVER_IP" || die "$SERVER_IP is not on $SERVER_IFACE; update mh.env"
for f in k3s sha256sum-amd64.txt install.sh; do [ -s "$DL/$f" ] || die "missing $DL/$f (download.sh, step 2)"; done
[ -s "$TOKEN_PATH" ] || die "missing token $TOKEN_PATH (step 2)"
( cd "$DL" && grep -E '[[:space:]]k3s$' sha256sum-amd64.txt | sha256sum -c --quiet - ) || die "k3s binary checksum mismatch"
busy=$(ss -Hltn | awk '{print $4}' | grep -E ':(2379|2380|6443|6444|10250)$' | tr '\n' ' ' || true)
[ -z "$busy" ] || die "ports in use: $busy"
TOKEN=$(tr -d ' \n' < "$TOKEN_PATH")

log "ufw rules"
bash "$MH/firewall_envy.sh" open

log "binary and configuration"
install -m 0755 -o root -g root "$DL/k3s" /usr/local/bin/k3s
install -d -m 0755 /etc/rancher/k3s
( umask 077
  cat > /etc/rancher/k3s/config.yaml <<EOF
# Written by code/k8s/multihost/setup_server.sh; k3s-uninstall.sh removes it.
node-name: "$SERVER_NODE"
node-ip: "$SERVER_IP"
advertise-address: "$SERVER_IP"
tls-san:
  - "$SERVER_IP"
flannel-backend: "vxlan"
flannel-iface: "$SERVER_IFACE"
# embedded etcd, as kind's control plane; no scheduled snapshots during traces
cluster-init: true
etcd-disable-snapshots: true
# add-ons that kind does not run
disable:
  - traefik
  - servicelb
  - metrics-server
  - local-storage
disable-network-policy: true
disable-helm-controller: true
write-kubeconfig-mode: "0600"
token: "$TOKEN"
# kind's kubelet settings: no disk-pressure eviction, no image garbage collection (the laptop's disk is
# 94% full, above the kubelet defaults)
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

log "install.sh (service k3s, not enabled at boot)"
INSTALL_K3S_SKIP_DOWNLOAD=true INSTALL_K3S_SKIP_ENABLE=true INSTALL_K3S_SYMLINK=skip sh "$DL/install.sh"
systemctl daemon-reload
log "starting k3s"
systemctl start k3s

log "waiting for node $SERVER_NODE (up to 5 minutes)"
ready=""
for _ in $(seq 1 150); do
  ready=$(k3s kubectl get node "$SERVER_NODE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2> /dev/null || true)
  [ "$ready" = True ] && break
  sleep 2
done
[ "$ready" = True ] || { journalctl -u k3s -n 40 --no-pager; die "node $SERVER_NODE not Ready; log above"; }
k3s kubectl get nodes -o wide

log "kubeconfig for $USER_NAME: $KCFG (server https://$SERVER_IP:6443, context grace-mh)"
tmp=$(mktemp)
cp /etc/rancher/k3s/k3s.yaml "$tmp"
k3s kubectl --kubeconfig "$tmp" config set-cluster default --server "https://$SERVER_IP:6443" > /dev/null
k3s kubectl --kubeconfig "$tmp" config rename-context default grace-mh > /dev/null
[ -d "$USER_HOME/.kube" ] || install -d -m 0700 -o "$USER_NAME" -g "$USER_GROUP" "$USER_HOME/.kube"
install -m 0600 -o "$USER_NAME" -g "$USER_GROUP" "$tmp" "$KCFG"
rm -f "$tmp"

log "images in k3s's containerd"
k3s crictl images
fp=$(k3s_layers_fp)
if [ "$fp" = "$EMPTY_FP" ]; then
  echo "grace:v2 is not loaded yet (load_image.sh)"
else
  echo "grace:v2 layers_sha256=$fp (compare with ~/grace-mh/grace-v2.txt)"
fi
log "server ready; next: setup_agent.sh on the laptop (README.md, step 7)"
