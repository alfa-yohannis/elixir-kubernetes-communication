# Contekan isi form — Research Exchange SP&E

> Sumber kebenaran: `paper/main.tex`. Kalau main.tex berubah, perbarui file ini.

## Upload Manuscript (halaman yang sedang Anda buka)
| Slot | File |
|---|---|
| Main Document - LaTeX | `main-document-latex.zip` |
| Main Document - LaTeX PDF | `main-document-latex.pdf` |
| Cover letter / Comments | `cover-letter.pdf` |
| Slot lain (Figure/Table/Supplementary) | kosongkan |

## Title
Closing the Grace Gap: Loss-Free Pod Shutdown for Stateful Clustered Applications on Kubernetes

## Short title (≤70 karakter)
Closing the Grace Gap: Loss-Free Pod Shutdown on Kubernetes

## Authors
1. **Alfa Yohannis** (corresponding) — Department of Informatics, Universitas Pradita, Tangerang,
   Indonesia — alfa.ryano@pradita.ac.id — ORCID: 0000-0003-4425-3731
2. **Alexander Waworuntu** — Department of Informatics, Universitas Multimedia Nusantara,
   Tangerang, Indonesia — alex.wawo@umn.ac.id — (tanpa ORCID)

## Keywords (6)
Kubernetes; Erlang/BEAM; graceful shutdown; rolling update; fault tolerance; cross-layer coordination

## Abstract (243 kata — salin dari sini)
Stateful services increasingly run on container orchestrators that add their own recovery on top of
the application runtime's. Such a service can be upgraded, or a machine can be withdrawn for
maintenance. An instance about to be removed must first migrate its in-memory state to surviving
instances and let the cluster settle before it disappears. To bound this shutdown, the orchestrator
grants a fixed, operator-chosen grace period and then forcibly terminates the instance. We argue
that a fixed grace period is a poor fit for this task. Set it too low and forced termination
interrupts the migration, losing state and availability. Set it defensively high and every instance
slows the rollout. The time actually required is not a constant. It grows with the state to migrate
and the load on the cluster, so no single value is right for all instances or moments. We present a
cross-layer feedback controller that derives the grace period at run time from the runtime's own
progress signals, and paces the rollout accordingly. We formalise a safety condition linking the
shutdown window to the runtime's migration and convergence time. We provide an open reference
implementation on Kubernetes for Erlang/BEAM clusters, and evaluate it against fixed and
over-provisioned baselines under fault injection. A fixed short grace loses about 25% of the
in-flight state once migration outlasts it. The controller loses 0%, while reserving up to ~19x
less time than a defensive worst-case grace, keeping upgrades both safe and fast.

## Practitioner Points (opsional, maks 3)
1. A fixed termination grace period fails twice: it loses in-flight state when handoff outlasts it,
   and it slows every rollout when it does not.
2. Derive terminationGracePeriodSeconds from the runtime's live backlog and handoff rate — a small
   operator, a probe, and a draining preStop hook suffice; in our evaluation this removed all state
   loss at the same rollout speed.
3. Spend the grace draining, not sleeping: a preStop hook that completes the handoff and returns
   beats a fixed sleep, and bounding each pod's stateful backlog keeps the drain inside the cap.

## Statements (jika ditanya di form)
- **Conflict of interest:** The authors declare no conflict of interest.
- **Funding:** This research received no specific grant from any funding agency in the public,
  commercial, or not-for-profit sectors.
- **Data availability:** All raw measurements, experiment harnesses, the reference implementation,
  and the figure pipeline are openly archived on Zenodo (DOI: **10.5281/zenodo.21503147**) under the
  Apache-2.0 license.
- **Ethics:** Not applicable (no human or animal subjects).

## Scope (untuk cover letter / form)
Topik aims-and-scope yang dituju: *software engineering practice and experience with distributed
systems / cloud deployment tooling* — makalah praktik-dan-pengalaman dengan artefak terbuka.

## ⚠️ Sebelum submit
1. ~~Mint DOI Zenodo~~ **DONE** — record 21503147 (draft di-upload; tarball sha256
   `849f2ffd…4144`, DOI `10.5281/zenodo.21503147`). **Sebelum Publish di Zenodo:** isi authors
   asli + ORCID (sekarang "Anonymous"), ganti lisensi CC-BY-4.0 → **Apache-2.0**, tambah judul
   prefix "Artifact:", keywords + description dari `zenodo/zenodo.json`.
2. ~~Ganti `[to be inserted at submission]` di `paper/main.tex` dengan DOI~~ **DONE**
   (footnote Implementasi + data-availability).
3. `bash submission/build_submission.sh` (peringatan placeholder harus hilang).
4. Baru upload ketiga file di atas.
