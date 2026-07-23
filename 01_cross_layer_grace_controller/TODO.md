# TODO — Cross-Layer Grace Controller paper (SP&E submission)

Status as of **2026-07-22**. Target venue: **Software: Practice and Experience** (Wiley, Q2);
fallback: Concurrency and Computation: P&E. Internal review assessed the paper at **76/100**
(competitive: above desk-reject band, inside major-revision territory; Q2 accept threshold ≈ 75-80).

## Context

A full internal review (2026-07-22) evaluated the paper against Q2-journal standards and found
four issue groups. Three were fixed the same day (see log below). The one remaining substantive
issue is **experimental validity**: every quantitative result was measured on a single physical
host (the two-/four-node BEAM clusters, the kind Kubernetes cluster, and the netem experiment all
share one machine). Reviewers treat single-host results as *emulation*; the objection is only
fully retired by at least one experiment on physically separate machines. The netem experiment
(RQ7) partially mitigates but only emulates the latency dimension, not the shared-CPU/memory
coupling (same cores, same L3 cache, same memory controller, package-wide thermal budget).

Score levers: ~**+4 → ~80** from item 1 alone; ~**+3-4 → ~83-85** from items 2-6 plus a final
proofread. Ceiling with the current contribution scope: ~88-90.

## Done 2026-07-22 (for the record; do not redo)

- **Pacing attribution fixed** (soundness): the operator does not implement Algorithm 1's
  `AdmitNextPod`; pacing is realised by `maxUnavailable: 1` + the blocking preStop drain.
  Now stated honestly: `paper/main.tex` §5.3 ("two implementation differences") and §5.4;
  contradicting comment in `code/k8s/app.yaml:42` reworded.
- **Staleness overclaim bounded** (soundness): "benign staleness" replaced with the sufficient
  condition — safe while backlog growth per 5 s reconcile cycle ≤ σ·ρ̂; beyond that the grace can
  under-provision until the next cycle re-patches (§5.3, grace-granularity paragraph).
- **Foundational citations added** (related work): Shapiro et al. SSS 2011 + Almeida et al.
  JPDC 2018 at the delta-CRDT definition (§2.2); Vogels CACM 2009 at the eventual-consistency
  claim (§5.1). All three DOIs verified live (doi.org resolution + DBLP/Crossref) per the house
  rule in `references.bib`. Grey-literature share now 11/31.
- **Typos fixed**: missing period before the artifact footnote (§5 opening); "without needing
  for coordination" → "without coordination" (§5.1); semicolon/colon collision in the
  eventual-consistency sentence (§5.1). Build verified: latexmk clean, zero undefined citations.
  Note: Wiley AMA `.bst` requires an `organization` field on `@inproceedings` entries.

## Done 2026-07-23 (P3–P7 pass; do not redo)

- **P3 netem jitter+loss** — confirmed complete: `k8s/netem_jitter.sh` (Gaussian / correlated 25% /
  1% loss, 5×60 samples), Table `tab:jitter` + "Fluctuating latency" paragraph in §6; netem repeat
  count now stated ("mean of 40 RTT samples"). Jensen-bias finding + smooth-latency fix included.
- **P4 noisy-load run** — `harness/noisy.exs` run (8 idle + 8 contended unthrottled drains of
  6{,}000, eight busy-loops on half the 16 cores): drain 8.2±0.4 s idle vs 36.2±2.3 s contended
  (real variance), **0 lost in all 16**, EWMA tracks ~935→~257 proc/s. Honest nuance reported in
  §7 Measurement: end-of-drain rate-EWMA (fast-tail bias) covers the next full-backlog need in only
  1/8 contended runs; the 0.5× conservative bias of RQ5 restores 8/8 (46–107 s < g_max).
  `data/results_noisy.csv`; appendix + data/README updated.
- **P5 pinning** — noisy run pins leaver/survivor VMs (all threads, `taskset -apc`) to disjoint
  8-core sets; threat §7 updated ("more careful emulation"; still labelled emulation — shared LLC/
  memory bandwidth/thermal remain).
- **P6 bibliography + proofread** — three verified peer-reviewed anchors added & cited:
  Armstrong HOPL-III 2007 (10.1145/1238844.1238850, BEAM/Erlang), Burns et al. CACM 59(5) 2016
  (10.1145/2890784, Kubernetes), Bykov et al. SoCC'11 (10.1145/2038916.2038932, replaces the
  Orleans TR cite). Grey share 11/34 (~32%). Proofread fixes: stale determinism claim aligned to the
  measured ±0.005 s / 24 ms range; preStop-vs-SIGTERM grace wording corrected (grace covers the
  whole wind-down); doubled-word scan clean; "may" purged (scientific register). Build: XeLaTeX,
  25 pp, 0 undefined.
