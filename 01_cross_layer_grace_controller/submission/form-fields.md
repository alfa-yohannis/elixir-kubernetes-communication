# Contekan isi form — Research Exchange SP&E

> Sumber kebenaran: `paper/main.tex`. Kalau main.tex berubah, perbarui file ini.

## Revisi 1 (naskah 2640003, tenggat 8 Desember 2026)

Semua berkas dibuat oleh `LATEXDIFF_HOST=alfa@ssh.mendidoha.win bash submission/build_revision.sh`
ke folder `submission/revision1/`. Skrip berhenti kalau naskah atau surat jawaban masih memuat
penanda `\pending`.

Tenggat di Wiley: **8 Desember 2026, 21:04 WIB**. Draf revisi:
https://submission.wiley.com/submission/submissionBoard/d7f7cdc4-9260-43b5-bda5-9aa7c5c285cd
(langkah: Upload Manuscript, Title, Abstract, Authors, Affiliations, Author Details, Match
Organizations, Additional Information, Final Review). Slot di bawah sudah dicek di halaman Upload
Manuscript pada 7 Desember; slot utama kosong, jadi semua berkas diunggah ulang.

| Berkas | Isi | Slot di Wiley |
|---|---|---|
| `main-document-latex.zip` | sumber LaTeX revisi (tex, bib, bbl, class, style, gambar) | Main Manuscript (LaTeX, wajib) |
| `main-document-latex.pdf` | naskah revisi (XeLaTeX) | Main Manuscript, lewat dialog "Add Files" bersama zip-nya (tercatat sebagai "Main Document - LaTeX PDF"); di dialog itu `main.tex` dipilih sebagai berkas utama |
| `response-to-reviewers.pdf` | jawaban untuk tiap komentar editor | Author Response (wajib, maks 1 berkas) |
| `marked-up-manuscript.pdf` | latexdiff versi submit terhadap revisi | Additional File for Review but Not for Publication |
| `cover-letter.pdf` | cover letter revisi | Cover letter / Comments |
| `topic-and-scope-form.docx` (`.doc` cadangan, tidak diunggah) | formulir baru SPE (versi 23 Nov 2026), sudah diisi di `submission/scope_form/`; keduanya dicek di LibreOffice | Supplementary Material Not for Review. Halaman revisi tidak punya slot khusus untuk formulir ini, juga tidak di Additional Information; deskripsi slot ini menyebut berkas yang "meet regulatory or submission requirements" |

Slot Figure bersifat opsional, tetapi halamannya menulis "At Revision, figures should be provided as
separate, high-resolution files"; gambar sudah ada di dalam zip LaTeX.

Setelah zip baru masuk, Wiley membuka ulang langkah Title, Abstract, Authors, dan Affiliations. Isinya
tidak diketik: Wiley menyorot teks di PDF yang diunggah dan meminta konfirmasi. Pada 7 Desember
sorotannya sudah benar (judul revisi, abstrak utuh tanpa judul bagian dan keywords, dua penulis, dua
afiliasi). Short title tidak ditanyakan. Di Additional Information, kata kunci taksonominya pilihan
Wiley; saat ditawari "Replace" dengan istilah baru, kami memilih "Keep".

### Title
Closing the Grace Gap: Sizing Shutdown Deadlines for Stateful Clustered Applications on Kubernetes

### Short title (66 karakter)
Closing the Grace Gap: Sizing Pod Shutdown Deadlines on Kubernetes

### Keywords (6, tidak berubah)
Kubernetes; Erlang/BEAM; graceful shutdown; rolling update; fault tolerance; cross-layer coordination

### Abstract (247 kata menurut skrip di bawah, yang menghitung "30 s" sebagai dua kata seperti Wiley; batasnya 250)
Teks polos dari `\abstract` di `paper/main.tex` (`~/venv/bin/python submission/abstract_plain.py`
mencetak ulang teks ini beserta jumlah katanya). Jangan ditambah.

