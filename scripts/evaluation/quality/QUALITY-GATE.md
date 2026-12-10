# Independent recognition and speaker identity evaluation

Scope: evaluation protocol and scoring implementation. The tools require a locally supplied, independently annotated corpus. Synthetic tool tests do not establish recognition quality.

## Corpus

Evaluate consented real recordings with disjoint speakers and sessions across calibration and holdout. Enroll known holdout speakers from separate sessions using the same model revision; the gallery must exclude unknown holdout speakers. Private samples must stay outside version control. Keep a locally stored manifest with consent status, withdrawal process, pseudonymous IDs, language, acoustic condition, microphone/system track, session, split, annotation version, hashes and duration. Establish reference labels through independent human annotation and adjudication. Include RU, EN, code-switching, technical words, continuous speech, long pauses, overlaps, similar voices, Q&A, echo and long sessions. Treat real speaker identity and diarization cluster labels as distinct targets.

Assess annotation quality in a pilot, then preregister sample sizes, strata and decision criteria. For unknown false acceptance, a zero-error result on 20 probes is not evidence of ≤1%. Even 0/400 independent probes only gives an approximate two-sided Wilson upper limit of 0.95%; multiple correlated probes from the same person/session do not count as independent. Require adequate independent speakers/sessions and cluster-aware confidence bounds. Freeze thresholds before examining holdout results.

## Identity input (`score_people.py`)

Local JSON array of records: `probe_id`, `split` (calibration/holdout), `speaker` (pseudonymous ground truth), `session`, `stratum`, `known` (boolean), `predicted` (pseudonymous identity or null for unknown/rejected), `enrollment_session` (required for known). Optional pre-normalized arrays `reference_words`, `baseline_words`, `candidate_words` for identical audio. Fix and document tokenization in advance; preserve a consistent policy for technical symbols. The tool detects duplicate probe IDs and speaker/session overlap across splits. Gallery membership and consent still require independent verification. Known correct rate uses all known probes, including rejected; false accept rate uses all unknown probes; coverage counts all non-null assignments. Report incorrect assignments of known speakers separately from rejections.

## DER input (`score_der.py`)

Local JSON array with each recording containing `recording_id`, `duration` seconds, `reference` and `hypothesis` arrays of `{start, end, speaker}`. Use a shared timeline for all intervals, with reference annotation covering silence as well as speech. Split tracks appropriately; do not use selected-only regions as complete ground truth. Scorer uses zero collar, overlap-inclusive DER, globally optimal one-to-one speaker mapping per recording (up to 16 labels on each side), aggregate speaker-time numerator/denominator. DER evaluates clusters rather than identity labels; measure identity separately. Use identical recordings for baseline and candidate, and cross-check results with an established independent scorer before release. Report miss, false alarm and confusion separately. Record collar/overlap policy explicitly if using an external scorer.

Label counts and excess/missing hypothesis labels are reported per recording and summed across recordings. Split/merge diagnostics count labels overlapping more than one opposing label during intervals with exactly one active reference and one active hypothesis speaker. Any positive duration counts, including brief boundary errors. These diagnostics are not speaker identities, do not establish causes of fragmentation, and are not release thresholds. Review them alongside DER and independent annotations; treat unassigned words and identity rejections separately.

## Gates

- Preliminary speaker identity targets: known correct ≥95%, unknown false accept ≤1%; separately report coverage, subgroup performance, confidence intervals, false known assignments and rejects. Point estimates alone cannot authorize release. Row-level Wilson intervals are diagnostic only; independent cluster-aware bounds and representative holdout are required.
- Identity-only postprocessing must preserve ASR words, timestamps and speaker-cluster boundaries; test exact equality and no WER/DER regression. For inference changes, pre-register non-inferiority margins before holdout; no arbitrary threshold assigned here. Record WER/CER, DER, missing and duplicated words, first/interior/final timestamp error, RTF, p95, peak memory and model/runtime versions. Distinguish sample selection from algorithm failure.
- People enrollment: For range selection, use existing player and one source of truth for time. Validate finite 0 ≤ start < end ≤ duration, exact selected audio without silent widening, reject unsuitable quality/multiple speakers, cancel without persisting vectors or raw audio, preserve existing file/history paths and manual assignments. UI RU/EN, tests for invalid ranges, boundaries, cancellation and deletion; no new microphone enrollment. Do not change accepted design without evidence.
- Privacy: explicit consent, deletion, no embeddings/recordings in logs/export, encryption at rest and Keychain limits, auto opt-in, no People/history exposed by MCP. Review hook network and subprocess controls. Real meeting with speaker echo and own voice, live dictation and fresh History require native tests.
- Release decision remains NO-GO for unproven automatic identity quality; keep existing explicit opt-in behavior subject to independent review, do not enable by default. Thresholds, corpus, test outcomes and reviewer decision must be recorded before closing the issue.

## Matched evaluation

`evaluate_gate.py` additionally cross-checks each identity probe's `recording_id`, split, session, speaker, known status, prediction and enrollment session against the corpus manifest and split-specific enrollment gallery. DER baseline and candidate must cover all the same holdout evaluation recording IDs and use identical durations and ground truth. Report includes WER probe coverage, exact equality of scored baseline/candidate word arrays and DER delta. Word equality does not prove timestamp/cluster invariants; those remain separate app tests. Independent real-world evidence, cluster-aware intervals and external review are still required; the combined tool never sets a release gate to PASS.

```sh
python3 evaluate_gate.py /private/manifest.json /private/probes.json /private/baseline-der.json /private/candidate-der.json --audio-root /private/audio --out /private/evaluation.json
```
