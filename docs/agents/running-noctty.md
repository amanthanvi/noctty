# Running noctty safely, and what evidence a change needs

[AGENTS.md](../../AGENTS.md) holds the short form of these rules. This file
holds the full text: read it before you start noctty, a harness under
`test/windows/`, or anything that opens a window, touches the clipboard or
reads user state. Citations such as `test-harnesses.md: 2026-11-20
GUI-HIDDEN-DEFAULT-01` name an entry in [log/](log/README.md); read that
entry when the rule here is not enough.

## No required interactive tests

- No change, check, review, merge or release requires an interactive or
  visible-desktop test (the maintainer's decision, 2026-11-22). Evidence
  comes from hosted CI, private- and hidden-desktop tests, and multi-agent
  review.
- Do not block, defer or fail work for want of a visible run, and do not make
  one a prerequisite: the maintainer decided that hosted CI and review are
  enough evidence. A visible run (the interactive composite, a tier-3
  check) is optional: it starts only on the maintainer's explicit go, only
  while the maintainer is away, and never touches their real state; the
  rules below say how.

## Running noctty

- Run noctty on a private desktop (`CreateDesktopW`), and pass
  `lpDesktop = WinSta0\<desktop>` to every process you start. A process
  created on a private desktop by name passes it to the children it starts
  with a null one, but a driver moved there with `SetThreadDesktop` does not:
  its children land on the user's desktop, and noctty takes the foreground
  (test-harnesses.md: 2026-11-20 GUI-HIDDEN-DEFAULT-01). Drive it with
  posted messages (`SendInput` types into whatever window is in front): a
  key as a posted `WM_KEYDOWN`/`WM_KEYUP` pair, since a posted triple types
  it twice and a bare posted `WM_CHAR` types nothing. A posted Alt never reaches
  `GetKeyboardState`, and a pass from posted input is not a pass for real
  input. (window-frame.md: 2026-09-24 `window-decoration = none` trap 1,
  2026-09-23 "Item (b) of the #262 entry" harness notes, 2026-10-16 #285
  window menu; renderer.md: 2026-10-14 LAT-01; input.md: 2026-09-19 #250;
  test-harnesses.md: 2026-09-23 #261 trap 3.) What a private desktop cannot
  show (a D3D11 present, which needs a composed, visible desktop; real input)
  only a visible run shows; such a run is optional and starts only on the
  maintainer's explicit go, once the user is away.
  (search-scrollbar.md: 2026-10-16 D3D11-IFLIP-01; window-frame.md:
  2026-10-16 real DPI drag, last trap.) In a hosted closure (the
  hidden-desktop suite, `test/windows/gui-hidden-runner.ps1`), real-input and
  foreground calls are reached only through
  `scripts/interactive-win11-realinput.ps1` (`InteractiveWin11RealInput`),
  which window-lib loads only outside hosted mode and which throws if loaded
  there; a hosted leaf ends by checking that its type was never loaded.
  Outside the suite's closure, `bench-windows.ps1`, `bench-frame-pacing.ps1`,
  `gui-hosted-probe.ps1` and `interactive-win11-hints.ps1` keep their own
  declarations, as do the leaf-local types until later offload PRs move
  them. Screen capture stays behind `Save-StatefulScreenCapture`
  (test-harnesses.md: 2026-10-25 EVIDENCE-SCREENSHOT-PRIVACY-01). A
  hidden-desktop suite run, local or hosted, starts only a fresh portable
  copy, without `noctty.ico`, of the receipt-bound measurement build, with
  `NOCTTY_INTERACTIVE_MEASURE_AUMID=1`. Other local GUI runs start either
  the raw measurement build (test-harnesses.md: 2026-10-20
  STANDALONE-LEAF-AUMID-01) or a portable copy without `noctty.ico`
  (app-lifecycle.md: 2026-10-16 "A portable copy"), never a non-portable
  `zig-out` build, which writes the product AUMID's jump list and
  registration.
- A GUI check runs in the lowest tier that can make its assertion: (1) a
  private desktop in hosted CI, the default; (2) a private desktop on a local
  machine with a GPU, for OpenGL and custom-shader rendering read back
  offscreen with the test-tools build, and GL-side traces; (3) a visible run,
  for real `SendInput` through the message loop, foreground acquisition,
  pixels as DWM composes them on screen (`CopyFromScreen`, a D3D11 present),
  the production OpenGL path into the window's framebuffer, and any present
  paced by vblank. Tier 2's readback never sees the production framebuffer,
  and a hidden `SwapBuffers` is never vblank-paced (renderer.md: 2026-10-19
  #408 trap (4), 2026-10-14 LAT-01 trap (1)). Every gating GUI check, in any
  tier, has a positive oracle and a negative control that fails it. No
  release, merge or check requires a visible or interactive run (the
  maintainer's decision, 2026-11-22): tier 3 and the interactive composite
  stay available, and a multi-agent council review takes their place.
  (test-harnesses.md: 2026-11-20 GUI-HIDDEN-DEFAULT-01.)
- Run a scratch portable copy (`noctty.portable` beside the exe) with
  `--window-save-state=never` and `LOCALAPPDATA` redirected for that noctty;
  that isolates session and startup state. If a `zig build` runs under the
  redirect, pin `ZIG_GLOBAL_CACHE_DIR` to the real Zig cache (the one under
  the original `LOCALAPPDATA`), or, for a build root on another drive than
  that cache, to a cache on the build root's drive: a build root and its
  effective cache must share a drive (build-release-ci.md: 2026-11-13
  BUILD-CROSS-DRIVE-CACHE). Zig 0.17.1 also unpacks a build's packages into
  `zig-pkg/` in the build root (`ZIG_LOCAL_PKG_DIR` moves it), which the
  redirect does not move: leave `ZIG_LOCAL_PKG_DIR` unset or on the build
  root's drive, since the packages' own build steps then run from it, as they
  ran from the global cache before (inferred from 0.17.1's
  `lib/compiler/Maker/Fetch.zig`, not yet measured). A test that
  reached the real `%LOCALAPPDATA%\noctty` once put the user's launches into
  safe mode. (window-frame.md: 2026-09-23 "Item (b) of the #262 entry";
  test-harnesses.md: 2026-09-23 #261 trap 2.) Give each PowerShell you type
  into a run-local PSReadLine history path or `SaveNothing` before its first
  read: PSReadLine finds its history through a known folder (setting it needs
  `-Command`, which turns off automatic injection: dot-source
  `integration.ps1` as `buildCommandValue` does). Separately, a `-e` fixture
  sets only `initial-command`, so later tabs and splits start `command`, a
  PowerShell by default (pwsh, else Windows PowerShell): set it with a
  `command = direct:<absolute System32 cmd.exe> /D` line in the config file
  the launched copy reads, unless the fixture tests a configured `command`.
  A bare `cmd.exe` runs the user's AutoRun (conpty.md: 2026-11-18
  REPLY-PATH-01 item (6)), and `Start-Process -ArgumentList` joins elements
  with spaces and quotes nothing, so a spaced `--command=… /D` in argv loses
  `/D`; only a harness that builds its own quoted command line (the soak, the
  reply-path harness) may pass it there. Give each `-e` stimulus that starts
  cmd the absolute path and `/D` as separate arguments. Until the interactive
  composite is retired, the shared helper (`Get-InteractiveWin11LaunchArguments`)
  keeps `--command=cmd.exe` on its non-hosted route unless
  `-UseConfiguredCommand` is set, a standalone run of a legacy leaf included.
  Guard the run with
  `scripts/windows-harness-history.ps1`, which only detects a change to the
  real history's size or mtime. (test-harnesses.md: 2026-10-11 PKG-13,
  2026-10-17 PKG-76, 2026-10-19 HARNESS-PWSH-HISTORY-01.)
  Before a portable-identity or baseline comparison, read app-lifecycle.md,
  2026-10-16 "A portable copy": portable mode does not give a copy its own
  AUMID or registry key.
- Test copy, paste and OSC 52 through a unit seam. A private desktop shares
  the user's clipboard (it belongs to the window station). A named
  `CreateWindowStationW` returns `ERROR_ACCESS_DENIED` for this account, but
  a NULL-name call succeeds and gives a noninteractive service station, so a
  private station is possible: check `UOI_NAME` is not `WinSta0`, set every
  child's `lpDesktop` to it, and never assume it starts empty. A run on
  WinSta0 starts nothing that can copy or fall back to a copy, reads nothing
  from the clipboard, and logs `GetClipboardSequenceNumber()` before and
  after. (launch-and-paths.md: 2026-10-15 PKG-42; clipboard.md: 2026-10-15
  OSC 52 request, trap 5, and 2026-10-22 RDPCLIP-1 station trap.)
- A null result needs a positive control before it becomes a causal claim.
  (window-frame.md: 2026-09-14 `background-blur`.)
