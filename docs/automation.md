# Automation

noctty exposes a local, current-user command-line automation surface over
the running Windows instance. It provides versioned JSON state, explicit
targets, and stable exit codes for PowerShell and other scripts.

## PowerShell quick start

```powershell
noctty +list-windows | ConvertFrom-Json

$state = noctty +list-windows --class=work | ConvertFrom-Json
$pane = $state.windows[0].tabs[0].panes[0]
noctty +focus --class=work --surface-id=$($pane.surface_id)
noctty +send-text --class=work --surface-id=$($pane.surface_id) 'git status'
```

`+send-text` does not append Enter. Check `$LASTEXITCODE` after a command
when failure handling matters.

## Verbs

Every verb accepts `--class=<name>` and `--timeout=<ms>`. The class selects
an instance namespace. The timeout sets how long a request may remain unclaimed
after connection, accepts `0..10000`, and defaults to `10000` milliseconds; it
does not extend the server's fixed 10-second bound or change connection and wire
I/O limits. Claimed work may keep the CLI waiting beyond that timeout so the
caller receives its actual outcome instead of an ambiguous failure. There is no
separate post-claim deadline; the final server result or a pipe disconnect ends
that wait.
Deadline-capable request kinds 9 through 15 carry that caller deadline as an
absolute system-uptime tick. The app thread atomically claims only unexpired
requests; if the deadline wins first, queued work is cancelled and cannot run
later. Equality permits the documented zero-timeout one-attempt poll. Once
work is claimed by the deadline, the server waits for and reports its actual
outcome instead of returning an ambiguous timeout. After sending a deadline-
capable request, the client leaves the pipe open for that server-authoritative
decision rather than independently timing out the response read. The original
wire-v1 kinds 2 through 8 remain accepted for older clients under the server's fixed
10-second bound; new clients use the deadline-capable kinds, which older
servers reject generically rather than misparsing a changed v1 payload.

A plain startup (including `--launch-layout`) first sends a non-mutating
probe (kind 17). Only after a round trip through the app thread does it send
the window or layout request on that same connection. A missing probe reply
or a server too old to recognize the probe leaves the launch local. The
sender waits up to 10 seconds for the probe reply and another 10 seconds
for the window or layout reply. The running instance acknowledges a startup
layout when it queues the request. Unlike an automation command, the queued
layout has no claim deadline and can open after the sender exits. Once the
sender delivers the complete request, only an explicit refusal permits local
startup. If the reply is lost, the launch stays with the running instance,
even if it exits before opening the window.

| Verb              | Target and arguments                                                                                                                                                  | Exit codes       |
| ----------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------- |
| `+new-window`     | No target. Existing forwarded window arguments remain subject to the receiver policy described below.                                                                 | 0, 1, 5          |
| `+list-windows`   | `--format=json`; JSON is the default and only accepted format.                                                                                                        | 0, 1, 2, 5       |
| `+perform-action` | Optional `--surface-id=<id>` and exactly one action string. Omission targets the focused surface for surface-scoped actions or the app for app-scoped actions.        | 0, 1, 2, 3, 4, 5 |
| `+new-tab`        | Optional `--window-id=<id>` (default: focused window) and optional `--working-directory=<dir>`.                                                                       | 0, 1, 2, 3, 4, 5 |
| `+new-split`      | Optional `--surface-id=<id>` (default: focused pane), optional `--direction=left\|right\|up\|down` (default: `right`), and optional `--working-directory=<dir>`.      | 0, 1, 2, 3, 4, 5 |
| `+focus`          | Exactly one required `--surface-id=<id>` or `--window-id=<id>`. Selects the target and requests foreground activation, including across another application's window. | 0, 1, 2, 3, 5    |
| `+send-text`      | Required `--surface-id=<id>` and exactly one text argument.                                                                                                           | 0, 1, 2, 3, 4, 5 |

Explicit IDs are opaque, nonzero decimal unsigned integers. Window IDs must
fit `u32`; surface IDs must fit `u64`. An unknown ID in a live instance is a
target-not-found failure, never a request to use the focused target.

`+focus` exit 0 means the target was selected and foreground activation was
requested. In practice the activation does cross application boundaries:
validated against a live instance with an unrelated foreground window in
front, `+focus` brought noctty forward and the pane reported `focused` and
`active`. Selection is what exit 0 guarantees, because Windows
foreground-lock rules can still refuse the activation half in situations
where the requesting process holds no foreground rights.

`--working-directory` is the only launch override. Accepted values are
`home`, `inherit`, `~`, paths beginning `~/` or `~\`, and drive-letter absolute
paths such as `C:\src`. Relative, drive-relative, and UNC/device
paths such as `\\host\share`, `//host/share`, `\\?\`, and `\\.\` are
refused. This is syntax validation, not a locality guarantee: mapped or
`subst` drives and junctions or other reparse points may still resolve
off-box. `+new-tab` and `+new-split` inherit the source pane's command; no
verb can choose a program to run. There is no `-e`, `--command`, or `--title`
override for those verbs. Windows finds the program noctty starts the same
way whatever the pane's folder is, but a relative name that program looks up
once it runs, such as `init.cmd` in `cmd.exe /k init.cmd`, or a tool that a
batch file it runs calls by bare name, can come from the folder the pane
starts in, which a verb's working directory (or a restored session) chooses.
cmd searches the current folder first for those names unless
`NoDefaultCurrentDirectoryInExePath` is set, and noctty sets it only for its
own `cmd /C` wrapper of a shell-form `command`.