When a stateful Kubernetes service is upgraded or a node drained, each departing instance must hand off its in-memory state within a grace period or be killed. The time needed varies with state and load, so a fixed grace loses state or lets a stalled shutdown hold up a rollout. Our coordinator sizes each pod's grace period from its handoff backlog and a conservative rate from earlier terminations, and sends it with the eviction; a shutdown hook returns once the state is handed off. A trace shows why writing the value into the pod template fails: pods keep the grace they were created with, and each template change starts a rollout. We evaluate an Erlang/BEAM implementation on one and two machines, with and without Kubernetes; every coordinated eviction applied its computed grace despite a delayed control plane and a competing drain. A fixed 30 s grace loses 25% of the state of a 40 s handoff, a grace tuned to past handoffs 41% when the backlog doubles; ours loses none. A drain hook capped at 300 s is as safe and fast, but our coordinator ends a stalled termination after 86 s, not 300 s. Halving the measured rate covered slowdowns up to twofold, not a sudden three- to fourfold one. Beyond the 120 s cap the coordinator loses state like any bounded policy. Clients lost no acknowledged update; the longest measured outage of a worker was 0.6 s on one host and 2.7 s across machines.

### Practitioner Points (opsional, maks 3)
1. The time a stateful pod needs to shut down changes with its state and load, so a fixed grace
   period either loses state or lets a stalled termination hold up a rollout.
2. Put the grace period on the eviction request: a pod keeps the grace it was created with, and every
   change to the pod template starts a rollout.
3. Spend the grace draining: a preStop hook that hands the state off and returns, a conservative rate
   estimate, and a bounded backlog per pod keep terminations inside the cap. Beyond the cap, any
   bounded policy loses state.

### Data availability (kalau ditanya di form)
All raw measurements, Kubernetes traces, experiment harnesses, the reference implementation, and the
figure pipeline are archived on Zenodo (DOI: **10.5281/zenodo.21503147**) under the Apache-2.0
license. Version 1.1.0 matches the revised manuscript; the record is a draft until acceptance, and
reviewers can open it through the preview link in the manuscript's Data Availability statement. The
same code and data are public on GitHub:
https://github.com/alfa-yohannis/elixir-kubernetes-communication/tree/main/01_cross_layer_grace_controller

### Pernyataan AI
Formulir Topic and Scope bagian 4 dijawab: (a) Yes, (b) Yes, (c) No. Naskah memuat bagian "Use of AI
tools" setelah kesimpulan (menggantikan kalimat di Acknowledgements); surat jawaban dan cover letter
menyebutnya. Kalimat "checked the code, data, and text" di pernyataan itu hanya boleh tetap ada kalau
memang sudah diperiksa.

### Sebelum klik Submit
1. RQ16 (uji dua mesin), RQ17 (kondisi klaster), dan RQ18 (Kubernetes di dua mesin) selesai, dan semua
   penanda `\pending` hilang.
2. Draft Zenodo: unggah `grace-controller-artifact-v1.1.0.tar.gz` di samping v1.0.0 (jangan hapus
   v1.0.0), perbarui judul, versi, dan deskripsi dari `zenodo/zenodo.json`; lisensi dan creators
   dibiarkan seperti sekarang. Simpan tanpa Publish, lalu cek link preview di Data Availability masih
   terbuka.
3. Commit ke branch `spe-revision-1` lalu push; setelah semuanya diperiksa, merge ke `main` dan push.
   Kode revisi sudah publik sejak commit `fef735c`.
4. `build_revision.sh` jalan tanpa galat; buka semua berkas di `submission/revision1/` dan periksa sekilas.
5. Upload di Wiley; berhenti sebelum Submit dan periksa bersama. Tombol terakhirnya bernama
   "Complete my revision" di halaman Final Review.

---

## Submisi awal (arsip)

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
