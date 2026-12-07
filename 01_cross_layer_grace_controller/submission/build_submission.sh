#!/usr/bin/env bash
# Merakit folder upload untuk portal Research Exchange SP&E
# (https://authors.wiley.com/journal/SPE). Menghasilkan:
#   main-document-latex.zip  -> slot "Main Document - LaTeX"      (sumber lengkap, self-contained)
#   main-document-latex.pdf  -> slot "Main Document - LaTeX PDF"  (PDF hasil XeLaTeX)
#   cover-letter.pdf         -> slot "Cover letter / Comments"
# Jalankan ulang script ini setiap kali main.tex berubah (mis. setelah DOI Zenodo diisi).
set -euo pipefail
cd "$(dirname "$0")/.."          # -> 01_cross_layer_grace_controller/

echo "== 1/4 build paper (XeLaTeX, 2 pass) =="
(cd paper && latexmk -xelatex -interaction=nonstopmode main.tex >/dev/null 2>&1 \
          && latexmk -xelatex -interaction=nonstopmode main.tex >/dev/null 2>&1)
grep -qm1 XeTeX paper/main.log || { echo "ERROR: PDF bukan hasil XeTeX"; exit 1; }

echo "== 2/4 build cover letter =="
(cd cover_letter && latexmk -pdf -interaction=nonstopmode cover_letter.tex >/dev/null 2>&1)

echo "== 3/4 rakit bundle sumber (self-contained) =="
STAGE=$(mktemp -d)
mkdir -p "$STAGE/figures"
# Sumber inti: tex, bib, bbl (memudahkan typesetter), kelas, gaya, bst AMA, gambar fallback kelas.
cp paper/main.tex paper/references.bib paper/main.bbl paper/WileyNJDv5.cls "$STAGE/"
cp paper/lettersp.sty "$STAGE/" 2>/dev/null || true
# The class loads NJDnatbib.sty when it exists and falls back to plain natbib otherwise, which sets
# the references differently (one page more); ship it so a build from the zip matches main.pdf.
cp paper/NJDnatbib.sty "$STAGE/"
cp paper/wileyNJD-AMA.bst paper/WileyNJD-AMA.bst "$STAGE/" 2>/dev/null || true
cp paper/empty.eps paper/empty.pdf "$STAGE/" 2>/dev/null || true
# Semua figur yang dirujuk main.tex (graphicspath memuat figures/).
cp figures/*.pdf "$STAGE/figures/"
mkdir -p submission
(cd "$STAGE" && zip -qr main-document-latex.zip .)
mv "$STAGE/main-document-latex.zip" submission/
rm -rf "$STAGE"

echo "== 4/4 salin PDF =="
cp paper/main.pdf submission/main-document-latex.pdf
cp cover_letter/cover_letter.pdf submission/cover-letter.pdf

echo; echo "Selesai. Isi submission/:"
ls -lh submission/ | awk 'NR>1{print "  "$5"\t"$NF}'
if grep -q "to be inserted at submission" paper/main.tex; then
  echo "PERINGATAN: DOI Zenodo masih placeholder di data-availability statement!"
fi
