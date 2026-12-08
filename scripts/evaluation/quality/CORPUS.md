# Corpus manifest validation

`corpus_manifest.py` validates JSON manifests using schema version 1. Entries require authorized audio, declared annotation review, distinct pseudonymous identifiers and SHA-256 digests. Evaluation recordings are required in each split (calibration and holdout). The splits must not share speaker or session IDs. Enrollment recordings must contain one speaker. Identical hashes cause validation to fail; transformed duplicates must be checked independently. The validator does not authenticate consent, annotation correctness or real speaker identity. Keep actual recordings and their manifests outside version control.

```sh
python3 corpus_manifest.py /private/manifest.json --audio-root /private/audio --out /private/manifest-report.json
```

Each record in `recordings` has:

| Field                                      | Contract                                                           |
| ------------------------------------------ | ------------------------------------------------------------------ |
| `recording_id`, `session`                  | Unique recording ID, pseudonymous session ID                       |
| `speakers`                                 | Nonempty unique pseudonymous IDs                                   |
| `split`                                    | `calibration` or `holdout`                                         |
| `role`                                     | `enrollment` or `evaluation`                                       |
| `kind`                                     | `real` or `synthetic`                                              |
| `consent_confirmed`, `annotation_reviewed` | Must explicitly be `true`; these are declarations, not proof       |
| `annotation_version`                       | Frozen version ID                                                  |
| `language`                                 | `ru`, `en`, `mixed`, `other`                                       |
| `condition`                                | Pseudonymous condition ID                                          |
| `duration`                                 | Finite positive seconds                                            |
| `audio_sha256`                             | Lowercase hex SHA-256, 64 characters                               |
| `audio_file`                               | Relative path under audio root; required when verifying file bytes |

Top-level `schema_version` is `1`. Optional file-content validation rejects path traversal, symbolic links, absent files and digest mismatches. The tool neither copies nor publishes audio. A real independent corpus still needs consent/withdrawal records, frozen annotation policy, representative languages and acoustic conditions, and sufficient independent speaker/session clusters. Synthetic tests verify validator behavior only. Valid metadata does not establish model quality.
