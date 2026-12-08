# MCP server

Compatible MCP clients can request transcription of audio or video files. The application exposes MCP (Model Context Protocol) through stdio: the client starts the app binary with `--mcp` and communicates over stdin and stdout; no listening port is opened. Recognition is performed locally, while the resulting text is returned to the MCP client, which may send it to its own provider, and to your hooks when they are on (a hook with network access can send it on).

MCP access is disabled by default; enable **Settings → MCP → Allow MCP clients**.

## Set up a client

Settings → MCP provides a client configuration containing the application binary path and a **Copy** button. For Claude Code, put it in `.mcp.json` of a project (or add it with `claude mcp add`):

```json
{
  "mcpServers": {
    "dict-local-ai": {
      "command": "/Applications/Dict Local AI.app/Contents/MacOS/DictLocalAI",
      "args": ["--mcp"]
    }
  }
}
```

Cursor uses the same `mcpServers` block in `~/.cursor/mcp.json`. The GUI does not have to be open: the client starts a separate `--mcp` process. The process reads the same settings as the app (and `DICT_DATA_DIR`, when it is set), and checks the enable switch for every request.

## Tools

| Tool              | Arguments                                       | Result                                                                                              |
| ----------------- | ----------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| `transcribe_file` | `path`: absolute path of an audio or video file | `text`, `duration` (seconds), `segments` (`start`, `end`, `speaker`, `text`, `channel`), `warnings` |
| `status`          | none                                            | `version`, `models_ready`, `mcp_enabled`                                                            |

`transcribe_file` uses the same implementation as `DictLocalAI --recognize-audio <file> --recognition-mode file` (`RecognitionCommandRunner.runFile`): the same models, the same speaker search, and the same MP4/MOV support. The segments are the `segments` of the CLI JSON report. Application directory paths are excluded from responses. When hooks are on (Settings → Hooks), a finished file sends `file.transcribed` to them, as the CLI does; see [hooks.md](hooks.md).

MCP intentionally exposes neither History, People, voice data nor dictation controls. Connected clients must not receive people’s names, voice fingerprints or past records. So `transcribe_file` never puts a People name on a speaker; the speakers stay `1`, `2`, … as in the CLI without `--match-profiles`.

A finished file sends `file.transcribed` to the hooks only when Settings → Hooks is on. With a hook that has `"network": true`, the hook may transfer transcript content off the Mac.

## Errors

Tool failures return `isError: true` with a predefined message. Neither file paths nor transcript excerpts are included.

- MCP is off: `MCP access is turned off in Dict Local AI. …`. While it is off, `tools/list` is empty.
- `The path must be absolute.`, `The file does not exist.`.
- File errors that the app shows with its own text (no sound in a video, a protected video, a file that cannot be decoded). Any other error of reading or recognizing becomes `The file could not be read or recognized.`.
- Models: a model that is not installed or does not load gives `The speech models are not ready. …`.
- Busy: the app is in dictation, a meeting or a file run, or another transcription (also of another MCP process) is running. The server returns immediately; retry later.

Unrecognized methods or tools and invalid parameter shapes (an `id` that is not a string or a number, `params` or `arguments` that are not objects) return JSON-RPC protocol errors. JSON-array batch requests are unsupported.

## Long files and cancellation

The server continues reading input during transcription: `ping`, `tools/list` and `status` are answered at once, and a second `transcribe_file` gets `busy` at once. Messages are parsed and validated in input-line order. `notifications/cancelled` with the `requestId` of the running `transcribe_file` stops the run: the recognition stops, no hook starts after that (checks stand before the models load, after the recognition and before every hook), a running hook is stopped, and the lock is kept until all of it stopped. Cancelled requests receive no response. A cancellation that comes in the same block as its request may arrive after the work has begun; the checks above still keep it from reaching the hooks. If the client closes stdin, a running transcription is cancelled the same way, and the server waits at most 5 s for it. The length of the file is read off the main thread, so slow disk I/O does not block `ping`, cancellation or EOF handling. A line longer than 1 MB is skipped without being kept (the client gets a parse error), and at most 16 messages wait, to bound memory under heavy input.

## Running with the app

The app and the `--mcp` process are separate processes, each with its own copy of the models. Two data-directory lock files using `flock` coordinate access. The OS releases the locks when their owning process exits, including after a crash.

- `app-active.lock`: the app holds it throughout dictation, meeting recording or file processing. MCP only takes it for a moment, to look; the app takes it off the main thread and waits for that moment to pass, so the app always gets it for its whole mode.
- `busy.lock`: an MCP transcription holds it for its entire lifetime, until the recognition and the hooks have stopped.
- `transcribe_file` requires both locks and does not wait: if the app is in a mode or another transcription runs, the answer is `busy` at once.
- If you start dictation while an MCP transcription runs, the app starts anyway (dictation goes first) and writes `[mcp] overlap` to the log. Both then run at once: more memory, and the Neural Engine is shared. The app is not blocked. When that transcription ends, a new MCP request still gets `busy` until the dictation ends.

## Log

Every call records one session-log entry: `[mcp] call tool=<transcribe_file|status|unknown> ms=<duration> result=<ok|disabled|busy|bad_arguments|failed|invalid|cancelled>`. Paths and transcript content are excluded.

## Protocol

The server negotiates the protocol using the `initialize` handshake and answers with the client's protocol version when it is one of 2025-11-25, 2025-06-18 or 2024-11-05, and with 2025-11-25 otherwise. It implements `initialize`, `ping`, `tools/list`, `tools/call` and the cancellation notification. 2025-03-26 is unsupported because that revision requires batching. It does not implement the stateless `server/discover` of the 2026-07-28 revision: a client that probes with it gets "method not found" and falls back to `initialize`.
