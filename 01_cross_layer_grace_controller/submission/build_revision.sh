#!/usr/bin/env bash
# Builds the files for the first revision of SPE manuscript 2640003 into submission/revision1/:
#   main-document-latex.zip    LaTeX sources (self-contained: tex, bib, bbl, class, styles, figures)
#   main-document-latex.pdf    the revised manuscript (XeLaTeX)
#   response-to-reviewers.pdf  point-by-point response (revision/response_letter.tex)
#   marked-up-manuscript.pdf   latexdiff of the submitted version against the revision
#   cover-letter.pdf           cover letter for the revision
#   topic-and-scope-form.docx  SPE Submission Topic and Scope Form (also as .doc)
# The marked-up PDF needs latexdiff; set LATEXDIFF_HOST=user@host to run it on another machine.
#   LATEXDIFF_HOST=alfa@ssh.mendidoha.win bash submission/build_revision.sh
set -euo pipefail
cd "$(dirname "$0")/.."          # -> 01_cross_layer_grace_controller/
OUT=submission/revision1
mkdir -p "$OUT"

if grep -n '\\pending{' paper/main.tex | grep -v newcommand; then
  echo "ERROR: paper/main.tex still contains \\pending markers"; exit 1
fi
if grep -n '\\pending{' revision/response_letter.tex | grep -v newcommand; then
  echo "ERROR: the response letter still contains \\pending markers"; exit 1
fi

echo "== 1/5 manuscript (XeLaTeX) =="
(cd paper && latexmk -xelatex -interaction=nonstopmode main.tex >/dev/null 2>&1)
grep -qm1 XeTeX paper/main.log || { echo "ERROR: the PDF was not produced by XeTeX"; exit 1; }
grep -q 'There were undefined references' paper/main.log && { echo "ERROR: undefined references"; exit 1; }

echo "== 2/5 response letter =="
(cd revision && latexmk -pdf -interaction=nonstopmode response_letter.tex >/dev/null 2>&1)

echo "== 3/5 cover letter =="
(cd cover_letter && latexmk -pdf -interaction=nonstopmode cover_letter_revision.tex >/dev/null 2>&1)

echo "== 4/5 marked-up manuscript =="
bash revision/make_diff.sh

echo "== 5/5 source bundle =="
STAGE=$(mktemp -d)
mkdir -p "$STAGE/figures"
cp paper/main.tex paper/references.bib paper/main.bbl paper/WileyNJDv5.cls "$STAGE/"
cp paper/lettersp.sty "$STAGE/" 2>/dev/null || true
# The class loads NJDnatbib.sty when it exists and falls back to plain natbib otherwise, which sets
# the references differently (one page more); ship it so a build from the zip matches main.pdf.
cp paper/NJDnatbib.sty "$STAGE/"
cp paper/wileyNJD-AMA.bst paper/WileyNJD-AMA.bst "$STAGE/" 2>/dev/null || true
cp paper/empty.eps paper/empty.pdf "$STAGE/" 2>/dev/null || true
cp figures/*.pdf "$STAGE/figures/"
rm -f "$OUT/main-document-latex.zip"
(cd "$STAGE" && zip -qr main-document-latex.zip .)
mv "$STAGE/main-document-latex.zip" "$OUT/"
rm -rf "$STAGE"

cp paper/main.pdf "$OUT/main-document-latex.pdf"
cp revision/response_letter.pdf "$OUT/response-to-reviewers.pdf"
cp revision/main_marked.pdf "$OUT/marked-up-manuscript.pdf"
cp cover_letter/cover_letter_revision.pdf "$OUT/cover-letter.pdf"
# SPE Submission Topic and Scope Form (filled in submission/scope_form/; .docx and .doc, both checked
# in LibreOffice)
for ext in docx doc; do
  [ -f "submission/scope_form/SPE_Topic_and_Scope_Form_filled.$ext" ] || { echo "ERROR: scope form .$ext missing"; exit 1; }
  cp "submission/scope_form/SPE_Topic_and_Scope_Form_filled.$ext" "$OUT/topic-and-scope-form.$ext"
done

echo; echo "Done. Contents of $OUT:"
ls -lh "$OUT" | awk 'NR>1{print "  "$5"\t"$NF}'
