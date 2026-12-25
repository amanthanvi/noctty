# Developing noctty

This fork is Windows-only. The native app target is Win32, the default
build is `noctty.exe`, and the retained secondary deliverable is
`libghostty-vt`.

If you plan to change code here, read [CONTRIBUTING.md](CONTRIBUTING.md)
first; it owns the contribution rules and the scope guard. For the
product direction and visual contract behind UX decisions, read
[PRODUCT.md](PRODUCT.md) and [DESIGN.md](DESIGN.md) before proposing UI
or interaction changes.

## Build and test

Use the standard Zig workflow from the repository root:

| Command                                             | Description                                    |
| --------------------------------------------------- | ---------------------------------------------- |
| `zig build`                                         | Build the Win32 app and bundled resources      |
| `zig build -Demit-exe=true`                         | Force-install `zig-out/bin/noctty.exe`         |
| `zig build test -Demit-test-exe=true --summary all` | Run the full test suite (about 5,300 tests)    |
| `zig build test -Dtest-filter=<name> --summary all` | Run matching tests while iterating (see below) |
| `zig build -Demit-lib-vt`                           | Build the retained `libghostty-vt` library     |

Bare `zig build test` errors in this fork; pass `-Demit-test-exe=true` or
`-Dtest-filter=<name>` (enforced in `build.zig`).

`zig build` also stages Microsoft's pinned ConPTY pair, `conpty.dll` and
`OpenConsole.exe`, beside the exe, so a source build takes the terminal path a
release takes. The first build downloads the package (about 1.7 MB) with
Windows PowerShell into the Zig global cache; later builds only re-hash the
installed pair. If the download cannot happen (no network, `zig build
--system`), the build prints a warning and the exe falls back to Windows'
in-box conhost, which re-renders output and drops colour-query replies;
`noctty +version` and an in-app banner name the reason. A package that does
not match the pin fails the build. Pass `-Dbundled-conpty=false` to skip the
download, for example where policy blocks PowerShell scripts.

The full suite is the only test run to trust on its own, and `--summary all`
is part of it: read the `N/M tests passed` line. `Build Summary: 41/41 steps
succeeded` counts build steps, not tests.

`-Dtest-filter=<name>` runs the tests whose fully qualified name (file path,
`.test.`, test name) contains `<name>`; it is a local convenience, not
evidence. Repeat the flag to match several names. The `N/M tests passed` line
counts the matching tests plus about 70 unnamed `test { ... }` blocks that no
filter excludes, so a name that matches nothing still reports about 70
passes. Subtract that baseline before you trust the number, and expect a
filtered build to compile the whole tree (about a minute). Then run the full
suite and `zig build` before you finish.

A `run test ghostty-test cached` line has no count. Zig prints it when it
reuses an earlier test run instead of running the tests again: under
`zig build --watch`, or when you pin `zig build --seed` and repeat an
identical run. A plain `zig build` picks a new seed and reruns the tests. A
cached result repeats the earlier run's outcome without running anything, so
rerun without `--seed` or `--watch` when you need the count.

### Running a source build day to day

