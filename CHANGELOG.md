# Changelog

## Unreleased — initial public source release

- Local dictation, file transcription and meeting transcription using Parakeet Ultra and Nemotron 3.
- Native workspace navigation through AppRouter, local SQLite history and TXT/JSON export.
- Cross-application clipboard-based insertion and a branded drag-to-Applications DMG.
- User-configurable hooks for dictation, meetings and files, disabled by default and sandboxed with network access denied unless explicitly allowed; see `docs/hooks.md`.
- Opt-in local stdio MCP server (`DictLocalAI --mcp`) for file transcription requests from AI clients; see `docs/mcp.md`.
- People: voice samples from audio files, speaker suggestions in History, "Re-match history", and an optional "Name speakers automatically" mode (off by default). One rule makes your microphone voice "me" at the end of a meeting, for a new dictation and on re-match.
- An unlabeled interval of up to 2 s between turns from the same speaker inherits that speaker in new meetings and files; the microphone track of a meeting does not use this rule.
- Source tree organized by feature/platform areas; private experimental data and obsolete model-installation paths excluded.

A release tag will be created only after the native acceptance and publication checks are complete.