## JSON schema v3

`+list-windows` always emits one JSON document with this shape:

```json
{
  "schema": "noctty.windows.v3",
  "api_version": 3,
  "instance": {
    "pid": 1234,
    "version": "1.3.123",
    "class": "work"
  },
  "windows": [
    {
      "window_id": 17,
      "title": "PowerShell",
      "focused": true,
      "active_tab_id": 4,
      "tab_count": 1,
      "pane_count": 1,
      "tabs": [
        {
          "tab_id": 4,
          "active": true,
          "focused_surface_id": 702,
          "pane_count": 1,
          "panes": [
            {
              "surface_id": 702,
              "title": null,
              "working_directory": null,
              "focused": true,
              "active": true
            }
          ]
        }
      ]
    }
  ]
}
```

- `instance.pid` is the running noctty process ID, `instance.version` is its
  build version, and `instance.class` is the effective sanitized pipe
  namespace captured when the server starts. That class can be passed back
  to `--class`.
- `window.title` is the cached host caption. It is non-null, although it can
  be empty; the read-only query never changes the native window to refresh it.
- Window, tab, and surface IDs are the opaque targets used by the verbs.
  Counts match the corresponding arrays; `window.focused` reports host focus.
- `active_tab_id` and `focused_surface_id` are nullable IDs. `active` marks
  the active tab and the globally active pane; pane `focused` is tab-local.
- Pane `title` is nullable and uses runtime precedence: tab override, surface
  override, then terminal title. It is `null` before any title exists.
- Pane `working_directory` is the last-known cwd, seeded from the launch cwd
  and refreshed by OSC 7. It is `null` when unknown.
- Nullable fields are emitted as JSON `null`, never omitted. Retained hosts
  with no tabs are omitted from `windows`.

Pane-level child PIDs are deliberately not exposed: they are not available
on the app thread, and the direct ConPTY child is often a wrapper on Windows.

Scripts should check both `schema` and `api_version`. Field names,
nullability, and semantics are stable within v3; an incompatible change will
use a new schema suffix and API version. JSON is the sole output contract;
there is no text format.

## Exit codes

| Code | Meaning                                                                                                                                 |
| ---- | --------------------------------------------------------------------------------------------------------------------------------------- |
| 0    | Success.                                                                                                                                |
| 1    | Usage or argument error.                                                                                                                |
| 2    | No matching running instance.                                                                                                           |
| 3    | Live instance, but the requested target was not found.                                                                                  |
| 4    | Refused by automation policy.                                                                                                           |
| 5    | IPC transport failure or automation claim-deadline expiry; for `+new-window`, also response timeout or fallback process-launch failure. |

`+new-window` retains its process-launch fallback and therefore never returns 2. New verbs used against an older server that does not know their request
kinds fail generically with 5; there is no capability negotiation.

## Automation policy

For `+perform-action`, “safe” means allowed by automation policy, not
harmless. Allowed actions can include destructive UI operations such as
reset, close, quit, undo, and redo. Unknown action variants and actions that
inject terminal input, read arbitrary files, or select code to run are
denied until explicitly reviewed; a policy denial returns 4.

`+send-text` accepts non-empty valid UTF-8 up to 16 KiB. It refuses every
Unicode `Cc` control character, including NUL, TAB, CR, LF, ESC, DEL, and C1
controls, and also applies noctty's unsafe-paste inspection. Refused control
text returns 4 and never reaches IPC; malformed or oversized input is a usage
error. Printable shell metacharacters and mixed printable content remain
allowed.

NUL is refused by the same check as the other `Cc` code points, but it cannot
actually be delivered through the command line to begin with: a Win32 command
line is a NUL-terminated string, so an embedded NUL truncates the argument and
the verb only ever receives the printable prefix. The rejection is therefore
unreachable over argv by construction rather than untested. It still guards
the app-thread check against a direct pipe client, which is not bound by that
argv limitation.

Delivery uses the protected paste path. Automation cannot transmit Enter,
newline, or control input and never raises a paste-confirm prompt. This is a
narrow guarantee: printable text can still affect a TUI or a pending
confirmation prompt. There is no raw or bypass mode.

## Trust and privacy

The channel is protected by a current-user DACL,
`PIPE_REJECT_REMOTE_CLIENTS`, a `NO_WRITE_UP` mandatory-integrity label, and
a deny-by-default allowlist for forwarded `+new-window` arguments. The
details, including how clients authenticate the server, are in
[windows.md](windows.md#pipe-security).

The pipe is not a privilege boundary against code already running as your
user. No verb can select a program to run. `--working-directory` is the only
launch override and is restricted to the local, non-UNC forms documented
above; receiver-side validation prevents a direct pipe client from bypassing
that policy.

Terminal grid text, scrollback, selection, clipboard contents, and pending
shell input are never included in the JSON payload. noctty intentionally
exposes this metadata over a local, current-user automation channel.

Wire request kind 8 carries `launch_layout` for
`+new-window --launch-layout=<name>`. There is intentionally no standalone
`+launch-layout` verb, and layout launch remains outside the generic forwarded
argument allowlist.
