# ADR 0004 — On-device speaker profiles

## Context and decision

Diarization separates speaker clusters; it does not establish a person's identity. Support optional voice profiles stored locally, with multiple consented enrollment samples per person. The application uses WeSpeaker ResNet34-LM Core ML embeddings, Silero VAD 6.3 and a medoid-consensus sample-quality rule. Profiles are suggested by default; automatic naming requires explicit consent through settings. Manual assignments and rejections override automatic decisions. Leave uncertain matches unnamed. Cosine similarity is not a probability.

## Data lifecycle and trust boundary

Persist profiles separately from history, and encrypt embeddings at rest with AES-256-GCM. Names and operational metadata are not encrypted. Store the key in the login Keychain; access via the system security utility does not provide isolation from other processes with equivalent user access. Exclude the People directory from Time Machine backups and restrict filesystem permissions. Do not retain a separate enrollment audio copy. Record consent, support revocation and deletion, and maintain link/version consistency. Removal does not guarantee physical erasure from SSDs, snapshots or external backups. Do not export vectors or profile identifiers through transcript exports, MCP or support bundles.

## Processing invariants

Validate model identity and version before matching. Keep microphone and system-audio speaker slots distinct. Apply the same self-label rule to new dictation, meetings and explicit history re-identification. When a self profile exists, a microphone cluster must match it; otherwise a lone microphone speaker may qualify. Identity changes must preserve words, timestamps and manual corrections. See [Privacy](../privacy.md) for user-facing behavior.

## Verification

Use synthetic parity tests and independent, consented evaluation data stored outside version control. Keep calibration and holdout separated by speaker and session, and measure identity separately from diarization. Review unknown-speaker false assignments, coverage and uncertainty before expanding automation. Confirm model licensing, key behavior under signed updates, backup exclusion and deletion/recovery. Review applicable biometric-data obligations before distribution. This decision describes the implementation and its limitations, not a legal compliance or accuracy certification.
