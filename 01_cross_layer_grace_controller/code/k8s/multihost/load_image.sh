#!/usr/bin/env bash
# Imports grace:v2 into this node's k3s containerd (namespace k8s.io) from the tarball of
# export_image.sh, and replaces the copy that k3s imports at each start, so a restart cannot bring an
# older image back. setup_server.sh and setup_agent.sh already pre-load the tarball; use this after a
# rebuild of grace:v2, on both nodes, then restart the pods (kubectl rollout restart, or a trace's rollout).
#   sudo bash load_image.sh [TARBALL]     (default ~/grace-mh/grace-v2.tar.zst)
# Prints the layer fingerprint, to compare with layers_sha256 in ~/grace-mh/grace-v2.txt on the Envy.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
need_root
f=${1:-$STAGE/grace-v2.tar.zst}
[ -s "$f" ] || die "no tarball at $f"
command -v k3s > /dev/null || die "k3s is not installed on this machine"
log "import $f"
case "$f" in
  *.zst) zstd -dc "$f" | k3s ctr -n k8s.io images import - ;;
  *.gz)  gzip -dc "$f" | k3s ctr -n k8s.io images import - ;;
  *)     k3s ctr -n k8s.io images import "$f" ;;
esac
install -d -m 0755 /var/lib/rancher/k3s/agent/images
rm -f /var/lib/rancher/k3s/agent/images/grace-v2.tar*
install -m 0644 "$f" /var/lib/rancher/k3s/agent/images/
k3s crictl images | grep -E 'IMAGE|grace' || true
echo "grace:v2 layers_sha256=$(k3s_layers_fp)"
