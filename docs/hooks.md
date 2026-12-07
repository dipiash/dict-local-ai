# Hooks

Hooks are user-configured programs. The app invokes them after dictation, meeting recording or file processing finishes and supplies text via stdin. A `dictation.before_insert` hook may also transform text before insertion.

Hooks are disabled by default; execution requires enabling **Settings → Hooks → Run hooks**.

## The file

Settings → Hooks → **Open hooks.json** initializes a missing `hooks.json` with an empty list and opens the file in the default text editor (TextEdit unless you changed it). The configuration is located in the application data directory (`~/Library/Application Support/Dict Local AI/`, or `DICT_DATA_DIR` when it is set). Configuration is reloaded for every event, so edits do not require restarting the app.

```json
{
  "hooks": [
    {
      "event": "dictation.before_insert",
      "command": "/path/to/local-hooks/dict-fix-text.sh",
      "args": ["--lang", "en"],
      "timeoutSeconds": 2,
      "network": false,
      "enabled": true
    },
    {
      "event": "meeting.saved",
      "command": "/path/to/local-hooks/dict-after-meeting.sh",
      "timeoutSeconds": 30,
      "network": true
    }
  ]
}
```

| Field            | Meaning                                                                                          |
| ---------------- | ------------------------------------------------------------------------------------------------ |
| `event`          | One of the four events below.                                                                    |
| `command`        | Absolute path of an executable file. No shell reads it, so there is no `~`, no `$VAR`, no pipes. |
| `args`           | Optional list of arguments. Each one is passed as it is.                                         |
| `timeoutSeconds` | Optional. Above 0 and not above the limit of the event. Default: the limit.                      |
| `network`        | Optional, default `false`. `true` lets this hook use the network.                                |
| `enabled`        | Optional, default `true`.                                                                        |

If the file is not valid JSON, has an unknown event, a relative `command` or a timeout above the limit, execution is blocked and Settings displays the error. An absent configuration runs no hooks.

## Events

| Event                     | When                                                                                                    | Timeout limit | Output             |
| ------------------------- | ------------------------------------------------------------------------------------------------------- | ------------- | ------------------ |
| `dictation.before_insert` | The text is ready and is about to be pasted.                                                            | 4 s           | Replaces the text. |
| `dictation.inserted`      | The text was pasted (or a paste was requested).                                                         | 30 s          | Ignored.           |
| `meeting.saved`           | A meeting ended normally and the final write of its record was confirmed (not sent after a save error). | 30 s          | Ignored.           |
| `file.transcribed`        | A file was transcribed (also with warnings).                                                            | 30 s          | Ignored.           |

Before each invocation, the enable switch and configuration are revalidated, and once more at the moment the process starts, under the lock that the switch change also takes. If disabled, cancelled or expired by that point, the invocation launches no process and transfers no text. A configuration is considered changed if its device, inode, size or nanosecond change time no longer matches the version loaded for that invocation: launch is skipped and the following event reloads the file. The queue contains only events with enabled hooks. When the file was not read yet, or changed after the last read, it is read first (off the main thread), and the event takes a place only after that. A hook that you switch off, disable or edit while earlier hooks or queued notifications are still running does not start, and a result of the old file is not shown as a failure of the new one. The queue holds up to eight pending notifications; additional entries are discarded and logged as `dropped`. The file must be smaller than 256 KB.

Hooks for the same event execute sequentially in configuration order. For `dictation.before_insert` each hook passes its output as the next hook’s `text`. Other event types execute hooks asynchronously: saving and the next file are not delayed, and notifications run in a queue, one hook at a time.

### `dictation.before_insert` rules

