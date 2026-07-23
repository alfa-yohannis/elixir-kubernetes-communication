#!/usr/bin/env bash
# Freeze the artifact snapshot for Zenodo so the archived code matches the submitted paper exactly.
# Produces zenodo/grace-controller-artifact-<tag>.tar.gz from code/ + code_guide/ + data/ +
# figures/ + paper/ + Makefile, with zenodo/ARTIFACT_README.md as the archive's root README.md.
# Internal working docs (README.md, OUTLINE.md, CONTEXT.md, TODO.md) are deliberately NOT
# included — they are project-internal. Run from anywhere:  bash zenodo/freeze.sh [tag]
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
TAG="${1:-v1.0.0}"
OUT="$HERE/zenodo/grace-controller-artifact-$TAG.tar.gz"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

# Stage the public contents (rsync so excludes are simple and robust).
rsync -a \
  --exclude='app/_build' --exclude='app/deps' --exclude='analysis/__pycache__' \
  --exclude='*.beam' \
  "$HERE/code" "$STAGE/"
rsync -a \
  --exclude='*.aux' --exclude='*.log' --exclude='*.out' --exclude='*.toc' \
  --exclude='*.fls' --exclude='*.fdb_latexmk' --exclude='*.synctex.gz' --exclude='*.xdv' \
  "$HERE/code_guide" "$STAGE/"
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
echo "Next steps (manual, needs the Zenodo account):"
echo "  1. zenodo.org -> New upload -> drop the tarball."
echo "  2. Fill metadata from zenodo/zenodo.json (title/authors/description/keywords/license)."
echo "  3. Publish -> copy the DOI into: paper data-availability, declarations/README.md,"
echo "     and the artifact footnote in paper/main.tex."
