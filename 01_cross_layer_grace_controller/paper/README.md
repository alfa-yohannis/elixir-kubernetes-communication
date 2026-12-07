# paper/: manuscript sources

LaTeX sources of "Closing the Grace Gap: Sizing Shutdown Deadlines for Stateful Clustered Applications
on Kubernetes", revision 1 for *Software: Practice and Experience* (Wiley). `main.tex` uses the Wiley
New Journal Design v5 class (`WileyNJDv5.cls`) with the options `AMA` (numeric references) and
`Times1COL`. The class sets the bibliography style from the `AMA` option, so `main.tex` has no
`\bibliographystyle`. Figures are read from `../figures/`, and `references.bib` holds the 40 cited
references.

## Build

Compile with XeLaTeX, which the class needs for its fonts:

```bash
latexmk -xelatex main.tex
# or: xelatex main && bibtex main && xelatex main && xelatex main
```

The result is a 41-page `main.pdf` with no undefined references or citations (TeX Live 2023). To be
sure BibTeX ran cleanly, build from scratch (`latexmk -C && latexmk -xelatex main.tex`) and check that
`main.blg` reports no errors; a stale `main.bbl` can hide one.

## Template files

From Wiley's NJD v5 template:

- `WileyNJDv5.cls`, the class.
- `wileyNJD-*.bst` and `WileyNJD-*.bst`, the reference styles. The class asks for `WileyNJD-AMA` with a
  capital W while the template ships lowercase names, so both spellings are kept for case-sensitive
  file systems.
- `lettersp.sty`, a lowercase copy of the template's `LETTERSP.STY` (the class loads it by the
  lowercase name), and `NJDnatbib.sty`, `NJDapacite.sty`, `mla.sty`.
- `empty.pdf`, `empty.eps`, `rhlogo.jpg`.

The template also bundles old copies of `listings.sty`, `natbib.sty`, `algorithm.sty`,
`algorithmicx.sty`, `amssymb.sty`, and `appendix.sty`. They are left out because they clash with the
TeX Live versions and stop the build.

## Changes to the AMA style

`WileyNJD-AMA.bst` and `wileyNJD-AMA.bst` are identical and differ from the template's AMA style in
these places:

- A proceedings title is printed when the entry has no editors; the template printed only "In:".
- An `@inproceedings` without `organization` no longer makes BibTeX report errors, and its publisher is
  separated from the proceedings title by a full stop.
- `@book` and `@inproceedings` entries print their DOI, and a `@misc` entry without a year prints no
  empty date.
- A corporate author such as `{Microsoft}` is followed by a full stop without a space before it.
- The DOI text is wrapped in `\detokenize`, so a DOI with an underscore compiles, and DOI links point
  to `https://doi.org/`.