- **P7** — engine verified: current PDF built by **XeTeX** (main.log), header comment
  accurate; cover letter fully drafted (new title, results, kubectl-based operator);
  `zenodo/freeze.sh` + metadata prep added; snapshot frozen (v1.0.0 tarball; re-frozen after the
  figure regeneration, sha256 `52b29ade…8fb4`). Author inputs resolved: funding none, license Apache-2.0
  (`code/LICENSE`), standard AI-use disclosure, ORCID Alfa `0000-0003-4425-3731`
  (verified; Alex has none — Wiley requires corresponding author only), CRediT split
  filled in `declarations/README.md`. Only remaining: manual Zenodo upload → mint DOI →
  paste into paper data-availability + declarations + zenodo.json related_identifiers.

## Remaining work, prioritized

### 1. Two-machine BEAM run (P1 — the single biggest lever, ~+4 points)

Re-run the headline experiments with leaver and survivor on **physically separate machines**
(two lab PCs on one LAN suffice; Docker optional — any topology where both BEAM nodes share one
physical host does NOT count, regardless of container/VM/netem configuration).

Steps:
- Machine B (survivor): same release/image; open TCP 4369 (epmd) + a fixed distribution port
  range (e.g. `inet_dist_listen_min/max 9100-9105`).
- Start nodes with `--name grace@<LAN-IP>` (not 127.0.0.1) and the same `--cookie`.
- Re-run `harness/run.exs` (Table 3 loads) and `harness/sweep.exs` (need sweep) unchanged.
- Update: Table 3, sweep + invariant figures, the Environment paragraph (add machine B specs +
  network), and soften the "single-host emulation" threat in §7 to "headline results replicated
  across physical machines; remaining single-host runs are X and Y".
- Expect small numeric shifts (real RTT lowers ρ); the qualitative pattern (fixed-30s loses,
  adaptive loses 0, grace tracks need) is what must hold.

### 2. k3s multi-VM Kubernetes run (P2, optional upgrade)

Tier-2 version of item 1 for the Kubernetes-side claims: 3 small cloud VMs (Hetzner/DO/GCP,
needed for hours only) + k3s; apply `code/k8s/` manifests unchanged; re-run the 3-pod rollout,
`netem.sh`, and `faults.sh`. Retires the "kind is also single-host" caveat entirely.

### 3. netem jitter + loss sweep (P3, cheap, strengthens RQ7 and the EWMA story)

`k8s/netem.sh:66` currently injects constant delay only, so ρ is flat and the EWMA is never
stressed — the α = 0.3 smoothing and the (1−α)^k lag analysis (§7) are validated only against a
stable signal. Add jitter variants, e.g.:

    tc ... netem delay 50ms 10ms distribution normal
    tc ... netem delay 50ms 10ms 25%              # bursty (correlated) jitter
    tc ... netem delay 50ms 10ms loss 0.5%

Show granted grace stays above realized need despite fluctuating RTT. Also **state the repeat
count** for the netem experiment in the paper (currently unstated).

### 4. Noisy-load variance run (P4)

The headline CI of ±0.005 s signals a fully-throttled, sterile workload. One unthrottled run
under background CPU contention (e.g. `stress-ng` at 50%) showing the EWMA still tracking and
loss staying 0 preempts the "too deterministic to be believable" objection.

### 5. Single-host hardening (P5, optional, do alongside items 3-4)

`--cpuset-cpus` to pin app and survivor containers to disjoint cores. Upgrades the emulation
from naive to careful; the paper must still label it emulation (shared L3/memory bandwidth/
thermal budget cannot be separated on one host — that is why item 1 exists).

### 6. Bibliography + proofread pass (P6)

- Swap 2-3 more `@misc` doc-cites for peer-reviewed equivalents where they exist (grey share
  still 35%).
- One cold end-to-end proofread of all 24 pages: the recent editing passes fixed spots as they
  were touched; expect 3-5 more small artifacts elsewhere.
- House rule reminder: every new bib entry needs a verified DOI/URL (see `references.bib` header).

### 7. Submission prep (P7, before upload)

- **Engine mismatch**: `main.tex` header says the Wiley NJDv5 class requires **XeLaTeX**
  (`latexmk -xelatex`), but the current PDF is built with **pdfLaTeX** (verified via `main.log`).
  Either the header comment is stale or the submitted PDF has wrong fonts — build once with
  XeLaTeX, diff the output, and confirm SP&E's requirement.
- Confirm citation style with SP&E (class option currently `AMA`).
- Fill `\received/\revised/\accepted` dates, ORCIDs, data-availability statement (Zenodo DOI),
  funding statement, cover letter.
- Freeze the Zenodo snapshot so `zenodo/` matches the submitted code exactly.

## Not in scope for this revision (next-paper material)

- True per-pod grace via the Kubernetes 1.25+ delete-call override (§5.3 sketches it).
- Second runtime realisation (Akka/Orleans probe + hook per the §8 porting recipe).
- Sharded/partitioned registry to raise the per-node handoff ceiling (RQ6).
