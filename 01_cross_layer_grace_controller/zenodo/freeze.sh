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
  --exclude='app/_build' --exclude='app/deps' --exclude='__pycache__' \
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

# Normalise modes and owners. The working tree sits on a file system that marks every file rwxrwxrwx,
# and mktemp creates the stage with mode 700: directories become 755, files 644, scripts 755.
chmod 755 "$STAGE"
find "$STAGE" -mindepth 1 -type d -exec chmod 755 {} +
find "$STAGE" -type f -exec chmod 644 {} +
find "$STAGE" -type f \( -name '*.sh' -o -name '*.py' \) -exec chmod 755 {} +

tar -C "$STAGE" --owner=0 --group=0 --numeric-owner -czf "$OUT" .

echo "wrote $OUT"
echo "sha256: $(sha256sum "$OUT" | cut -d' ' -f1)"
echo
echo "Next steps (manual, needs the Zenodo account; the record is an unpublished draft):"
echo "  1. Open the draft record (zenodo/zenodo.json, _comment) and upload the tarball next to"
echo "     grace-controller-artifact-v1.0.0.tar.gz, which stays for the legacy image."
echo "  2. Update title, version, and description from zenodo/zenodo.json. Save the draft; do not publish."
echo "  3. Check that the reviewer preview link in the paper's Data Availability statement still opens it."
