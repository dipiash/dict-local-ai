# Dict Local AI

On-device speech transcription for Apple Silicon Macs. Dict Local AI uses SwiftUI and Core ML to turn speech into text without a cloud recognition service. The interface supports English and Russian and follows the macOS language preference, falling back to English.

## What the app does

- Dictate using configurable hold-to-talk and hands-free shortcuts. Text is inserted into the focused editor or copied to the clipboard when insertion is unavailable.
- Transcribe audio files of up to three hours, with optional speaker labels, approximate timestamps and TXT/JSON export. MP4, MOV and M4V files use their first enabled audio track; files without usable audio fail with an explanation.
- Record system audio and a separate microphone track for meetings. Local history is updated incrementally and can be exported.
- Optionally enroll consenting speakers under Settings → People, using a file, selected audio range or History. Voice embeddings are encrypted. The app suggests names by default; automatic naming is opt-in. See [Privacy](docs/privacy.md) for limitations.
- Use one native workspace with local SQLite history and diagnostic logging. There is no application telemetry service.
- Optionally use [hooks](docs/hooks.md) and [MCP](docs/mcp.md) for local integrations. Both are off by default; external clients or user-configured hooks can transfer text outside the Mac.

## Build and install

An Apple Silicon Mac with macOS 15 or later, Xcode with Swift 6 (Swift 6.2 for development and CI), Python 3.11+ and [Task](https://taskfile.dev/) is required. Install Task with `brew install go-task`, then run in the source checkout:

```sh
task setup
task signing:setup
task check
task install
```

Configure a persistent Keychain signing identity as explained by `task signing:setup`; an existing valid Apple Development identity may also be used. The development app is installed under `~/Applications`. Close running copies before installing or updating, and keep only one installed copy. `task run` opens it without rebuilding.

Install Parakeet Ultra and Nemotron 3 in Settings → Models. The voice-profile model is installed when needed, and the Silero VAD model is bundled. Downloads require connectivity; recognition then runs locally. Grant microphone, Accessibility and system-audio permissions only for the features you use.

`task check` runs lint and regular Python and Swift tests; native desktop checks are separate (`task test:ui`). `task dmg` creates the local installer in `dist/`. A local signing identity is not a public distribution certificate. Public binaries require Developer ID signing and notarization; the standard GitHub release workflow creates a source-only draft. See the [development guide](docs/development.md).

## Documentation

- [Architecture](ARCHITECTURE.md) and [architecture decisions](docs/adr/)
- [Development](docs/development.md), [testing](docs/testing.md), [release process](docs/releasing.md)
- [Models](docs/models.md), [privacy](docs/privacy.md), [troubleshooting](docs/troubleshooting.md)
- [Design system](docs/design.md), [evaluation](benchmarks/README.md)
- [Contributing](CONTRIBUTING.md), [security](SECURITY.md), [changelog](CHANGELOG.md)

## Licensing

The application source is licensed under MIT. Separate terms apply to third-party dependencies, assets and model weights; see [Third-party notices](THIRD_PARTY_NOTICES.md). The bundled Silero model is the only model weight included with the source distribution. User recordings, transcripts, biometric data, logs, certificates and generated evaluation data are not distributed.
