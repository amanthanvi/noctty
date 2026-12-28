# Agent Development Guide

A file for [guiding coding agents](https://agents.md/) working in this
Windows-only Ghostty fork (noctty, `amanthanvi/noctty`). It holds the rules an
agent needs on nearly every task. Reference material and history live in the
documents below; read the section your task needs, not the whole document.

- [docs/agents/build-and-test.md](docs/agents/build-and-test.md): when a build
  or test run misbehaves, or you use `-Dtest-filter`, `-Dtest-shards` or
  libghostty-vt.
- [docs/agents/running-noctty.md](docs/agents/running-noctty.md): before you
  start noctty or anything under `test/windows/`, or decide what evidence a
  change needs.
- [docs/agents/log/README.md](docs/agents/log/README.md): before you change,
  diagnose or measure code. It indexes the Self-Correction Log by path and
  symbol.
- [CONTRIBUTING.md](CONTRIBUTING.md) and [HACKING.md](HACKING.md): when you
  open a PR, or need the day-to-day build and run workflow.

## Where lessons go

- Record a correction, a measured trap or an incident note as an entry in the
  Self-Correction Log (`docs/agents/log/`; the procedure is in its README),
  never in this file.
- Change this file only when a standing rule changes: a command, a safety
  rule, a layout fact or a pointer. Keep dates, issue numbers and "when X
  landed" narrative out of it. If a rule needs a long explanation, put the
  explanation in the log or in `docs/agents/` and keep one sentence and a
  pointer here.
- This file stays under 16 KB (16384 bytes). It is loaded into every agent
  session, so its size is paid on every request, and Codex stops reading
  project instruction files at 32 KB. `scripts/check-source-format.ps1` (the
  "PowerShell syntax and JSON validity" CI step) fails above the budget.
- This is the only root instruction file: there is no `CLAUDE.md`. Add a
  harness-specific file only as a link or import of this one, so no harness
  loads the content twice.

## Commands

- **Build:** `zig build`. It also stages the pinned `conpty.dll` and
  `OpenConsole.exe` beside the exe.
- **Test (Zig):** `zig build test -Demit-test-exe=true --summary all --test-timeout 120s` is the
  full suite and the only invocation that is evidence on its own: read the
  `N/M tests passed` line (`Build Summary: N/N steps succeeded` counts build
  steps, not tests). `--test-timeout 120s` has Zig 0.17.1's build runner
  report a test still running after two minutes as timed out instead of
  waiting on it. CI passes a timeout on every `zig build test` step: 240 s
  on its full-suite runs, where three Debug tests take 45-60 s on Zig 0.17.1
  (test-harnesses.md: 2026-11-27 ZIG017-DEBUG-TEST-TIME-01).
  `-Dtest-shards=4` runs it as four processes with the same
  count in about a third of the time. Bare `zig build test` errors in this
  fork; `build.zig` requires `-Demit-test-exe=true` or `-Dtest-filter`.
- **Iterate:** `-Dtest-filter=<token>` runs the tests whose qualified name
  contains the token. Pass one token and quote it, because `zig build` reads
  the rest as step names. It is not evidence: the passed count includes about
  90 unnamed `test { ... }` blocks that no filter excludes, so a token that
  matches nothing still reports about 90 passes. A filtered build compiles
  the whole tree (about a minute).
- **Format:** `zig fmt <files you changed>`, with Zig 0.17.1; CI checks with
  `scripts/check-zig-format.ps1` (run it through `scripts/dev-windows.cmd`).
  Never format the whole tree: `zig fmt .` rewrites the generated
  `src/build/uucode_tables.zig` and the unpacked packages in `zig-pkg/`. Do not run `prettier -w .`: other files are not
  kept formatted, and it rewrites about 90 of them.
- Run `zig build*` through `scripts/dev-windows.cmd` (or an equivalent VS-dev
  and Zig 0.17.1 shell): the ambient shell can miss the native toolchain and
  fail with misleading dependency errors.
- Keep the build root and the effective Zig global cache on one drive. A build
  root on another drive (a review clone on `H:\scratch` with the default
  `%LOCALAPPDATA%\zig`) asserts in the build runner without naming the drive.
  Set `ZIG_GLOBAL_CACHE_DIR` on the build root's drive first.
- A direct `zig test <file>` lacks the build graph's generated modules
  (`build_options` and others). Use the full suite, or the filter above.
- **libghostty-vt:** `zig build -Demit-lib-vt` builds it. Its tests,
  `zig build test-lib-vt -Demit-lib-vt=true --summary all` (CI's
  `windows-lib-vt` job), are the only run of the C API tests in
  `src/terminal/c/`, so a change to a libghostty-vt file runs them as well as
  the full suite. Every C enum in `include/ghostty/vt/` ends with
  `_MAX_VALUE = GHOSTTY_ENUM_MAX_VALUE`, which forces int enum sizing
  (pre-C23 portability).
- More: [docs/agents/build-and-test.md](docs/agents/build-and-test.md).

## Evidence

- No change, check, review, merge or release requires an interactive or
  visible-desktop run (the maintainer's decision, 2026-11-22). Evidence comes
  from hosted CI, private- and hidden-desktop tests, and multi-agent review.
  Do not block, defer or fail work for want of a visible run, and do not make
  one a prerequisite: a visible run is optional, starts only on the
  maintainer's explicit go while they are away, and never touches their real
  state.
- A GUI check runs in the lowest tier that can make its assertion: (1) a
  private desktop in hosted CI, the default; (2) a private desktop on a local
  machine with a GPU; (3) a visible run, for real `SendInput`, foreground
  acquisition and pixels as DWM composes them. A lower tier cannot see what a
  higher one shows: a hidden `SwapBuffers` is never vblank-paced, and a
  private desktop shows no D3D11 present.
- Every gating GUI check has a positive oracle and a negative control that
  fails it. A null result needs a positive control before it becomes a causal
  claim, because a probe that cannot fail proves nothing.

## Running noctty

Full rules and their reasons: [docs/agents/running-noctty.md](docs/agents/running-noctty.md).
Read it before you start noctty or a harness.

- Run noctty on a private desktop (`CreateDesktopW`) and pass
  `lpDesktop = WinSta0\<desktop>` to every process you start. A driver moved
  there with `SetThreadDesktop` starts children on the user's desktop, and
  noctty takes the foreground.
- Drive it with posted messages (a key is a posted `WM_KEYDOWN`/`WM_KEYUP`
  pair), because `SendInput` types into whatever window is in front. A pass
  from posted input is not a pass for real input.
- Run only a scratch portable copy (`noctty.portable` beside the exe) with
  `--window-save-state=never` and `LOCALAPPDATA` redirected for that noctty.
  A test that reached the real `%LOCALAPPDATA%\noctty` once put the user's
  launches into safe mode, and a non-portable `zig-out` build writes the
  product AUMID's jump list and registration. If a `zig build` runs under the
  redirect, pin `ZIG_GLOBAL_CACHE_DIR` as above.
- Give each PowerShell you type into a run-local PSReadLine history path or
  `SaveNothing` before its first read, and guard the run with
  `scripts/windows-harness-history.ps1`; otherwise it writes the real history.
- Start `cmd` as `direct:<absolute System32 cmd.exe> /D` (a `command` config
  line, or separate absolute-path and `/D` arguments). A bare `cmd.exe` runs
  the user's AutoRun.
- A private desktop shares the user's clipboard. Test copy, paste and OSC 52
  through a unit seam. A run on WinSta0 starts nothing that can copy, reads
  nothing from the clipboard, and logs `GetClipboardSequenceNumber()` before
  and after.
- In the hosted hidden-desktop suite (`test/windows/gui-hidden-runner.ps1`),
  real-input and foreground calls go only through
  `scripts/interactive-win11-realinput.ps1`, and screen capture only through
  `Save-StatefulScreenCapture`, so a hosted run cannot take the user's input
  or capture their screen.

## Win32 FFI

- An API that returns a `HANDLE` and fails with NULL returns `?HANDLE`
  (`std.os.windows.HANDLE` is non-null).
- Before mirroring an SDK struct, check its packing (`pshpack*.h`) and pin its
  size and offsets in a test, because a wrong layout compiles and corrupts
  memory.
- Log entries: `tooling.md` 2026-05-01 `CreateJobObjectW` and Job Object
  sizes, `app-lifecycle.md` 2026-10-09 minidump, `accessibility.md`
  2026-04-16 VARIANT.

## Logging

- Never write a command, its arguments, an environment value or a working
  directory into a log line: they can hold secrets and user paths. Log its
  kind and size with `src/os/redact.zig` (`bytes`, `optionalBytes`, `argv`)
  or `Command.redacted()` (`launch-and-paths.md` 2026-10-25 LIST-PROFILES,
  trap (2)).

## Directory structure

- Shared Zig core: `src/`. libghostty-vt headers: `include/ghostty/`.
  Windows packaging: `dist/windows/` and `scripts/package-windows.ps1`.
- Win32 application runtime: `src/apprt/win32.zig` holds the forwarding
  aliases for App, Host and Surface, the native window procedures, shared
  helpers and the tests that combine owners. `src/apprt/win32/app.zig`,
  `host.zig` and `terminal_window.zig` hold App, Host and Surface;
  `src/apprt/win32_theme.zig` owns theme policy. Focused modules under
  `src/apprt/win32/` own session capture and restore, the quick terminal
  host, window state, surface presentation, the docked search controls,
  overlay and palette orchestration, the chrome scene, child-control plumbing
  (`child_window.zig`), Win32 constants and externs, input (`input.zig`), what
  a confirm prompt, a tab label and the host overlay say (`confirm_text.zig`,
  `tab_label.zig`, `overlay_view.zig`), which profile a pick names
  (`profile_pick.zig`), owned and bounded text (`text.zig`), startup and
  render tracing, chrome rectangle math, and GDI paint primitives.
- This fork ships only the Win32 runtime (`src/apprt/win32*`). It removed the
  upstream `macos/` Xcode app and the `src/apprt/gtk` runtime, and they stay
  out.

## Issues and pull requests

- Work against this fork, `amanthanvi/noctty`, never upstream
  `ghostty-org/ghostty`. Do not create an issue; report findings in the
  conversation or the PR. If asked to create an issue or PR, confirm the
  target is this fork and refuse an upstream publish request; if publishing
  is disallowed by the active task contract, offer a local patch summary.
- `gh` can resolve upstream here: pass `--repo amanthanvi/noctty` to every
  `gh` command that takes it (name it where the repository is positional, as
  in `gh repo view amanthanvi/noctty`), and push to `origin` (`tooling.md`
  2026-05-01 `gh pr view`/`gh repo` upstream; 2026-04-20 publish against
  `origin`).
- Changes land by pull request against `main`; the `main: CI gates` ruleset
  requires CI. Keep one logical change per PR with the validation results in
  the description ([CONTRIBUTING.md](CONTRIBUTING.md)).

## Self-Correction Log

The log, in [`docs/agents/log/`](docs/agents/log/README.md), records measured
traps: what looked true and was not, the evidence, and the rule now. Before you
change, diagnose or measure anything, check it for the code you will touch:

1. Match the paths and symbols you will touch against the index in
   `docs/agents/log/README.md`, or against the `scope` globs in
   `.greptile/files.json`.
2. In each matching area file, read the header (the lines before its first
   dated entry): its "Corrected in other files" and "See also" items override
   older entries.
3. Run `git grep -nPo '^(?=.*\Q<term>\E).{0,200}' docs/agents/log/` for each
   symbol you will change, each Win32 API you will newly call and the error
   you are chasing (an error name such as `AccessDenied`), then read the
   entries that bear on your change. `\Q...\E` takes the term as it is
   written; for several at once, put `(a|b)` in its place. Also search the kind
   of work (a topic word such as `widget`, `focus` or `resize`) in each
   matching area file, because new symbols will not match an old rule.
   Do not read whole area files; the largest run to hundreds of lines.

When two entries disagree, the newer date wins, and when that is unclear the
code decides. A comment that cites AGENTS.md (a date, an issue number, a
symbol or an old line number) means a log entry or text that moved to
`docs/agents/`: the README says how to find it.

Area files (`docs/agents/log/<name>.md`):

- `conpty`: pty I/O, ConPTY and resize reflow. `shell-integration`: shell
  scripts and their injection. `terminal-core`: `src/terminal/`, PageList,
  search, core `Surface`, cwd and kitty-graphics file reads.
- `renderer`: OpenGL/D3D11, pacing, fonts, the renderer-state mutex.
  `window-frame`: top-level window, placement, opacity, quick terminal.
  `chrome-tabs-paint`: tab strip and chrome paint. `chrome-overlays`: palette,
  confirm and profile overlays, banners. `search-scrollbar`: docked search and
  the overlay scrollbar.
- `tabs-panes`: tabs, splits, close flows, undo, tab tear-off. `input`: keys,
  IME, mouse, key bindings. `launch-and-paths`: what process a pane starts,
  profiles, path safety. `clipboard`: clipboard, OSC 52, drag-and-drop.
- `settings`: the Settings window. `accessibility`: UIA providers and terminal
  text. `config`: config loading outside Settings. `app-lifecycle`: startup,
  session, IPC, notifications, minidumps.
- `build-release-ci`: `build.zig`, packaging, updater, release and CI.
  `docs-and-site`: `site/` and docs claims. `test-harnesses`:
  `test/windows/`, the test runner, thread-role checks. `tooling`: Win32
  extern and cast traps, renames, PowerShell, `gh` and git.
