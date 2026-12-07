# Evaluation and regression checks

Use the same inputs and pinned model revisions when evaluating a change. Keep recordings, transcripts, real identifiers, biometric vectors, dataset manifests and all reports outside version control. Synthetic checks establish reproducibility, not real-world model quality.

## Recognition and timing

```sh
task bench:synthetic
task bench:synthetic -- --split test
task bench:synthetic -- --perturb 5
task bench:timing
```

The synthetic generator uses macOS speech synthesis with fixed profiles and seeds, and produces reference text and RTTM labels. Use identical generated audio for paired comparisons. Input, reference, specification and build hashes identify the run. Synthetic voices can share an engine voice between splits; they do not establish independence of real speakers.

WER uses NFC, case folding, punctuation removal and word-level edit distance. DER uses speaker-time errors with an explicitly stated collar and overlap policy. Transcript-segment DER is a different quantity from diarizer-interval DER. Timing checks estimate phrase edges and drift; synthesizer hints are not independent within-phrase ground truth. Report coverage and exclusions separately from scores.

## Bundled enrollment model and synthetic parity

```sh
task bench:silero-coreml -- check
task bench:silero-coreml -- prepare
python3 scripts/evaluation/voice_gate_v2_bench.py parity --fixture /path/to/local-gate-fixture.json
python3 scripts/evaluation/voice_match_bench.py parity --fixture /path/to/local-match-fixture.json
```

Build the synthetic and timing corpora before preparing VAD parity audio. The conversion tool verifies the pinned Silero wheel, ONNX reference and compiled Core ML model. Full parity requires `--expected-inputs /path/to/local-manifest.json`, with a positive count and SHA-256 digest of sorted ID/audio-hash pairs for each of the `synthetic`, `long` and `commonvoice` groups. Supply the reference configurations in the local `vad/frozen-protocol.json`; without these inputs the run is diagnostic only. Never commit either manifest. Optional locally supplied audio for parity lives in the cache's `local-parity-audio/` directory; it is never part of a source release. The conversion and reference tools do not add an ASR VAD gate. The enrollment and matching fixture generators use deterministic synthetic vectors and do not require personal voice samples.

Production recognition skips digital-zero windows. Enrollment uses Silero 6.3, the medoid-consensus gate and WeSpeaker ResNet34-LM embeddings. Nemotron supplies clusters rather than identity labels. Preserve text and time alignment when changing speaker assignments. See [Models](models.md) and [Privacy](privacy.md).

## Independent quality evaluation

Use the [corpus validator](../scripts/evaluation/quality/CORPUS.md) and [matched recognition and identity evaluation](../scripts/evaluation/quality/QUALITY-GATE.md) for independently annotated, authorized recordings. Freeze annotation policy and thresholds before holdout; split by speaker, session and source. Report identity accuracy, unknown-speaker false assignments, coverage, uncertainty, WER and DER separately. Do not equate synthetic scores with production accuracy.

`--export-recognition-report` can export existing recognition data without running the recognizer again. Reports may contain transcript content. The CLI's profile-matching diagnostic input may contain biometric vectors. Keep these local and outside Git. Only reusable evaluation code, schemas, protocols and synthetic fixtures belong in version control.
