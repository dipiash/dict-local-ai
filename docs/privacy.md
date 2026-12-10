# Privacy and local data

Speech recognition and diarization run on the Mac. Model installation contacts Hugging Face; source builds retrieve dependencies and development tools. There is no application telemetry service. Local diagnostic logs can contain operational metadata and errors; review them before sharing. The support-bundle command creates an allowlisted, redacted preview and requires confirmation before packaging.

At startup, eligible closed session logs are retained for up to 30 days within a 128 MiB budget. Potentially active sessions and unrelated files are not removed by this cleanup. Each new running session rotates its active file at 2 MiB and retains up to seven previous segments. The current log path remains stable; oldest segments are removed first, and failed writes are reported rather than silently extending the limit. These limits apply to eligible session logs, not development reports or all diagnostic files. Support previews have separate input limits and may report truncated or skipped inputs; inspect the preview before sharing.

## Storage and permissions

Application data is under `~/Library/Application Support/Dict Local AI/`, logs are under `~/Library/Logs/Dict Local AI/`, and preferences use macOS storage. History may contain text and mono 16 kHz Apple Lossless audio from dictation, meetings and imported files. History text and audio are retained for 30 days by default; review Storage settings for retention and audio options. Deleting a record removes its app-owned audio; imported source files and explicit exports remain under user control. Logs have separate storage. Clipboard fallback places recognized text in the system pasteboard, which other authorized applications or system clipboard features may access.

Dictation uses microphone permission; system-wide shortcuts and insertion use Accessibility; meetings use system-audio permission. Screen image capture is not required. Normal updates preserve user data and permission grants. Explicit purge is destructive and requires confirmation. Deletion does not guarantee immediate physical erasure from SSDs, snapshots, journals or external backups.

## Voice profiles

Enrollment from files or eligible History speakers requires an intentional selection and recorded consent. The app validates the sample and stores an encrypted voice embedding with consent and source metadata. Names and sample metadata (including consent, source, duration and timestamps) are unencrypted. The storage layer has no separate copy of the source audio or its original path.

The `People/` directory is separate from transcript history. Voice embeddings use AES-256-GCM; the key is stored in the user's login Keychain, not in the data directory or synced to iCloud. The application retrieves it through Apple's `/usr/bin/security` utility. This is not process-level isolation: another process with equivalent user access may be able to retrieve the key without prompting. Administrator access, pre-existing copies and Keychain backup/restore behavior are outside this protection. Time Machine excludes `People/`; restoring a Mac may require enrollment again.

Names are suggested by default and do not enter exports unless accepted. Automatic naming is an explicit opt-in, not a guarantee of correct identity. Matching uses the configured cosine threshold and margin (0.60 and 0.05); these are decision scores, not probabilities. Manual assignments and rejections take priority. New records can be matched in the background; existing records are matched only on explicit re-identification. Changing the setting does not silently rewrite old names. Matching leaves the stored words and timestamps unchanged.

Deleting a profile, revoking an enrollment sample or deleting all voice data removes associated stored vectors and links according to the selected operation. Earlier exports, History audio, APFS snapshots and backups may remain. Fingerprints, profile IDs and matching scores are excluded from diagnostic exports. See [ADR: local voice profiles](adr/0004-voice-profiles-privacy-and-storage.md).

## Optional hooks

Hooks are disabled initially. If enabled, configured programs receive text or transcript data on standard input. Writes are restricted to a temporary directory, and network access requires an explicit option for that hook. Programs may still read other files accessible to the current user. See [Hooks](hooks.md).

## Optional MCP interface

MCP is disabled initially. Enabled clients can receive transcription output over standard input and output and may forward it to other services. The interface does not expose stored voice profiles. See [MCP](mcp.md).
