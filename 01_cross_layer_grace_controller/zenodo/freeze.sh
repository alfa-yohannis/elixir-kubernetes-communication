#!/usr/bin/env bash
# Freeze the artifact snapshot for Zenodo so the archived code matches the paper exactly.
# Produces zenodo/grace-controller-artifact-<tag>.tar.gz from code/ + data/ + figures/ + paper/ +
# Makefile, with zenodo/ARTIFACT_README.md as the archive's root README.md.
# Left out: the internal working docs (README.md, OUTLINE.md, CONTEXT.md, TODO.md), the review and
# revision material, and code_guide/ (it describes the design of version 1.0.0, which still holds it).
# Run from anywhere:  bash zenodo/freeze.sh [tag]    (default tag: v1.1.0)
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
TAG="${1:-v1.1.0}"
OUT="$HERE/zenodo/grace-controller-artifact-$TAG.tar.gz"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

if grep -n '\\pending{' "$HERE/paper/main.tex" | grep -qv newcommand; then
  echo "WARNING: paper/main.tex still contains \\pending markers" >&2
fi

# Stage the public contents (rsync so excludes are simple and robust).
rsync -a \
  --exclude='app/_build' --exclude='app/deps' --exclude='analysis/__pycache__' \
  --exclude='*.beam' --exclude='erl_crash.dump' \
  "$HERE/code" "$STAGE/"
rsync -a "$HERE/data" "$HERE/figures" "$STAGE/"
rsync -a \
  --exclude='*.aux' --exclude='*.log' --exclude='*.out' --exclude='*.toc' \
  --exclude='*.bbl' --exclude='*.blg' --exclude='*.fls' --exclude='*.fdb_latexmk' \
  --exclude='*.synctex.gz' --exclude='*.xdv' --exclude='*.pag' --exclude='*.spl' \
  "$HERE/paper" "$STAGE/"
cp "$HERE/Makefile" "$STAGE/Makefile"
cp "$HERE/zenodo/ARTIFACT_README.md" "$STAGE/README.md"   # the PUBLIC readme

tar -C "$STAGE" -czf "$OUT" .

echo "wrote $OUT"
echo "sha256: $(sha256sum "$OUT" | cut -d' ' -f1)"
echo
echo "Next steps (manual, needs the Zenodo account; the record is an unpublished draft):"
echo "  1. Open the draft record (zenodo/zenodo.json, _comment) and upload the tarball next to"
echo "     grace-controller-artifact-v1.0.0.tar.gz, which stays for the legacy image."
echo "  2. Update title, version, and description from zenodo/zenodo.json. Save the draft; do not publish."
echo "  3. Check that the reviewer preview link in the paper's Data Availability statement still opens it."