`zig build` installs into `zig-out\bin\` (`noctty.exe`, `noctty.com`,
`noctty.ico`, debug symbols, and the bundled ConPTY pair unless its download
failed) and `zig-out\share\`. `-Dbundled-conpty=false` only skips that step: a
pair an earlier build left in `bin` is neither verified nor removed, and the
exe loads a `conpty.dll` found beside it (`src/pty.zig`), so delete the pair to
run on the in-box conhost.
Keep `bin` and `share` together: the exe needs `share` beside it. A plain
`zig build` is a Debug build, which is slow. Releases use
`-Doptimize=ReleaseFast -Dcustom-shaders=true` (`scripts/package-windows.ps1`);
custom shaders are off unless you pass the second flag.
`-Doptimize=ReleaseSafe` keeps Zig's runtime safety checks, so an
out-of-bounds index or an overflow stops with a panic instead of corrupting
memory, at some cost in speed. It also loses crash dumps: per the Zig 0.17.1
standard library source (`std.debug.default_enable_segfault_handler`, on in
every mode with runtime safety), Debug and ReleaseSafe builds install Zig's
own segfault handler, which ends the process before noctty's crash-dump filter
runs for an access violation. Crash capture is verified on ReleaseFast only.

The installer, WinGet and Chocolatey (which run the same installer) create the
Start menu entry; the Scoop package unpacks the portable ZIP and its manifest
declares no shortcut. A source build gets none. `-p` (`--prefix`) moves the
install root, so a build for daily use can live outside the repository. This
installs to `$HOME\.local\noctty\bin` and adds a shortcut for the current user.
Close noctty before you rebuild, because a running `noctty.exe` locks the file.
Build from a shell that has the toolchain. `scripts\dev-windows.cmd` opens
Command Prompt by default, and the snippet is PowerShell, so start PowerShell
through it from the repository root (the script runs the command it is given
inside the toolchain environment), then paste:

```cmd
scripts\dev-windows.cmd powershell -NoExit
```

```powershell
zig build -Doptimize=ReleaseSafe -p "$HOME\.local\noctty"
$bin = "$HOME\.local\noctty\bin"
$lnk = Join-Path ([Environment]::GetFolderPath('Programs')) 'noctty (source build).lnk'
if (Test-Path -LiteralPath $lnk) {
    Write-Error "$lnk already exists; remove it or pick another name."
} else {
    $s = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
    $s.TargetPath = "$bin\noctty.exe"
    $s.IconLocation = "$bin\noctty.ico"
    $s.WorkingDirectory = $HOME
    $s.Arguments = "--class=noctty-source"
    $s.Save()
}
```

`--class=noctty-source` gives this build its own single-instance namespace.
Without it a launch from the shortcut would find a running installed noctty on
the same pipe and hand its window to that process.

Create the shortcut once; later rebuilds only need the `zig build` line. The
check stops rather than overwrite a shortcut that is already there, because
`CreateShortcut` on an existing path loads that shortcut and `Save()` rewrites
it. The shortcut is made in the `else` branch, not after a `return`, because a
pasted block can run one statement at a time, and a `return` would then end
only its own statement.

Differences from an installed copy:

- A source build is not portable, so it behaves like an installed copy for
  per-user state. It shares `%LOCALAPPDATA%\noctty` with an installed noctty.
  Only some of that follows an XDG variable: `config.ghostty` follows
  `XDG_CONFIG_HOME`, and crash dumps and `update-state.json` follow
  `XDG_STATE_HOME`. `session-state.json`, `layouts\`, `palette-mru.txt`,
  `startup-attempts.json`, `jump-list-recents.json` and `shell-integration\`
  stay under `%LOCALAPPDATA%\noctty` whatever the XDG variables say, so they
  cannot be separated that way. It also rewrites the
  `AppUserModelId\io.github.amanthanvi.noctty` registration at every start so
  that toasts take their icon from its `noctty.ico`, and replaces the taskbar
  jump list with entries that start its own exe. If you also run an installed
  copy, add an empty `noctty.portable` file beside the exe (`portable.txt` or
  a `config.ghostty` there also count). Portable mode is what separates all of
  it: state then lives beside the exe, and the installed copy's registration
  and jump list stay alone. See
  [App identity](docs/windows.md#app-identity).
- Portable mode does not separate the running instance. The single-instance
  pipe is named from the `class` setting (default `io.github.amanthanvi.noctty`
  in every build but Debug) and the process's elevation, not from the install
  or the portable root (`src/apprt/win32/ipc_server.zig`, `allocIpcPipeName`),
  so any build with the default class forwards a launch to a running noctty
  that has it. `--class=noctty-source` in the shortcut is what separates them.
  It also means `noctty +new-window` and the other `+` commands reach the source
  build only with the same `--class=noctty-source`, and the jump-list entries
  of a source build carry no `--class`. `class` does not feed the
  AppUserModelID (a fixed string) or the window class names, so taskbar
  grouping and the jump list are unaffected.
- This shortcut has no AppUserModelID. The installer sets
  `io.github.amanthanvi.noctty` on its shortcuts, and `WScript.Shell` has no
  property for one (inferred). The running exe still sets the ID for its own
  process, so a pinned shortcut may not group with the running window
  (inferred, not measured). A click on a toast in Action Center is delivered
  through a COM activator that only an installed, non-elevated copy registers
  (`src/apprt/win32_toast_activator.zig`), so a source build gets popup clicks
  only, whatever the shortcut says.

## Toolchain

This fork requires a Zig 0.17.x release with patch ≥ 1, the
`minimum_zig_version` in `build.zig.zon`. The check is enforced at compile
time in `src/build/zig.zig::requireZig`: any 0.16.x or 0.18.x toolchain, or
0.17.0, fails with a `@compileError` before user code runs; 0.17.1 and any
later 0.17 patch compile. CI uses 0.17.1 exactly. If you have multiple Zig
versions installed locally, check which one is on your `PATH` before
debugging build issues.

If Zig fails before compilation because the dependency cache is empty or
cannot be hydrated automatically for Windows builds, seed it first from
the repo root:

```powershell
powershell -ExecutionPolicy Bypass -File scripts/fetch-zig-deps.ps1
```

`scripts/dev-windows.cmd` opens a Command Prompt with the Visual Studio and
Zig environment set up, or runs the command you give it in one.
`scripts/dev-windows.ps1` only checks that setup and exits: the PowerShell
you run it from does not get `cl` or that Zig on its `PATH`. Run it with
`powershell -File`, because a direct call also leaves that PowerShell with a
`ZIG_LOCAL_CACHE_DIR` that points into this checkout, unless one was set.
Both use the Zig in `ZIG_HOME` when it is set. They find Visual Studio 2026
or 2022 with the C++ tools through `vswhere`, or failing that at the default
install paths (where a folder counts only if its MSVC toolset has libraries
for the requested architecture), and fail with exit code 1 when they find
none.
`.github/workflows/dev-shell.yml` runs both on hosted images.

## Manual validation

For manual app validation on Windows, use:

```powershell
powershell -ExecutionPolicy Bypass -File scripts/interactive-win11.ps1
```

This launches the worktree executable with repo-local runtime state under
`.sandbox/win11/<worktree-id>/` instead of global
`%LOCALAPPDATA%\noctty`. Pass `-Rebuild` when you need a fresh
executable after source edits, `-ResetState` for clean first-run repros,
and `-OpenShell` to open a shell with the same sandbox environment.

For a mechanical smoke check that the launched app can start its initial
terminal under the same sandboxed environment:

```powershell
powershell -ExecutionPolicy Bypass -File test/windows/interactive-win11-smoke.ps1
```

If your change touches input, rendering, chrome, or startup behavior, you
can verify it by hand. This is optional: no pull request or release requires a
visible or interactive run (the maintainer's decision, 2026-11-22).

1. Wheel mouse scrolling in a long buffer.
2. Precision touchpad scrolling, if available.
3. Fast sustained scrolling for flicker, title churn, or dropped repaint.
4. Keybindings affected by the change.
5. Launch `scripts/interactive-win11.ps1 -Rebuild`; add `-ResetState`
   when validating first-run behavior.
6. For UI or chrome changes, also check the accessibility targets in
   [DESIGN.md](DESIGN.md#accessibility-targets): keyboard traversal, High
   Contrast, reduced motion, DPI scaling, and a Narrator or NVDA
   spot-check.

## Runtime notes

- The application runtime is Win32.
- The default renderer backend is OpenGL on Windows. An opt-in D3D11 beta
  (`renderer = d3d11`, omitted by `-Dd3d11=false`) falls back to OpenGL; see
  [docs/windows.md](docs/windows.md#d3d11-renderer-beta).
- The repo still retains `libghostty-vt` for Zig and C consumers.

## Project layout (quick map)

- `src/apprt/win32.zig`: Win32 application runtime coordinator: forwarding
  aliases for App, Host, and Surface, the native window procedures, shared
  helpers, and the tests that combine owners.
- `src/apprt/win32_theme.zig`: theme tokens, DWM integration, accent
  helpers, HC handling (extracted from `win32.zig` in `a759eb6`).
- `src/apprt/win32/`: focused runtime modules. `app.zig` (App), `host.zig`
  (Host), and `terminal_window.zig` (Surface) hold the three owners; beside
  them are session capture/restore, the quick terminal host, window state,
  surface presentation, the docked search controls, overlay and palette
  orchestration, the chrome scene, and support code for constants/externs,
  labels and input, startup/render tracing, native chrome rectangle math, and
  Host-independent GDI paint primitives.
- `src/update/github_releases.zig`: release checks plus verified
  installer staging for user-initiated updates.
- `src/renderer/OpenGL.zig`: WGL + OpenGL 4.3 renderer backend.
- `src/config/Config.zig`: single source of config options and defaults.
- `dist/windows/`: Inno Setup script, icon, manifest, RC file.
- `scripts/`: Windows packaging, dep-cache bootstrap, dev-shell helpers.

Upstream-derived areas intentionally left alone in day-to-day fork work
include `src/terminal/`, `src/font/`, `src/input/`, `src/termio/`,
`src/shell-integration/`, `src/crash/`, and `libghostty-vt` surfaces.

Before importing changes from those areas, read the
[upstream merge policy](docs/upstream-merge-policy.md).

## Logging

Logging to `stderr` is always available. Debug builds also emit
additional diagnostic output.

Opt-in traces are off unless their environment variable is set:
`NOCTTY_RENDER_TRACE_FILE` and `NOCTTY_TERMIO_TRACE_FILE` name a file that
receives one JSON document (use an absolute path; the render trace is
described in [docs/windows.md](docs/windows.md)), and `NOCTTY_HANDOFF_TRACE=1`
appends to `%LOCALAPPDATA%\noctty\handoff.log`. Other `NOCTTY_*_TRACE_FILE`
variables serve the benchmark and IME harnesses. No default log file is
written to the working directory.

## Formatting

- Zig: `zig fmt <files you changed>`, with Zig 0.17.1. CI checks `build.zig`,
  `src` and `pkg` with `scripts/check-zig-format.ps1` (run it through
  `scripts/dev-windows.cmd`). `zig fmt .` also
  rewrites the generated `src/build/uucode_tables.zig` and the packages
  unpacked under `zig-pkg/`.
- Other files are not checked. Match the text around your edit; `prettier -w .`
  would rewrite about 90 tracked files.

## Scope guard

This fork does not preserve the upstream macOS/GTK app surface; when
Windows-native behavior conflicts with upstream cross-platform behavior,
prefer the Windows-native result. The full list of what must not be
reintroduced is in [CONTRIBUTING.md](CONTRIBUTING.md#scope-guard).