- Return the replacement text via stdout. Leading and trailing whitespace is trimmed.
- Insertion falls back to the original text if a hook times out, exits with a non-zero code, prints nothing (or only spaces), prints more than 1 MB, or prints bytes that are not UTF-8. Remaining hooks are skipped. Logs record the failure reason, not the content.
- The recognized text remains in History; only inserted text is transformed.
- All hooks for this event have a shared four-second deadline, counted from the moment the app starts to process the event (before the file is read), measured using a monotonic clock. Each hook receives only the remaining time budget. The time is checked before a hook starts and again before its output is accepted: output received after the deadline is discarded. The deadline is also checked at the moment of the start and before the first byte is written to the hook. When the time is used up, the original text is pasted and the log gets `chain_timeout` (or `timeout` when the hook's own timeout was first). The paste never waits longer than the deadline plus 0.1 s, also when the file is read slowly or the stop of a process takes long: the log gets `chain_timeout` with the event, and the stop and the cleanup go on in the background.
- The panel remains in the processing state during hook execution. Cancellation or interruption stops the active hook and prevents insertion of its output.

## What a hook receives

One JSON document on stdin, then stdin is closed:

```json
{
  "schemaVersion": 1,
  "event": "meeting.saved",
  "mode": "meeting",
  "time": "2000-01-01T00:00:00Z",
  "durationSeconds": 1834.5,
  "text": "First sentence. Second sentence.",
  "transcript": { "...": "the same JSON as Export → JSON" }
}
```

- `text` is the text of the event. For `dictation.before_insert` after another hook, it is that hook's output.
- `transcript` matches the JSON export format exactly: segments with times, speaker ids and channel, speaker names you set, and the source name. Audio paths, voice fingerprints and People profiles are excluded. A name appears only if the export already shows it (RFD 0004).
- `mode` is `dictation`, `meeting` or `file`.

Additional fields may be introduced without changing `schemaVersion`; consumers should read only the fields they need.

## How a hook is run

- Commands are launched through `/usr/bin/sandbox-exec` with a profile. If the utility is unavailable, execution is blocked.
- **Network:** denied unless the hook has `"network": true`.
- **Files:** the hook can read files (like any program you run) but can write only in its own temporary work folder. This directory is the working directory and is removed after execution.
- **Environment:** only `PATH` (`/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin`), `HOME` and `LANG`. Application-specific variables, including `DICT_DATA_DIR`, are not inherited.
- **Limits:**
  - Time: the timeout. The hook and every process it started (found through its process group and through the parent chain, also a child that started a new session) are killed with SIGKILL. The tree is listed before anything is killed. A process is listed only if it is in the process group of the hook (held by the hook that is not reaped yet), or if its parent is a process that was already confirmed and it started no earlier than that parent; its start time is read in the same step. Before a signal goes to one process, its start time and its parent or group are checked again. The group of the hook is killed with `killpg`. The hook itself is not reaped until the cleanup ends. The cleanup waits at most 1 second (monotonic clock) for the killed hook; a hook that did not end in time is reaped later by a background thread, so it does not stay a zombie. If processes are still there, the log gets `cleanup_incomplete`. The tree is also cleaned when the hook ends by itself, so a background child does not stay.
  - CPU time (`ulimit -t`): the timeout plus one second. File size (`ulimit -f`): 32 MB per file. No core files. The command starts only if all three limits were set. The wrapper tells a failure on a separate channel (descriptor 3, closed before the command starts), so every exit code of the hook, also 197, is the hook's own. When a limit cannot be set, the hook is not started and Settings shows the error.
  - Memory: 512 MB of resident memory in total for the hook and all processes of its tree. macOS has no working memory limit (`setrlimit` with `RLIMIT_AS`, `RLIMIT_DATA` or `RLIMIT_RSS` returns an error), so the app adds up the size of the tree every 50 ms and kills the whole tree above the limit. A program can allocate quickly between two checks.
  - Output: 1 MB for `dictation.before_insert`.
- stderr is discarded.
- A hook never runs on the main thread.

Remaining limitations: between the last check of one process and the signal to it there is a short window in which that process can end and its id can be given to another process; macOS has no handle for a process that closes it, so this window stays (the check shrinks it, it does not close it). A process that leaves the process group and the parent chain, which means a daemon whose parent has already ended, is not found, so the app cannot stop it or count its memory. Do not launch daemon processes from hooks.

Also: a hook can read any file your user can read, including the app data folder. The sandbox restricts writes and networking, not file reads. Configure trusted executables only. `sandbox-exec` is deprecated by Apple but still works on macOS 15 and later.

## Logs

Logs and support bundles include one entry per invocation: event, hook index (position in the file, from 0), exit code, duration in ms, size of the output in bytes and a reason (`none`, `timeout`, `exit_code`, `empty_output`, `output_too_large`, `invalid_output`, `memory_limit`, `limits_failed`, `chain_timeout`, `cancelled`, `command_unavailable`, `sandbox_unavailable`, `launch_failed`). Command names, arguments, paths and transcript content are excluded. Settings displays each hook’s most recent failure without transcript content.

```
[hooks] run event=dictation.before_insert index=0 exit=0 ms=38 bytes=27 reason=none
```

## Example script

`/path/to/local-hooks/dict-fix-text.sh` (run `chmod +x` on it). It reads the JSON with `/usr/bin/python3` and replaces a word:

```sh
#!/bin/sh
/usr/bin/python3 -c '
import json, sys
event = json.load(sys.stdin)
print(event["text"].replace("teh", "the"))
'
```

A `meeting.saved` hook that sends the text to your own server needs `"network": true`:

```sh
#!/bin/sh
/usr/bin/curl -sS --max-time 20 -X POST --data-binary @- https://example.com/notes
```

Test the script in isolation (this does not exercise the application’s execution restrictions):

```sh
echo '{"schemaVersion":1,"event":"dictation.before_insert","mode":"dictation","text":"teh test","durationSeconds":1}' | /path/to/local-hooks/dict-fix-text.sh
```

GUI and CLI share the same implementation. `DictLocalAI --recognize-audio … --recognition-mode file` sends `file.transcribed` for the finished file when hooks are on (same switch and same `hooks.json`), builds the same record as the app's file queue, and exits after the hooks ended (a file transcribed through the [MCP server](mcp.md) sends the same event, and the text then goes to the MCP client too); every hook still has its own timeout. A direct run of a script has no sandbox, no limits and your full environment, so the network and writes work there even when the app would block them. To see how the app runs a hook, turn on Settings → Hooks, add the hook to `hooks.json` and trigger the event. The log line shows the result, and Settings shows the last failure.
