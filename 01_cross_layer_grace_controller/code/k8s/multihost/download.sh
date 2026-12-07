#!/usr/bin/env bash
# Downloads the k3s files listed in README.md ("Downloads") into ~/grace-mh/dl on the laptop, once the
# downloads are approved, and checks them: the binary against the release's sha256 list, install.sh
# against its git blob id at the release tag. No sudo.
#   bash download.sh            # k3s binary (67.3 MiB), sha256sum-amd64.txt, install.sh (35 KB)
#   AIRGAP=1 bash download.sh   # also the image archive (150.7 MiB), so that no node pulls images
# Copy the result to the Envy afterwards (README.md, step 2).
set -euo pipefail
. "$(dirname "$0")/lib.sh"
need_nonroot
D="$STAGE/dl"
mkdir -p "$D"
cd "$D"
TAG=${K3S_VERSION//+/%2B}
REL="https://github.com/k3s-io/k3s/releases/download/$TAG"
INSTALL_SH_BLOB=e618672be144aaf70da60b33a7590f6700cc75a5   # git blob of install.sh at v1.30.14+k3s2

get() { log "download $2"; curl -fL --retry 3 --progress-bar -o "$1.part" "$2" && mv "$1.part" "$1"; }
get k3s "$REL/k3s"
get sha256sum-amd64.txt "$REL/sha256sum-amd64.txt"
get install.sh "https://raw.githubusercontent.com/k3s-io/k3s/$TAG/install.sh"
check="k3s"
if [ "${AIRGAP:-0}" = 1 ]; then
  get k3s-airgap-images-amd64.tar.zst "$REL/k3s-airgap-images-amd64.tar.zst"
  check="$check k3s-airgap-images-amd64.tar.zst"
fi

for f in $check; do
  grep -E "[[:space:]]$f\$" sha256sum-amd64.txt | sha256sum -c - || die "$f does not match sha256sum-amd64.txt"
done
[ "$(git hash-object install.sh)" = "$INSTALL_SH_BLOB" ] || die "install.sh differs from the one at $K3S_VERSION"
chmod 0755 k3s
ls -l "$D"
log "done; the files are in $D"
