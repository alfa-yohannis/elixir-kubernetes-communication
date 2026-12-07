#!/usr/bin/env bash
# On the Envy, no sudo: writes the application image grace:v2 (built by code/k8s/setup_v2.sh) to
# ~/grace-mh/grace-v2.tar.zst for the two k3s nodes, and records its id and layer fingerprint in
# ~/grace-mh/grace-v2.txt. Use the grace:v2 that the kind traces ran: a rebuild changes the fingerprint.
# --platform linux/amd64 leaves out the build attestation that Docker keeps in the image index.
#   bash export_image.sh
set -euo pipefail
. "$(dirname "$0")/lib.sh"
need_nonroot
mkdir -p "$STAGE"
{
  docker image inspect grace:v2 --format 'id={{.Id}} created={{.Created}} size_bytes={{.Size}}'
  echo "layers_sha256=$(docker_layers_fp)"
} | tee "$STAGE/grace-v2.txt"
log "docker save | zstd -> $STAGE/grace-v2.tar.zst"
docker save --platform linux/amd64 grace:v2 | zstd -T0 -3 -q -c > "$STAGE/grace-v2.tar.zst.part"
mv "$STAGE/grace-v2.tar.zst.part" "$STAGE/grace-v2.tar.zst"
echo "tarball_bytes=$(stat -c %s "$STAGE/grace-v2.tar.zst")" | tee -a "$STAGE/grace-v2.txt"
