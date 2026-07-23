#!/usr/bin/env bash
# Freeze the artifact snapshot for Zenodo so the archived code matches the submitted paper exactly.
# Produces zenodo/grace-controller-artifact-<tag>.tar.gz from code/ + data/ + figures/ + docs,
# excluding build products. Run from anywhere:  bash zenodo/freeze.sh [tag]
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
TAG="${1:-v1.0.0}"
OUT="$HERE/zenodo/grace-controller-artifact-$TAG.tar.gz"

tar -C "$HERE" \
  --exclude='code/app/_build' --exclude='code/app/deps' \
  --exclude='code/analysis/__pycache__' --exclude='*.beam' \
  -czf "$OUT" \
  code data figures README.md OUTLINE.md Makefile

echo "wrote $OUT"
echo "sha256: $(sha256sum "$OUT" | cut -d' ' -f1)"
echo
echo "Next steps (manual, needs the Zenodo account):"
echo "  1. zenodo.org -> New upload -> drop the tarball."
echo "  2. Fill metadata from zenodo/zenodo.json (title/authors/description/keywords/license)."
echo "  3. Publish -> copy the DOI into: paper data-availability, declarations/README.md,"
echo "     and the artifact footnote in paper/main.tex."
