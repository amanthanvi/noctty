# Windows

Where noctty differs from upstream Ghostty's macOS and Linux documentation.
For a row-by-row mapping against upstream docs, see
[windows-capability-matrix.md](windows-capability-matrix.md). For VT
protocol coverage validated on the Win32 runtime, see
[windows-vt-conformance.md](windows-vt-conformance.md).

## Supported systems

- Windows 10 version 1809 (build 17763) or newer, and Windows 11, on x64
  and ARM64. 1809 is a hard floor: `CreatePseudoConsole` is a static
  `kernel32` import, so an earlier build refuses to start the process rather
  than degrading.
- Native Win32 application runtime.
- OpenGL 4.3 or newer through WGL for the default renderer; the opt-in D3D11
  beta needs feature level 11.0 and can use WARP software rendering.
- `libghostty-vt` stays portable as a library. This repository does not
  ship macOS, Linux, GTK, Wayland, or X11 app runtimes.

Windows build targets use at least `win10_rs5` (1809), including explicit
`-Dtarget` builds. This selects Zig's POSIX `Dir.rename` semantics when the
filesystem supports them, so renaming over a file another process holds open
works when that opener shares delete access. A holder without
`FILE_SHARE_DELETE`, and filesystems that need Zig's legacy rename fallback,
still reject the replace.

`noctty.exe` carries the build version in its PE version resource. Release
builds use `-Dversion-string=major.minor.patch`; the fixed numeric version is
`major.minor.patch.0`, matching the portable updater's downgrade guard and
Inno Setup. Without that option, a development build uses the base version
from `VERSION` or `build.zig.zon` for the numeric fields and retains the
`-dev` suffix and build metadata in its version strings. Packaging requires
the staged executable's version string and numeric fields to match `-Version`.

## Use Mesa when the system OpenGL driver hangs

If a vendor driver hangs or shows a black window, you can try Mesa's
OpenGL implementation. This also covers panes that start on D3D11 and
later need OpenGL to display an image.

1. Close all noctty processes. Create a `mesa` folder next to `noctty.exe`
   in a directory you trust. Only trusted users should be able to change
   its contents. These libraries run with the same privileges as noctty.
2. Install a trusted Windows Mesa build matching the architecture of
   `noctty.exe` in that folder. For example, a Mesa D3D12 build can include
   `mesa\opengl32.dll`, `mesa\libgallium_wgl.dll` and `mesa\dxil.dll`.
   Keep its required companion DLLs together. Noctty does not bundle,
   download or update Mesa.
3. Add this line to `config.ghostty` and start noctty again.

   ```ini
   windows-opengl-driver = mesa
   ```

The setting takes effect at process startup. Reloading the config or
opening a tab in an existing process won't switch drivers. If the Mesa
DLL is missing or unusable, [the usual D3D11 fallback](#starting-without-opengl)
applies. Noctty won't retry the system OpenGL driver in that process.
If another OpenGL DLL is already loaded, Noctty declines to start Mesa
to avoid mixing drivers (Win32 error 183). Close graphics overlays and
restart noctty to try again.

Mesa must provide OpenGL 4.3 or newer. The version depends on the GPU
and driver. For example, Mesa 26.3.1 on one Intel Iris Xe system reported
OpenGL 4.1 with D3D12. If your Mesa build includes the llvmpipe software
renderer, close all noctty processes and try launching from Command Prompt
with the following commands in the installation directory.

```bat
set "GALLIUM_DRIVER=llvmpipe"
noctty.exe
```

This uses the CPU and can be slower. The variable applies to that Command
Prompt and its child processes. Close the prompt and restart noctty from
your usual shortcut to return to Mesa's default driver.

To undo the change, remove the line or set `windows-opengl-driver = system`
and restart noctty. The default and safe mode use Windows' System32
OpenGL library. Noctty never looks in the shell's working directory or
on `PATH` for the selected OpenGL library.

## D3D11 renderer beta

OpenGL remains the default, and noctty switches to this renderer on its own
when OpenGL cannot start or cannot build its renderer (see
[Starting without OpenGL](#starting-without-opengl)). The x64 and ARM64 release
builds include both renderers; `noctty +version` prints a `D3D11 beta` line
that reads `available` (or `omitted` in a build made with `-Dd3d11=false`). To
opt in, add this to your config and open a new window, tab, or split:

```ini
renderer = d3d11
```

D3D11 first tries hardware, then Microsoft's WARP software renderer if a
capable hardware device cannot be created. An unavailable D3D11 runtime or
failed software initialization falls back to OpenGL. The host banner says
which renderer a pane started on, and why, when you chose the D3D11 beta or a
fallback happened in either direction. A pane that starts on OpenGL as
configured shows no banner. Once OpenGL has failed to start, a later pane in
the same process starts on Direct3D 11 without one when it is configured for
OpenGL, or for the D3D11 beta with a background image or custom shaders, which
Direct3D 11 then leaves out. The inspector's panel
gives the tab and pane counts and no renderer name, and `+version` reports
whether the build includes the beta, not which renderer a pane uses. In a build
that includes the beta (the default), each pane's start also writes
`renderer started backend=` with `opengl`, `d3d11` or `d3d11-warp` to stderr.
`renderer = d3d11-warp` selects WARP explicitly for driver diagnostics;
`renderer = opengl` restores the default for newly created surfaces. Changing
the backend preference does not interrupt an existing terminal session.

Custom shaders, background images, Kitty graphics, and generated image
overlays use OpenGL in this beta. Configured shaders/images select OpenGL at
startup; enabling them on reload or receiving terminal image content switches
that surface to OpenGL while preserving its terminal and search state. The
surface stays on OpenGL for its lifetime after fallback. GLSL support still
depends on a build with custom shader support, as it does for the default
renderer. OpenGL fallback needs a working OpenGL 4.3 driver. If it cannot start,
a healthy D3D11 surface continues drawing text, ignores unsupported images and
effects, and shows a notice. A later config reload can retry the feature.
Unavailable devices retry fallback at five-second intervals instead of spinning.

Device removal/reset triggers resource reconstruction and re-uploads retained
atlas/buffer data. Recovery permits one hardware retry per sixty-second window,
then WARP; a later loss after that window can re-probe hardware. Failed WARP
reconstruction falls back to OpenGL. Hardware resource or presentation errors
also get a bounded WARP attempt. Presentation follows the existing Win32 UI
thread paint and power-saver policy. Occluded frames keep their render target
and probe presentation at most four times per second while visible; hidden
tabs and minimized windows suspend the renderer's draw timer.

Known limits: WARP can consume substantially more CPU under heavy output.
Its blend quantization can differ from hardware/OpenGL at glyph edges by up
to four channel levels in the default corrected-linear mode. D3D11 does not
add per-pixel translucency or custom HLSL effects. Its flip-model swap chain is
composed through DirectComposition beneath the terminal HWND's children, with
the existing host/sibling clipping. Framebuffer alpha remains ignored, so under
`background-opacity` a window with a D3D11 pane fades as a whole (a layered
window), where a window whose panes all draw with OpenGL shows only its
background translucent. While the notice banner is on screen (about
5 s by default, Windows' notification time), PresentMon on one machine
(RTX 5070 Ti) showed the pane presented as `Composed: Flip`; the banner is a
non-layered child over the pane, which the measurement points to as the
cause. Once it was gone the pane's presents were `Hardware Composed:
Independent Flip`, whether the overlay scrollbar was shown, hidden or absent. Overlay ordering, opacity,
and visible OpenGL handoff can be seen only in the maintainer desktop check below, which is optional: no
change or release requires it (the maintainer's decision, 2026-11-22), and the hidden-desktop readback,
the hidden-desktop GUI suite and multi-agent review are the evidence. GPU loss injection in
the automated harness tests the recovery path, rather than a physical GPU
reset. Hidden-desktop readback proves rendered pixels, and does not prove DWM
composition, scanout, unoccluded frame latency, monitor hotplug, or RDP behavior.

Developers can build with `-Dd3d11=false` to omit the beta backend. GPU parity
and recovery tests require `-Drenderer-test-tools=true`; those readback and
fault-injection controls are absent from normal builds. Run
`test/windows/renderer/Invoke-RendererParity.ps1` against the resulting
executable; it copies a portable run, redirects app data, and uses a hidden
desktop. On ARM64/hosts without a suitable OpenGL driver, `-WarpOnly` runs the
software-rendering lifecycle smoke, including failed GL image/effect fallback
and the command palette's theme preview, cancel and commit read back from the
renderer's frames, without claiming cross-backend parity. The Windows ARM64 workflow runs that
smoke on a native `windows-11-arm` runner; hardware Direct3D 11 on a Snapdragon
GPU has not been measured.

For a visible check on your own desktop, build a normal ReleaseFast binary and run:

```powershell
pwsh -NoProfile -File test/windows/renderer/Invoke-VisibleD3D11Check.ps1 -Binary .\zig-out\bin\noctty.exe
```

The script stages a separate portable copy, redirects app data, records pass/fail
for the palette, paste confirmation, scrollbar, quick-select, opacity 0.8, and a
Kitty-triggered OpenGL handoff. Screenshots are optional and capture displayed
pixels. `-PrepareOnly` validates staging without launching a window. It changes
only the staged config and never sets the clipboard or takes foreground.
An automated readback alone is not a passing visible-desktop check.

### Starting without OpenGL

When OpenGL cannot start for a terminal (no OpenGL driver, only the
`GDI Generic` OpenGL 1.1 that Windows falls back to, a version below 4.3, or a
pixel format or context that WGL refuses), noctty draws that terminal with the
[D3D11 renderer beta](#d3d11-renderer-beta) instead: hardware Direct3D 11
first, then Microsoft's WARP software renderer. A banner says that OpenGL could
not start, that custom shaders and images are not available, and that the
`renderer` setting chooses the renderer. Later windows, tabs and splits in
that noctty process start on Direct3D 11 without trying OpenGL and without the
banner. The cached decision applies to new terminals. A config reload retries
OpenGL for configured custom shaders, background images or retained Kitty images;
device-failure recovery also keeps its throttled OpenGL retries. This happens
whether `renderer` is unset or set to
`opengl`, and in safe mode, which uses the built-in defaults and WARP for the
Direct3D 11 fallback and its device recovery, avoiding a hardware driver that
may have caused the crash. WARP can use a
lot of CPU under heavy output. If OpenGL starts but noctty cannot build its
renderer on it (for example, a `background-image` that does not decode), that
terminal is also drawn by Direct3D 11, with a notice naming the error, and the
next one tries OpenGL again.

To skip the initial OpenGL attempt on such a machine, set `renderer = d3d11` (or
`renderer = d3d11-warp` for WARP alone) in `%LOCALAPPDATA%\noctty\config.ghostty`,
or in the `config.ghostty` beside `noctty.exe` in portable mode. Custom shaders
or a background image still request OpenGL first; remove those settings too
to skip that attempt. Kitty images received later can still request OpenGL.

Only when Direct3D 11 cannot start either does noctty stop at the startup
dialog, which reports the OpenGL failure and the Direct3D 11 error. A build
made with `-Dd3d11=false` has no fallback; its dialog says so. Earlier
releases stopped at the dialog without trying Direct3D 11.

A launch that ends at that dialog is not counted toward safe mode (see
[Session restore and recovery](#session-restore-and-recovery)), because safe
mode tries the same renderers and would fail the same way. So any number of
failed starts leaves the next launch normal and reading your config. A launch
that switched to Direct3D 11 is a normal launch.

Releases up to 1.3.132 counted those launches: after three within seven days
they started in safe mode, which failed the same way and counted again. If
you are stuck there, set `renderer` as above, then move `startup-attempts.json`
(and any `startup-attempts.json.pending-*` beside it) out of the noctty data
folder (`%LOCALAPPDATA%\noctty`, or the folder beside `noctty.exe` in portable
mode; noctty writes a new one) and start noctty again.

## Install modes

Each release publishes signed Windows artifacts for x64 and ARM64:

- `noctty-<version>-windows-<arch>-setup.exe`: installed app with Start
  menu shortcuts and app identity metadata.
- `noctty-<version>-windows-<arch>-portable.zip`: portable use without an
  installer.
- `noctty-<version>-windows-<arch>-portable.manifest.ps1`: signed hashes
  for the exact portable payload.
- `noctty-<version>-windows-<arch>-symbols.zip` (v1.3.133 and later): the
  debug symbols (PDBs) for that architecture's binaries, for reading crash
  dumps. They are not in the installer or the portable ZIP.
- `SHA256SUMS-windows-<arch>.txt`: architecture-specific checksums.

The release workflow uses Azure Artifact Signing for the installer,
portable manifest and Noctty binaries inside the portable ZIP. Downloads
through v1.4.102 still use the self-signed certificate. Checksums and GitHub
build provenance cover the ZIP container. The legacy `SHA256SUMS.txt` file
remains an x64 auto-update compatibility alias.

The Chocolatey package (`noctty`) is approved on chocolatey.org:
`choco install noctty` installs it (1.3.134 was approved on 2026-10-23). The
release workflow builds it and pushes it after WinGet, and Chocolatey reviews
each version before listing it, so a release can reach Chocolatey after the
other channels. The package runs the release's setup program for the
architecture of the machine. On ARM64 Windows it picks the ARM64 one by asking
the CPU, from the first release built after 1.3.134 (the 1.3.134 package
installs the x64 build there); see
[chocolatey-publishing.md](chocolatey-publishing.md).

[getting-started.md](getting-started.md) covers download and install,
including the SmartScreen warning. [verify-release.md](verify-release.md)
covers checksum, provenance, and signature checks.

## Paths

Runtime state lives under `%LOCALAPPDATA%\noctty\` by default. The shared
XDG helpers still honor `XDG_CONFIG_HOME`, `XDG_STATE_HOME`, and
`XDG_CACHE_HOME` when set on Windows; `%LOCALAPPDATA%` is the fallback in
the normal packaged app environment.

| Path                                       | Purpose                                                                                                                                                                                                                              |
| ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `%LOCALAPPDATA%\noctty\config.ghostty`     | User config, written on first launch.                                                                                                                                                                                                |
| `%LOCALAPPDATA%\noctty\session-state.json` | Window, tab, split, profile, cwd, and title restore state, saved only by the noctty process that owns it (see Session restore and recovery), and never in safe mode, when elevated through UAC, or with `window-save-state = never`. |
| `%LOCALAPPDATA%\noctty\layouts\`           | Named layouts, stored as one-window session-state JSON documents.                                                                                                                                                                    |
| `%LOCALAPPDATA%\noctty\crash\`             | Local crash dumps (in portable mode, `crash\` beside `noctty.exe`). Nothing here is uploaded automatically.                                                                                                                          |
| `%LOCALAPPDATA%\noctty\shell-integration\` | Installed shell-integration payloads and manual fallbacks.                                                                                                                                                                           |

[PRIVACY.md](../PRIVACY.md) describes the other files and registry entries
noctty writes, including the jump list, command palette history, and update
and startup records, and how to remove them.

The portable ZIP carries the bundled resources next to the executable. Do
not move `noctty.exe` alone out of the extracted tree; it needs the packaged
`share` resources for themes, terminfo, shell integration, and other data.

### Portable mode

Place a regular file named `noctty.portable`, `portable.txt`, or
`config.ghostty` beside the executable to opt into portable mode; a directory
with one of those names is not a marker. A freshly extracted ZIP is not
portable by default, because it ships `config-template.ghostty`, which is not
a marker. An empty `noctty.portable` is enough.

A lone `config.ghostty` is ignored when the setup installer's machine-wide
uninstall entry records the executable's directory as its `InstallLocation`, so a config file dropped
beside an installed `noctty.exe` does not move its data. `noctty.portable` and
`portable.txt` still count in an installed directory.

In portable mode, config, state, and cache live beside the executable
(`config.ghostty`, `update-state.json`, session state, crash dumps, caches).
That location takes precedence over `XDG_CONFIG_HOME`, `XDG_STATE_HOME`,
`XDG_CACHE_HOME`, and `%LOCALAPPDATA%`, so the folder moves as one unit
without leaving runtime data on the host. If `%LOCALAPPDATA%\noctty` already
holds data, startup warns that portable mode is using the adjacent data
instead; nothing is migrated.

## Shells

To open a specific shell, such as a WSL distribution, in a new tab: press
`Ctrl+Shift+P`, type `~` and part of its name (`~ubuntu`), and press Enter. The
[▾] menu next to the new-tab button lists the same profiles and opens the one
you click in a new tab.

No keybinding opens a named profile in a new tab yet. Besides the two ways
above:

- Set [`default-profile`](#default-profile-order-and-hidden-profiles), and
  `Ctrl+Shift+T` opens that profile. A `command` line outranks it (see the
  table below).
- Right-click the new-tab button to open the current profile choice in a new
  window; middle-click opens it in a split. The choice is the last profile you
  picked, else `default-profile`, else the automatic shell.
- Bind `launch_layout:<name>` to a key to open a saved
  [named layout](#named-layouts) in a new window. A layout records the profile
  each pane was opened with, not the command running in it (typing `wsl` in a
  PowerShell tab saves PowerShell). Open the tab from the profile (palette `~`
  or the [▾] menu), then run **Save Current Window as Layout…** from the
  command palette (or `save_layout:<name>`) from a window with that one tab;
  the layout then opens it on one key press, with no UAC prompt, in the noctty
  that runs the binding (so at that noctty's own level). This works for
  profiles that restore, such as a shell or a WSL distribution. A layout never
  reconnects a detected `ssh:` profile: it is saved without its profile, and
  the pane comes back as whatever a new tab opens (your `command`, else
  `default-profile` unless that is SSH, else the automatic shell). A profile
  you define that runs `ssh.exe` is restored like any other.
- A profile entry in the taskbar jump list launches noctty with that profile.
  `new_window_elevated:<profile-key>` bound to a key opens the profile in an
  elevated window, with a UAC prompt; use it only when you want that. See
  [Taskbar jump list](#taskbar-jump-list) and
  [Running elevated](#running-elevated).
- From a shell, `noctty -e wsl.exe -d Ubuntu` starts a noctty process that runs
  that command in its first window. Do not use `noctty +new-window -e ...`
  while noctty is already running: the running instance refuses a forwarded
  command and the call exits with an error (it only works when no instance is
  running, where it starts one). The installer, WinGet and Chocolatey do not put
  `noctty` on `PATH` (Scoop does): run it from the install folder as
  `.\noctty.com`, or by its full path.

The [▾] menu prints `Ctrl+Shift+1` to `Ctrl+Shift+9` beside the first nine
profiles. No default keybinding uses those chords, and nothing outside the
profile picker overlay acts on them. That overlay, with its quick slots
(`Alt+1` to `Alt+3`), has no keybinding or menu entry: it opens on the first
window of a launch that restores no session, when the environment variable
`NOCTTY_WIN32_STARTUP_PROFILE_PICKER` is `1`. Where this page says "profile
picker", it means that overlay; the palette and the [▾] menu list the same
profiles. The menu lists the profiles noctty has loaded, so its first opening
in a new window may show none.

For commands launched through `cmd.exe /C`, noctty sets
`NoDefaultCurrentDirectoryInExePath` in that wrapper's environment when it is
absent. This disables cmd's implicit executable search in the pane's current
directory, so a planted `pwsh.cmd` cannot override a `pwsh` on PATH. The guard
is inherited by descendants: clearing it before the target would restore the
unsafe search. Existing values are preserved, and direct launches receive no
new guard. Command text, `PATH`, `PATHEXT`, variable expansion, builtins and
`||` fallback retain native cmd behavior, including PATH directories containing
literal `%` or `!`. Explicit paths such as `.\tool`, and explicitly configured
relative PATH entries such as `.`, still select programs relative to the pane.

With `command` and [`default-profile`](#default-profile-order-and-hidden-profiles)
unset, a new tab runs the first of these that is found:

1. `pwsh.exe` (PowerShell 7+) on `PATH`.
2. Windows PowerShell, from the Windows system directory.
3. `cmd.exe`, from the Windows system directory.

WSL is never part of this order. The lookup only reads filesystem metadata and
launches nothing. It skips relative `PATH` entries, network shares, device paths,
mapped network drives, removable/optical media and folder links, including links higher up in a `PATH`
entry. The kernel rejects reparse traversal before reading a target, so an
unchecked folder link cannot contact a share during detection. A `pwsh.exe` that
is a Microsoft Store App Execution Alias counts only while the file it points
at exists; an alias left behind by an uninstalled package is passed over, and
so is a directory or a symlink named `pwsh.exe`. Windows PowerShell and
`cmd.exe` come from the system directory rather than `PATH`, so an earlier
`PATH` entry cannot replace them. The profile picker finds `pwsh.exe` with the
same `PATH` search and takes those two shells from the same directory, so it
lists the executable a new tab runs. `noctty --safe-mode` always starts
`cmd.exe /D`: recovery must work when the user's PowerShell profile is what
broke, and Command Prompt loads no profile (`/D` also skips the `AutoRun`
command that a registry value or Clink can hang there). The profile
picker, its dropdown check mark and a right or middle click on the new-tab
button start on the profile this default runs, or on the one
`default-profile` names; a `command` you set does not move that choice. Once
you choose a profile in the picker, the palette or a quick slot, they start on
that one instead, and a reload that changes `default-profile` moves them only
until you do.

Discovery also skips drive aliases that map to a folder, such as `subst` drives.
In safe mode, right or middle click deliberately opens the plain Command Prompt
profile, whose arguments do not include `/D`; the first tab and plain new-tab
button retain the recovery command.

These discovery restrictions do not change explicit commands: paths through
local junctions (such as Scoop's `current` directory) still work when configured.
In safe mode, reloading or saving Settings keeps recovery active until restart;
a saved config repair takes effect at that restart. Theme picks in the command
palette are saved for restart too, without previewing or applying user config.
Settings still displays the recovery defaults after saving; restart to see the
repaired file's values. Recovery saves patch the edited keys without loading
the file for conflict reconciliation.

The profile picker detects:

- PowerShell 7+ (`pwsh.exe`)
- Windows PowerShell (`powershell.exe`)
- Command Prompt (`cmd.exe`)
- Git Bash
- WSL distributions, when `wsl.exe` is installed and responsive

A shell you open from the picker, the command palette or a quick slot starts
in your home folder (a WSL one in its Linux home, `--cd ~`), whatever
`working-directory` says and whichever folder noctty itself was started from
(for the Start menu shortcut, the install folder). To start one somewhere
else, define it as a [user profile](#user-profiles) with
`profile-working-directory`. A restored pane goes back to the last folder its
shell reported.

By default, noctty sets `PWD` in the child environment when it knows the
starting directory. If a program such as Yazi or herdr should manage that
variable itself, set `inject-pwd = false` and open a new pane. This keeps the
same starting directory. A `PWD` inherited from Windows or set through
`env` or `profile-env` still reaches the child.

Shell integration is automatic for PowerShell and for directly launched
Unix-like shells such as Git Bash. WSL sessions manage their own
integration inside the distribution. PowerShell integration emits OSC 7
working-directory updates and OSC 133 prompt markers.

noctty injects no shell integration into `wsl.exe` profiles, so a WSL shell reports
no working directory until its startup file does, so a new tab or split from
it starts in the profile's own directory (the home folder for the built-in WSL
profiles, which launch with `--cd ~`), not where you were. To report the
directory, add the recipe Windows Terminal documents to `~/.bashrc` or
`~/.zshrc` in the distribution:

```bash
# bash
PROMPT_COMMAND=${PROMPT_COMMAND:+$PROMPT_COMMAND; }'printf "\e]9;9;%s\e\\" "$(wslpath -w "$PWD")"'

# zsh
keep_current_path() { printf "\e]9;9;%s\e\\" "$(wslpath -w "$PWD")" }
precmd_functions+=(keep_current_path)
```

`wslpath -w` prints `\\wsl.localhost\<distro>\home\me`, which noctty takes as
that distribution's `/home/me` (see the
[capability matrix](windows-capability-matrix.md#shell-integration)). The
parser accepts it (it has a unit test for exactly this form), but the snippet
was not run end to end through `wsl.exe` for this page. It reports the
directory only; OSC 133 prompt and command marks still need a shell
integration of their own.

A Kitty image that a WSL program names by a Linux path (`/tmp/image.png`,
`/mnt/c/...` included) or a `\\wsl.localhost` or `\\wsl$` path is not drawn;
a drive-absolute path on a local Windows drive, such as
`C:\Users\me\image.png`, is accepted. Like every Kitty image, it also needs a
ConPTY that passes Kitty commands (use the bundled one) and the OpenGL
renderer. See
[A Kitty image sent by file path is not drawn](#a-kitty-image-sent-by-file-path-is-not-drawn).

For `cmd.exe`, noctty wraps the inherited `PROMPT` (or cmd's `$P$G` default)
so the shell emits OSC 133 A/B prompt marks and an OSC 9;9 working-directory
report; a `PROMPT` set through `env = PROMPT=...` is applied afterward and
replaces the wrapper. When the shipped `noctty-shell-integration.lua` is present,
noctty prepends its Lua directory to `CLINK_PATH`, preserving existing entries.
That only makes the script discoverable once Clink is already active through
autorun, `clink inject`, or an explicit Clink launch; noctty never injects or
launches Clink. When loaded, the script adds OSC 133 C/D command marks and the
exit code before the next prompt. It also wraps the final normal prompt after
Clink filters, so themes which replace the prompt and stop the filter chain keep
prompt and cwd marks. Existing OSC 133 A marks are respected, and right and
transient prompts are left alone. This final-prompt hook uses Clink's guarded
`_internal._filter_prompt` seam (verified with Clink 1.9.34); versions without it
retain the PROMPT fallback and C/D hooks. Exit codes are truthful only while Clink's
`cmd.get_errorlevel` setting is enabled (its default). Without it, prompt
navigation and cwd reporting still work, but there are no command-finish marks
or exit codes.

After a resize at a Clink prompt, the prompt is on screen once. Clink moves up
to where its prompt starts after every resize, clears below and draws the
prompt and the line you were typing again, and a theme that calls
`clink.refilterafterterminalresize()` gets its prompt filters run again, and its
prompt drawn again, once the size has held for 1.5 seconds. The prompt marks
keep `redraw=0`, so noctty leaves the old prompt in place for Clink to draw
over: measured with Clink 1.9.34, clearing it first (the OSC 133 default) made
Clink start its redraw one row too high and overwrite the line above the
prompt. One limit is Clink's own: with a prompt wider than the window and a
line typed after it, narrowing makes Clink scroll the line sideways, and
widening again can leave the prompt's first row on screen twice. ConPTY's own
console buffer holds the same duplicate, so noctty shows what the console
holds.

Caveats: on a UNC working directory `$P` yields `\\server\share\dir`, which
noctty reports unchanged, but cmd.exe itself cannot use a UNC cwd (it warns and
falls back), so a new cmd tab or split will generally not land on the share. A
`PROMPT` ending in an odd number of `$` gets a `$S` (one space) inserted before
the closing mark so cmd does not pair the dangling `$` with the mark's `$E`.
`PROMPT` is session-wide, so `echo on` batch runs and `cmd /c` children can
echo the wrapped value and emit spurious OSC 133 marks.

With OSC 133 shell integration active, the command palette also offers:

- `jump_to_prompt:-1` / `jump_to_prompt:1` (`Ctrl+Shift+PageUp` /
  `Ctrl+Shift+PageDown`): previous / next prompt.
- `copy_last_command_output` (no default keybind): copy the last completed
  command's output. Needs OSC 133;C and OSC 133;D boundaries.
- `insert_last_command` (no default keybind): put the last recoverable
  single-line command back on the prompt without submitting it. Needs OSC
  133;B and OSC 133;C boundaries; noctty never reads or modifies the shell's
  line editor. It refuses on the alternate screen, while a command is running,
  and when no OSC 133;B input mark is outstanding (pressing Enter, or pasting
  a line terminator, consumes the mark until the shell draws the next prompt,
  which matters for the A/B-only cmd.exe integration), and it rejects text
  that is empty, multi-line, over 4096 bytes, or carries control or invisible
  formatting characters. It does not press Enter, by design: OSC 133 marks
  carry no provenance, so any program that can print (a file you `type`, a log
  you tail, a host you SSH into) can forge a complete A/B/C/D lifecycle around
  text of its choosing and have it retained as "the last command". The text is
  inserted the way a clipboard paste is (bracketed when the terminal asked for
  it); you read what landed on the prompt and submit it yourself.

After a resize or repaint, ConPTY can redraw the whole screen and retag
previously marked cells as output, so a recovered command or output region may
occasionally be unavailable or truncated afterward.

`utf8-console` (`auto`, `always`, `never`) controls UTF-8 setup for bare
interactive `cmd.exe` launches and for Windows PowerShell 5.1 and PowerShell 7
sessions. `auto` (the default) enables UTF-8 unless the machine ANSI or OEM
code page is a legacy CJK page (932, 936, 949, 950, or 1361); `always` ignores
that guard; `never` leaves the encoding alone. The cmd preamble applies only to
an interactive launch with no `/c`, `/r`, or `/k` payload: option switches such
as `/d`, `/q`, and `/v:on` are kept in order ahead of it, and it is a no-op
when the console already uses code page 65001. It runs `chcp.com` by its full
path in the Windows system folder, so a `chcp.bat` or `chcp.cmd` in the folder
a pane starts in never runs; on a system whose folder path would need quoting
inside the command (a space or a cmd special character), the preamble is left
out. The PowerShell half runs inside the injected shell-integration script, so
it does nothing with `shell-integration = none` or a command line that
injection declines (`-Command` other than a Developer PowerShell's, `-File`,
`-EncodedCommand`, `-NonInteractive`). WSL and Git Bash are unaffected.

WSL appears in the picker but never becomes the default shell implicitly,
because `wsl.exe --status` can report a healthy installation even when
launching a session would fail. To make it the default:

```ini
command = wsl.exe
```

A session that `wsl.exe` starts sees the same terminal as one that `cmd.exe`
does. `wsl.exe` passes a Linux process only the Windows variables that
`WSLENV` lists, so noctty adds `COLORTERM`, `TERM_PROGRAM` and
`TERM_PROGRAM_VERSION` to the `WSLENV` of a WSL launch, each with the `/u`
flag so that a Windows program started from inside WSL does not get the Linux
values back. It adds `TERM` too when the distribution has a terminfo entry for
noctty's `term`, which noctty asks the distribution itself with `infocmp`; the
answer is remembered until noctty exits, so install the entry first, then
start noctty again. For an implicit distribution, noctty reads the current
default's ID from `HKCU\Software\Microsoft\Windows\CurrentVersion\Lxss`
(`DefaultDistribution`) and includes it in the cache key. A different default
ID uses a separate cache entry. The probe reads that registration's
`DistributionName` and selects it with `--distribution <name>`; a changed name
also uses a separate entry. If a recheck observes a different default or name,
that launch keeps the fallback.
The session itself stays implicit, so a concurrent change after the final
check can still affect which distribution starts. If the ID or name cannot be
read or the name is outside WSL's `[A-Za-z0-9._-]` character set (1–256
characters), the launch uses an unpinned, uncached probe. No registry value is
changed.
The long name selector and `--exec` are documented since
[Windows build 17666](https://learn.microsoft.com/en-us/windows/wsl/release-notes#build-17666),
before noctty's Windows 10 1809 floor. Noctty does
not inject `--distribution-id`, which was added in
[WSL 2.4.4 (pre-release)](https://github.com/microsoft/WSL/releases/tag/2.4.4)
and first shipped in a stable release with
[WSL 2.4.10](https://github.com/microsoft/WSL/releases/tag/2.4.10).
To give a distribution the entry, compile
`share/terminfo/ghostty.terminfo` from the noctty folder with `tic -x` inside
it. Without the entry `TERM` stays `xterm-256color`, the value `wsl.exe` sets,
and the other three are still forwarded. The first WSL tab of a stopped
distribution waits up to 15 seconds for the probe, plus up to 5 seconds for
termination cleanup, before starting its shell. Tabs already waiting on that
probe share its outcome; if it times out, they all keep `xterm-256color`
without starting another probe. A new launch can try again. Timeouts and WSL's
own failures (exit `-1`, including an invalid command-line argument) are not
cached as missing terminfo.
Entries already in `WSLENV`, their flags and their order are kept, and a
`WSLENV` set with `env` in the configuration is the one extended. A `TERM` set
with `env` is forwarded as it is. To keep one of these variables out of WSL,
list it with `/w`, for example `env = WSLENV=TERM_PROGRAM/w`. A pane that
noctty starts with WSL's older `bash.exe` launcher (the one in the Windows
folder, or the WindowsApps alias; a bare `bash` counts when the first `bash` on
the pane's `PATH` is that launcher) gets the same three variables, but noctty
does not ask its distribution for a terminfo entry, so its `TERM` stays
`xterm-256color` unless `env` sets one. Other ways into WSL are not changed: a
distribution's own launcher such as `ubuntu.exe`, `cmd /c wsl`, and a WSL
shell started from inside cmd or PowerShell.

An existing `/w` entry stays Windows-only; noctty does not override that
choice. Automatic `TERM` probing uses the launch environment and working
directory, including `--cd`, and caches answers separately for different
environments or directories, including for implicit distribution selections.
The optional probe resolves only a local `.exe`;
if resolution would need a network/device path, a mapped network drive, or
reparse traversal (including directory symlinks and junctions),
it keeps the fallback. For shell-form commands, automatic `TERM` is limited
to a single `wsl.exe` command without variable expansion, redirection,
command operators, or ambiguous quote/backslash sequences. Complex shell
commands and a bare `wsl` without `.exe`
still receive the identity variables, but keep WSL's default terminal type.
Shell-form launches also keep the fallback when a CMD AutoRun hook is present
or cannot be checked: the hook may change the environment before WSL starts,
and noctty preserves its normal execution rather than running it twice.
The probe uses the exact executable without `PATHEXT` script fallback and
honors CMD's `NoDefaultCurrentDirectoryInExePath` choice. Per-tab surface IDs
do not split the cache unless the user lists them in `WSLENV`.
Direct launches keep the fallback if their prepared executable is still a
bare or relative name: Windows process search can select a different binary
from the probe's shell search.

`ssh.exe` is different. It sends the PTY's `TERM` by itself, and the other
variables travel only through the opt-in `ssh-env` shell integration feature
(`SendEnv`, which the server must accept), with `ssh-terminfo` choosing the
`TERM` for hosts that have the entry.

## SSH hosts

noctty reads `%USERPROFILE%\.ssh\config` read-only whenever Windows
profiles are refreshed. Each concrete alias on a `Host` line appears as
`SSH: <alias>` in the profile picker and `Connect to <alias>` in the
universal palette. Opening either runs the system `ssh.exe` with the alias
as its only argument, in a new tab in your home directory. Set
`ssh-config-hosts = false` to remove these entries.

- Only `Host` lines are read. A line may carry several aliases. Wildcard or
  negated patterns, and aliases that are not plain printable ASCII, are
  skipped.
- Every other keyword (`HostName`, `User`, `Port`, `ProxyCommand`, and the
  rest) is left to `ssh`, which reads the same file. `Match` blocks are
  ignored, including their `Include` lines.
- `Include` files are read one level deep, up to 16 files. Relative paths
  start at the `.ssh` directory; absolute and `~/` paths are accepted. A
  leading `"` groups one path containing spaces, as in OpenSSH. A backslash
  is a path separator, not an escape.
- An include is skipped before it is opened when it is globbed, UNC
  (`\\server\share`), a device path (`\\?\`, `\\.\`), or a mapped network
  drive letter. The drive check uses `GetDriveTypeW`, which answers from the
  local mount table without contacting the server. It misses a directory
  junction or `subst` alias with a remote target, but the bounded worker
  still keeps that open off the UI thread. Skipped glob Includes emit a warning
  once, sharing the warning budget for unreadable SSH configuration files.
- The root config and `Include` opens run off the UI thread under one shared
  50 ms refresh budget. A slow or blocked path is skipped; a later profile
  refresh can retry it.

Activating an entry runs `ssh <alias>`, so whatever the alias resolves to in
your SSH configuration takes effect, including any `ProxyCommand` or
`LocalCommand`, which run locally. noctty adds no execution of its own; it
turns the file into a one-click surface.

SSH entries run without shell integration, which is injected into a local
shell and cannot apply to a remote session. Session restore does not reopen
them: an SSH pane comes back as the default shell rather than dialing out
unattended. Restore does not connect for `default-profile = ssh:<alias>`
either: a restored pane that would run it gets the automatic shell, while a
new tab or window still connects. SSH entries sort after the detected shells,
your own [user profiles](#user-profiles) and the
[Visual Studio developer shells](#visual-studio-developer-shells). `profile-order` can move any
profile, an SSH entry included, and `profile-hidden` can take one out of the
lists (see [Default profile, order and hidden profiles](#default-profile-order-and-hidden-profiles)).
The older `NOCTTY_WIN32_PROFILE_ORDER` environment variable is used only when
`profile-order` is unset, and orders the detected shell profiles only. There
is no bundled SSH client, secrets vault, or fleet/connection management.

## Visual Studio developer shells

When Visual Studio 2017 or later is installed, the profile picker and the
command palette also list each instance's developer shells, as Windows
Terminal does:

- **Developer Command Prompt for VS 18** runs
  `cmd.exe /k ""<install>\Common7\Tools\VsDevCmd.bat" -startdir=none -arch=x64 -host_arch=x64"`.
  The extra pair of quotes, which cmd takes off, keeps an install path with
  `&` or `^` (or with a parenthesis and no space) whole, where Windows
  Terminal's line splits it.
- **Developer PowerShell for VS 18** runs PowerShell 7 when it is installed,
  else Windows PowerShell, as
  `-NoExit -Command "&{Import-Module '<install>\Common7\Tools\Microsoft.VisualStudio.DevShell.dll'; Enter-VsDevShell '<instance id>' -SkipAutomaticLocation -DevCmdArguments '-arch=x64 -host_arch=x64'}"`.

The name ends in the product line (`2022`, `18`), then the instance's
nickname in parentheses when it has one, else a channel other than Release in
brackets (`[Preview]`). Both shells start in your home directory
(`-startdir=none` and `-SkipAutomaticLocation` keep the scripts from moving
it) and set up the tools for the architecture noctty runs on: x64, or on ARM64
`-arch=arm64` with `-host_arch=arm64` from Visual Studio 17.4 (`x64` before,
when its tools ran only under emulation). A shell is listed only when its
script is there (`VsDevCmd.bat`; the DevShell module, which Developer
PowerShell needs and which came with 16.2), and only for an install on a local
drive, reached without a junction or symbolic link.

noctty asks Visual Studio's Setup Configuration API (the one `vswhere` and
Windows Terminal use), which reads what the Visual Studio Installer recorded.
Nothing is started to find the instances: not `vswhere`, `VsDevCmd.bat` or
`Enter-VsDevShell`. A machine without Visual Studio lists none and reports
nothing.

```
# One of newest (the default), all or none:
visual-studio-profiles = all
```

- `newest` lists the newest instance's pair and hides the others, as Windows
  Terminal does: a hidden pair is not in the picker, the palette, the jump list
  or the quick slots, but a saved session or `default-profile` that names one
  still starts it. If the newest instance has neither script, the next one
  that has one is shown.
- `all` lists every instance, newest first (by version, then by install date).
- `none` lists none, and Visual Studio is not asked.

Their keys are `vs:<instance id>:cmd` and `vs:<instance id>:pwsh`, where the
instance id is the one Setup Configuration gives (eight hex digits, the
`Enter-VsDevShell` argument above). It stays the same across Visual Studio
updates, so a saved session, `default-profile = vs:<instance id>:cmd`,
`profile-order` and `profile-hidden` keep naming the same install. Session
restore brings these panes back. They are listed after your own user profiles
and before the SSH hosts.

`vs:newest:cmd` and `vs:newest:pwsh` name the newest instance's shells in
`default-profile`, `profile-order` and `profile-hidden`, so such a line keeps
working after Visual Studio is reinstalled or on another machine. A key that
names one profile directly, as `new_window_elevated:<key>` does, needs the
instance id. A pane started this way remembers the instance it ran. They
name the first instance, newest first, that has that shell, whether
`visual-studio-profiles` shows it or not; under `none` they name nothing.
When Setup Configuration answers only in part (an instance it could not
read is left out), `default-profile = vs:newest:...` is not used, since the
newest instance may be the one missing: the automatic default starts, the
config's problems say why, and a reload asks again. A `vs:<instance id>`
key that came back still starts.

```
default-profile = vs:newest:cmd
profile-hidden = vs:newest:pwsh
```

New Elevated Window for one of these shells names it to the elevated process
(`--default-profile=vs:<instance id>:cmd`), which finds the instance itself, so
the `cmd.exe /k` line above reaches it as written. A `--visual-studio-profiles`
option on noctty's command line is passed on with it. When UAC would run the
elevated window as another account (a standard user entering an
administrator's credentials), that account reads its own config, which may
say `visual-studio-profiles = none`, so the shell's command is passed instead
(`--command=direct:...`), quoted again in the standard way. cmd then mangles
an install path with `&` or `^` in it, or one with no space and `(`, `;`, `,`
or `=`. That case was not run here (it needs a second account at the UAC
prompt).

The Developer Command Prompt gets cmd's shell integration. The Developer
PowerShell gets PowerShell's, which Windows Terminal does not give it: noctty
runs the `-Command` script above first, exactly as it runs on its own, and
loads the integration after it. Its prompts then carry OSC 133 marks and
report the folder with OSC 7, so a split of it runs the same Developer
PowerShell in the folder it is in (`-SkipAutomaticLocation` keeps it there), a
new tab opens your default shell there, and a restored pane goes back to it.
With `shell-integration = none` the script runs alone, as before. If your
PowerShell profile sets `$ErrorActionPreference = 'Stop'` and the script fails
(the module cannot be loaded, or `Enter-VsDevShell` reports an error), that
error ends the `-Command` script before the integration loads.

That script is the one `-Command` line noctty adds integration to, because
noctty wrote it and it changes nothing the integration relies on (the prompt,
the folder). noctty recognises it by its exact form, wherever the line comes
from, so a user profile, a `command` line or `-e` that uses exactly the
generated line also gets the integration (`shell-integration = none` turns it
off). The recognised forms are the generated line for any install path and
instance id with one of the three architecture pairs noctty generates
(`-arch=x64 -host_arch=x64`, `-arch=arm64 -host_arch=arm64` and
`-arch=arm64 -host_arch=x64`), whichever architecture noctty itself runs on.
Any other `-Command` line runs as written without marks, including the line
Windows Terminal generates (which quotes with `"""`). To change a shell
(another architecture, another start directory), define a
[user profile](#user-profiles) with your own line and hide the generated one
with `profile-hidden`; a changed line runs without marks unless it still
matches one of the recognised forms (switching among those three architecture
pairs, for example, keeps the marks).

## User profiles

Besides the shells it detects, the profile picker and the command palette
list profiles you define in your config. A profile has an id, and every line
that belongs to it starts with that id and a colon. One line is enough:

```
profile-command = py312: cmd.exe
```

That adds a profile shown as `py312` that runs Command Prompt. More lines give
it a label, a starting folder and environment variables:

```
profile-command = py312: cmd.exe
profile-name = py312: Python 3.12
profile-working-directory = py312: %USERPROFILE%\src
profile-env = py312: PATH=C:\Python312;C:\Python312\Scripts;%PATH%
```

noctty lists [Visual Studio's developer shells](#visual-studio-developer-shells)
by itself. To make one of them what new tabs open, write
`default-profile = vs:newest:cmd`.

### The four lines

- `profile-command` defines the profile. Its value is a Windows command line,
  the same text as the Command line of a Windows Terminal profile or a
  shortcut's Target. Everything after the id's colon is used exactly as
  written: nothing is unquoted or unescaped. noctty starts the program with
  that line, without a `cmd.exe /C` wrapper, so cmd.exe's own quoting reaches
  cmd.exe unchanged. When noctty has to change the arguments (PowerShell shell
  integration, the WSL directory option, the UTF-8 preamble of a plain
  `cmd.exe`), the changed arguments are quoted again in the standard way. The
  `direct:` and `shell:` forms of `command` are not accepted here.
- `profile-name` is the label in the picker and the palette. Without it the id
  is shown. Quotes around the whole label are removed.
- `profile-working-directory` takes the values `working-directory` takes:
  `home`, `inherit`, or a folder (`~/` is your home folder; forward slashes
  work; a folder with spaces needs no quotes). Without it, a profile opened
  from the picker or the palette starts in your home folder. `home` and a
  folder also hold for a split of the profile, though a split still takes its
  source pane's folder when `split-inherit-working-directory` is on. For a
  profile that runs `wsl.exe`, home is the Linux home folder (`--cd ~`), as
  for a detected WSL profile. `inherit` follows the current tab's folder where
  the `*-inherit-working-directory` settings allow it. With no tab to follow,
  the `working-directory` setting decides (by default, the folder noctty was
  started from).
- `profile-env` sets one environment variable for this profile,
  `<id>: KEY=VALUE`. Repeat it for more. Names are compared without case, as
  Windows does: a later `Path=` replaces an earlier `PATH=`, and a profile
  `PATH` replaces a `Path` set with `env`. `<id>: KEY=` takes back this
  profile's `KEY`, for example one a shared file set. It does not remove a
  variable that `env` or Windows gives every shell. `<id>:` takes back all of
  the profile's variables. A profile `PATH`, like an `env` one, is the whole
  `PATH` the shell gets: noctty no longer puts its own folder first, and
  `%PATH%` holds that folder only where your `PATH` already does. If you run
  `noctty` from such a profile's shell, put the folder in the value yourself;
  `GHOSTTY_BIN_DIR` still names it.
- `%NAME%` in `profile-command`, `profile-working-directory` and `profile-env`
  values is replaced by the value the shell would get without this profile:
  Windows' variables with your `env` lines applied. So `%PATH%` keeps your
  search path, including folders an `env` line put on it, and `%USERPROFILE%`
  is your user folder. A name that is not set stays as written. Each value is
  replaced once, so a profile cannot use a variable it sets itself. `env`
  values are not expanded: `env = PATH=C:\tools;%PATH%` passes the text
  `%PATH%`. Quote a path holding a variable that may expand to spaces:
  `"%USERPROFILE%\tools\init.cmd"`.

Only whole lines that start with `#` are comments. A `#` later in a line is
part of the value. A line can be at most 4094 bytes long; a longer one is
reported and skipped.

### Ids, renaming and removing

Ids are 1 to 64 ASCII letters, digits, `.`, `_` or `-`, compared without case.
Some are taken because they already name a detected profile or a reference:
`pwsh.exe`, `powershell.exe`, `cmd.exe`, `git-bash`, `wsl-default`, `pwsh`,
`powershell`, `powershell-7`, `powershell-core`, `windows-powershell`, `ps`,
`git`, `gitbash`, `cmd`, `command-prompt`, `wsl`, `default-wsl`,
`wsl-distro`, `distro`, `user`, `ssh` and `vs`.

Saved sessions and layouts remember a profile by its id, so change
`profile-name` freely. A new id is a new profile: saved tabs of the old one
open your `default-profile`, or the automatic shell when none is set.

`profile-command = <id>:`, with nothing after the colon, removes a profile
together with its other lines, including lines a file read later adds for it.
`profile-command =` removes every profile defined before it. A later
`profile-command` line for the same id brings the profile back, with its other
lines.

A line that cannot be used is reported as a config problem with its file and
line, and ignored: one without an id (a forgotten id often looks like a drive
letter, `profile-command = C:\Tools\x.exe`), a taken id, a `direct:` or
`shell:` command, a command with no program, or text that is not UTF-8
(save the file as UTF-8). The message never shows the rest of the line, which
may hold a token. A `profile-name`, `profile-working-directory` or
`profile-env` line whose id no `profile-command` line names is reported too.
A command that is empty only once its `%NAME%` variables are expanded is left
out of the picker and written to the log.

### cmd.exe quoting and copying from other terminals

**cmd.exe quoting.** cmd.exe reads its own command line with its own rules.
If the path of the batch file after `/k` holds `&` or `^`, or holds `(`, `;`,
`,` or `=` and no space, cmd splits the path: it reports something like
`'D:\R' is not recognized`, or runs the wrong thing. Put one more pair of
quotes around everything after `/k`, which cmd takes off again:

```
profile-command = vs19: cmd.exe /k ""D:\R&D Tools\BuildTools\Common7\Tools\VsDevCmd.bat" -startdir=none -arch=x64 -host_arch=x64"
```

This form works for any path, so you can always use it.

**From Windows Terminal.** Copy the Command line field from the profile's page
in Windows Terminal's Settings, which shows the line itself. If you copy from
settings.json instead, first turn each `\"` into `"` and each `\\` into `\`.
`startingDirectory` becomes `profile-working-directory`, and each
`environment` entry becomes a `profile-env` line. Icons and appearance do not
carry over.

**From WezTerm.** Write `args` as one command line. Separate the strings with
spaces, and put a string that holds a space in double quotes. Inside such a
string, write each `"` as `\"`; single quotes do not group anything on a
Windows command line. An empty string is `""`, and a quoted string that ends
in `\` needs `\\` before its closing quote. `cwd` becomes
`profile-working-directory`, each `set_environment_variables` entry becomes a
`profile-env` line, Lua's `\\` is `\`, and `.. os.getenv('PATH')` is
`%PATH%`. For example:

```lua
args = { 'pwsh.exe', '-NoLogo', '-NoExit', '-Command', '& { Import-Module "C:/Tools/My Module.dll" }' },
```

```
profile-command = devps: pwsh.exe -NoLogo -NoExit -Command "& { Import-Module \"C:/Tools/My Module.dll\" }"
```

These are the standard Windows rules, which PowerShell, Python and most
programs follow. cmd.exe has its own rules (above).

### Shared files, and sharing a config with Ghostty

A file named with `config-file` is read after the whole file that names it, so
a line in your main config cannot change what that file sets. Put your changes
in a second file listed after it:

```
config-file = team.ghostty
config-file = mine.ghostty
```

```
# team.ghostty
profile-command = buildbox: ssh.exe build-01
profile-command = legacy: cmd.exe /k C:\legacy\env.cmd
```

```
# mine.ghostty
profile-command = legacy:
profile-name = buildbox: Build Box (mine)
profile-working-directory = buildbox: C:\src
```

The ids are the words before the colon on the shared file's `profile-command`
lines. Everything you do not change, and whatever the team adds later, still
comes from the team's file. On noctty's command line, `--profile-*` options
also lose to included files, so define profiles in files.

Ghostty on macOS or Linux reports every line it does not know, in any file it
reads, and `config-file = ?x` only skips a file that does not exist. If you
share `ghostty\config` with Ghostty on another machine, put profile lines in
`%LOCALAPPDATA%\noctty\config.ghostty`, which noctty reads after
`ghostty\config` and Ghostty never reads.

### Order, restore and limits

User profiles are listed after the detected local shells and before Visual
Studio's developer shells and the SSH hosts, in the order of their first
`profile-command` line, unless
`profile-order` moves them (below). A session or a named layout remembers a
pane's profile by its id (`user:<id>`); a saved pane that names an id that is
gone, or removed, comes back running your `default-profile` (or the automatic
shell when none is set), as a pane whose shell was uninstalled does. A restored pane returns to the directory it was in. A tab or
split that an automation command opens from a user profile pane keeps the
command and environment that pane started with, even after a reload; an
ordinary split reads the profile's current definition.

### Default profile, order and hidden profiles

```
default-profile = py312
profile-order = py312
profile-order = pwsh
profile-hidden = wsl:docker-desktop
```

`default-profile` names the profile a terminal runs when nothing else chose
one, in place of the automatic shell above: the first window, a new tab
(Ctrl+Shift+T), a new window, the quick terminal, a split of a pane that runs
no profile, and a restored pane whose profile no longer exists. It brings the
profile's command, its `profile-env` variables and its
`profile-working-directory`; a profile without a directory of its own starts
where `working-directory` and the `*-inherit-working-directory` settings say,
as `command` does. A directory the launch asks for with `--working-directory`
(Explorer's "Open noctty here", a jump-list recent folder, or the option on a
second `noctty` that hands its arguments to a running one), or the directory
`noctty +new-window` runs in, wins over the profile's
`profile-working-directory`. A second `noctty` that names no directory (from
the Start menu, say) opens in the profile's directory, as the first one did.
An SSH profile always starts in your user profile directory. The pane remembers the profile, so its splits
and a restored session run it again (except a detected `ssh:` profile, which
restore never reconnects; a user profile that runs `ssh.exe` is restored like
any other), and the profile picker opens on it until you choose another there.

Settings sets it too: Shell > Default profile lists Automatic and the
profiles the picker shows. Choosing one writes a single `default-profile`
line with the profile's key (`user:py312`, `pwsh.exe`, `wsl:Ubuntu`), so
renaming the profile keeps it selected; Automatic removes the
`default-profile` lines from the file Settings saves to. A value the file
already has stays as written until you choose another profile. One that
starts a profile the list does not show (an `ssh:` alias that is not in your
SSH config) shows that profile's name, and one that names nothing that can
start here (an `ssh:` value where `ssh.exe` cannot be found, say) is shown as
written, marked "(not found)". A `vs:` value that could not be looked up
when the config was read (Visual Studio's Setup Configuration did not answer
in full) is shown as written, without the mark, until a reload asks again.
A Default command, when set, wins over it, as the table below says.

The dropdown's profiles are the ones the open terminal windows have found.
With no terminal window open (Settings alone), or until the first window's
search for shells finishes, it shows only Automatic and the saved value. A
window opened from a taskbar profile entry or with New Elevated Window runs the
profile it was opened for, but its Settings shows and saves the
`default-profile` of your config files: a choice saved there is written to
the file, while new tabs in that window keep starting the profile it was
opened for.

`profile-order` lists profiles first in the picker and the palette, in the
order of its lines, and `profile-hidden` takes profiles out of the picker, the
palette, the [▾] menu, the taskbar jump list and the quick slots. A hidden
profile still runs where something names it: `default-profile`, a restored
session or layout, `new_window_elevated:<key>`, a split of a pane that runs
it. A quick slot pinned to it keeps the pin but does not show it.

All three take a profile by its key: the id of one of your profiles (`py312`,
or `user:py312`), a detected profile's key (`pwsh.exe`, `powershell.exe`,
`cmd.exe`, `git-bash`, `wsl-default`, `wsl:<distribution>`, `ssh:<alias>`,
`vs:<instance id>:cmd`, `vs:<instance id>:pwsh`), `vs:newest:cmd` or
`vs:newest:pwsh` for the newest Visual Studio, or a short name (`pwsh`,
`powershell`, `git`, `cmd`, `wsl`). In `profile-order`
and `profile-hidden`, `wsl` names every WSL profile. A WSL distribution is
always written `wsl:<distribution>`. Labels are not references, because they
can change. `noctty +list-profiles` prints the keys
(see [Listing profiles](#listing-profiles)). A value that cannot name a profile (a typo, an id no
`profile-command` line defines, a comment after the value) is reported as a
config problem. One that names a shell this machine does not have
(`wsl:docker-desktop`, an `ssh:` host, a `vs:` key) is not, so a shared config
loads quietly everywhere. `default-profile` finds its profile without listing any:
`wsl:Ubuntu` starts `wsl.exe -d Ubuntu` without asking WSL for its
distributions, and `ssh:<alias>` starts `ssh.exe <alias>` without reading the
SSH config. A `default-profile` that names no profile that can start here is
reported as a config problem, and the automatic shell runs. If Visual Studio's
Setup Configuration fails when a `vs:` key is looked up, that is reported
instead, and the automatic shell runs until the config is reloaded.
`NOCTTY_WIN32_DEFAULT_PROFILE` still chooses where the picker starts when
`default-profile` is unset, and `NOCTTY_WIN32_PROFILE_ORDER` still orders the
detected shells when `profile-order` is unset.

What a new terminal runs, highest first:

| Rank | Setting                   | Where it applies                                                                                                                                                                                                                                                                                  |
| ---- | ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1    | `initial-command`, `-e`   | The first window of the launch only.                                                                                                                                                                                                                                                              |
| 2    | Session or layout restore | The profile and the directory the pane was saved with. A pane whose profile is gone, or an SSH pane (never reopened), falls through to rank 4 or below, in its saved directory; an SSH `default-profile` is skipped there (rank 6).                                                               |
| 3    | A profile you choose      | The picker, the palette, a quick slot, the [▾] menu, `new_window_elevated:<key>`, and a tab or split an automation command opens from a pane (it keeps that pane's launch).                                                                                                                       |
| 4    | `command`                 | From any config file or the command line. Set in a file together with `default-profile`, it wins and the unused `default-profile` is reported as a config problem; `--command` on the command line wins without one, and `--command=` (empty) undoes any file's `command`, an included one's too. |
| 5    | `default-profile`         | Everything else: a new tab, a new window, the quick terminal, a split of a pane that runs no profile.                                                                                                                                                                                             |
| 6    | The automatic shell       | PowerShell 7, else Windows PowerShell, else Command Prompt.                                                                                                                                                                                                                                       |

Safe mode reads none of your config, so it never runs a default profile.
`default-profile`, `profile-order` and `profile-hidden` are not accepted from
a second `noctty` that hands its arguments to a running one (single-instance
forwarding). On the command line, `default-profile`, `command` and
`initial-command` win over those lines in a file included with
`config-file`, which is otherwise read after the command line. A command-line
`command` or `initial-command` that is refused (`--command=direct:`) is
reported and ignored, so the last value the command line gave that is
accepted is the one that wins. `-e` wins over those lines too, with or
without a theme: its command and the settings it implies are applied again
once every config file has been read. An `-e` with nothing after it is
refused and changes nothing. A launch that names a
profile with `--default-profile` (a jump-list entry for a user profile)
starts without the saved session, as `-e` does.

Limits:

- New Elevated Window for one of your profiles (`new_window_elevated:user:<id>`,
  or New Elevated Window from a pane that runs it) names the profile
  (`--command= --initial-command= --default-profile=user:<id>`), as a taskbar
  entry does. A Visual Studio shell is named the same way
  (`--default-profile=vs:<instance id>:cmd`); it has no variables, and the
  account rule below applies to it too (see
  [Visual Studio developer shells](#visual-studio-developer-shells)). The
  elevated process reads the same config files and starts the profile
  itself, so its command line and variables reach it as written, a
  `command` or `initial-command` line in an included file does not replace
  it, and none of them appear on the elevated command line. It applies to the
  whole elevated window, not only its first pane. `%NAME%` in the profile's
  lines then reads the elevated process's own environment, which Windows
  builds for the elevated token rather than copying noctty's: a variable that
  only the shell that started noctty set is not there (an `env` line is). A
  profile defined only by a
  `--profile-command` option on noctty's command line, or given a variable by
  a `--profile-env` option there, or any profile when that command line has
  an `--env` option (which `%NAME%` may read), or any of your profiles when
  UAC would run the elevated window as another account (a standard user entering an
  administrator's credentials; that account reads its own config files, which
  need not define the profile), is still passed as
  arguments (`--command=direct:...`, quoted again in the standard way, an empty `--initial-command=`, and
  `--elevated-profile-env=...`), which process tools and process-creation
  auditing can read, so do not keep a secret in such a profile's
  `profile-env`. A default profile is passed the same way as any other.
- An elevated user profile starts in the directory of the pane it was opened
  from, as every elevated window does, not in its `profile-working-directory`.
- Profile lines take effect at a config reload. Previewing a theme in the
  command palette reads the config files again but keeps the profiles (and the
  `env` lines their `%NAME%` reads) the running config has. Choosing a theme
  other than the saved one saves it and reloads the config, which applies
  profile lines edited since, as any reload does.
- PowerShell shell integration (OSC 133 and OSC 7 marks) is added only to an
  interactive PowerShell line. A line with `-Command` or `-File` runs as
  written without it, as in Windows Terminal, unless it is exactly the
  Developer PowerShell line noctty builds (see
  [Visual Studio developer shells](#visual-studio-developer-shells)). A
  cmd.exe line gets cmd's integration.
- A user profile's taskbar jump-list entry names the profile
  (`--command= --initial-command= --default-profile=user:<id>`) rather than
  carrying its command and variables, so the new process reads the profile
  from your config files; the empty values undo a `command` or
  `initial-command` line in any of them. A profile defined only in a file the
  running noctty was given with `--config-file` is not known to it.
- A profile that runs `ssh.exe` is restored with the session like any other
  profile; a detected `ssh:` profile is not.
- The Settings window edits the `profile-*` lines on its Profiles page (see
  [Editing profiles in Settings](#editing-profiles-in-settings)) and leaves
  every line it does not edit as it is. Its Shell page sets `default-profile`
  (see above).

### Editing profiles in Settings

The Profiles page of Settings lists your profiles in the order of their
`profile-command` lines. Each one's command line, name, starting folder and
variables are rows of their own. A variable's value is masked in its row
(`PATH = ••••••`) and shown only while you type into it, since it can hold a
secret; screen readers get each row's name without its value, and read the
value on request (a variable's as "value hidden"). Enter types into the
selected row's field,
and Enter, Tab or moving elsewhere keeps what you typed, while Escape puts the
field back. Delete takes a name, a starting folder or a variable out; on a
profile's own row it removes the profile, after a second Delete and a status
line that says what removing it does. Insert or Ctrl+N adds a profile: its id
first, then its command line. An id cannot be changed, because sessions,
layouts and the jump list name the profile by it; a new id is a new profile.
Settings refuses what loading would report (see
[Ids, renaming and removing](#ids-renaming-and-removing)), an empty command
line, a line break, a value too long for one line of the file, and a variable
without a name or a value. The status line says why, without repeating the
value. A field Settings refuses stays open with what you typed: switching
pages stops at it, and closing Settings or quitting noctty asks about it as
about any unsaved change. So does a new profile whose id you typed, until you
type its command line or press Escape to drop it. Like any other setting, these changes are a draft
until you Save, and Discard changes or closing without saving drops them.

Save writes only what changed, to the file Settings saves to. The line that
sets a field is changed where it is, a new field goes after its profile's
lines, and a new profile's lines go at the end of the file. A removed
profile's lines are deleted. When something else still names its id
(another file or noctty's command line defines it or sets one of its
fields, or `profile-order`, `profile-hidden` or `default-profile` names
it), its `profile-command` line becomes `profile-command = <id>:` instead,
which removes the profile whatever the other lines say and keeps those
references from becoming config problems. Comments, other profiles and every other line
stay as they were. A field that a file read later (one `config-file` names)
or the command line sets again is saved all the same, and Settings says which
line wins.

Removing the profile `default-profile` names leaves `default-profile` as it
is: new tabs then open the automatic shell, and Shell > Default profile shows
the value marked "(not found)" until you choose another. A profile defined on
noctty's command line is shown and not changed. `profile-order` and
`profile-hidden` are not edited there: a hidden profile is marked, and both
are changed in the config file.

### Listing profiles

`noctty +list-profiles` prints the profiles the picker and the palette offer,
with the key each one has for `default-profile`, `profile-order` and
`profile-hidden`:

```text
KEY              LABEL                                     SOURCE         STATE
pwsh.exe         PowerShell                                detected       shown
powershell.exe   Windows PowerShell                        detected       shown
cmd.exe          Command Prompt                            detected       shown
user:py312       Python 3.12                               config         shown
vs:7b2b9776:cmd  Developer Command Prompt for VS 2022 (2)  visual-studio  shown
vs:869111bd:cmd  Developer Command Prompt for VS 2022      visual-studio  hidden
```

The profiles come in the picker's order: the shown ones in the order the
rules above give, then the hidden ones, which still start when something names
them. The source is `detected` for a shell, WSL distribution or SSH host found
on this machine, `config` for a profile you defined with `profile-command`
(its key is `user:<id>`), and `visual-studio` for a developer shell. The
command never prints a command line, an environment variable or a working
directory.

It reads your configuration files and searches for shells the way a new
noctty does when it starts, with its own environment and for the light or dark
scheme Windows reports for apps (a `theme = light:A,dark:B` can set profile
keys, so a dark desktop can list other profiles than a light one), so it lists
what a new window started from the same shell would: it asks `wsl.exe` for its
distributions when `wsl.exe` is on `PATH`, reads your SSH config, and asks
Visual Studio's Setup Configuration, which takes a fraction of a second. A
running noctty may list differently: it keeps the environment and options it
started with, and a quick slot you pin in it moves a profile to the front of
its pickers until it exits, which the command, a separate process, does not
see. A `profile-command` line the config reader rejects leaves its profile
out; `noctty +validate-config` reports it.

On a terminal the output is the table above. When it is piped or redirected,
or with `--plain`, each profile is one line of tab-separated fields (key,
label, source, state) without a header, for scripts that split on tabs. The
text forms are UTF-8, and a control character in a label prints as `?`.
`--format=json` prints one document instead, whatever the destination, with
`hidden` as true or false in place of the state:

```json
{"schema":"noctty.profiles.v1","complete":true,"profiles":[{"key":"pwsh.exe","label":"PowerShell","source":"detected","hidden":false}]}
```

```powershell
noctty +list-profiles --format=json | ConvertFrom-Json | ForEach-Object profiles | Where-Object hidden
```

The JSON is ASCII (any other character is a `\u` escape), so a console code
page cannot garble it on its way through a pipeline.

`complete` is `false`, and a note on stderr says so, when a search did not
finish in time (WSL, the SSH config or Visual Studio) and profiles may be
missing. A repeat usually settles it. Actions switch noctty's log off;
`GHOSTTY_LOG=stderr` switches it on, and a log line says how big a command or
a directory is (`<2 args, 32 bytes>`), never what it is.

## App identity

Installed builds create Start menu shortcuts with noctty's AppUserModelID,
which Windows uses for taskbar grouping, and with its toast activator, which
Action Center uses for a click on a toast (see
[notifications and progress](#notifications-and-progress)).
Portable builds have no installer-created shortcuts, so taskbar and
notification identity may be less stable. If Windows shows a stale icon
after upgrading or switching between installed and portable builds, restart
Explorer or clear the icon cache before assuming the build is broken.

A portable copy uses the same AppUserModelID, so its taskbar button groups
with an installed noctty. From 1.3.133 it leaves the installed copy's
per-user state alone. It builds no taskbar jump list, so the list Windows
keeps for the AppUserModelID stays the installed app's (whose entries start
the installed `noctty.exe`; inferred from the design, not observed). It
writes the
`HKCU\Software\Classes\AppUserModelId\io.github.amanthanvi.noctty`
registration only when that key does not exist, with the same values an
installed copy writes (its own `noctty.ico` as the icon). Microsoft documents
that registration as required for toasts from an unpackaged app without a
Start menu shortcut; whether a portable copy's toasts then show was not
confirmed, since `ToastNotifier.Setting` and `Show()` report success with no
registration at all. It changes an existing key in no way, even a broken
one; an installed copy rewrites it at every start. A portable copy with no
`noctty.ico` beside it creates nothing. If the folder that registration
points at is moved or deleted, toasts lose their icon until an installed copy
runs. Releases up to 1.3.132 behave like an installed copy here: a portable
copy replaces the installed app's jump list at every start and repairs a
missing or broken registration.

The icon in a toast's header comes from the `noctty.ico` next to
`noctty.exe`; the installer, the portable ZIP, and `zig build` all stage it
there. Windows does not read the icon out of the executable for toasts, and
it caches the first icon it resolves per AppUserModelID, so a fix to the
registered icon is not picked up by the running session. A reboot clears
that cache; whether signing out alone does has not been measured. A copy of
`noctty.exe` without its sibling `noctty.ico` leaves the registered icon
untouched rather than replacing it with one Windows cannot show.

## Default terminal

> [!WARNING]
> Default-terminal registration is experimental. A delegated console
> application is now adopted into a visible noctty window, but noctty cannot
> appear in the Windows Settings picker and ships no console half of its own.
> Register only on a machine you can restore, and unregister after testing.

```powershell
noctty +register-default-terminal
noctty +unregister-default-terminal
```

Both commands are idempotent. Registration writes only per-user (`HKCU`)
selection and COM proxy state; the installer registers noctty's owned COM
local-server and proxy classes machine-wide but does not change any user's
default terminal. Portable builds can register the absolute paths of the
current `noctty.exe` and its sibling `noctty-terminal-handoff-proxy.dll`;
moving either file afterward requires registering again. Registration
refuses to proceed when the proxy DLL is missing, or when
`DelegationConsole` is missing, empty, or set to the inbox console host.

Deleting a copy that registered itself leaves `DelegationTerminal` pointing
at files that are gone, and every console then opens in OpenConsole's own
window. The installer's uninstaller runs `+unregister-default-terminal`
first. So does the Scoop manifest's `pre_uninstall`, on `scoop uninstall`
only (never `scoop update`), and only when the registration points into
that app's Scoop folder and no process is running from it. Otherwise it
skips and leaves the registration in place, as it does when the command
fails to start or exits nonzero, which it reports without failing the
uninstall. To be sure with Scoop, close noctty and run
`noctty +unregister-default-terminal` before `scoop uninstall`. For a
portable ZIP, run it yourself before deleting the folder.

The three shared Microsoft `ITerminalHandoff` Interface mappings are
snapshotted before noctty changes them. Unregistration restores each prior
raw value only while that mapping still points to noctty's proxy, so a newer
terminal's registration is preserved. A mapping that did not exist before
registration is removed again, together with the `Interface\{IID}` key
registration created for it, but only when nothing else has been added to
those keys. It restores the `DelegationTerminal`
value saved at registration only when noctty is still selected, then removes
noctty's per-user COM registration. It never overwrites a default-terminal
choice made after noctty was registered. Registration state written by an
earlier build did not record which keys it created, so unregistering it
leaves those keys in place, as before; registering again does not add the
record while noctty's mapping is still in place.

A handoff never reaches the noctty you already have open. Windows activates
noctty through COM by starting `noctty.exe -Embedding`, and only that process
registers the handoff class object; a normally started noctty does not. Each
handoff is therefore served by a separate noctty process (a later handoff
reuses it while it is running, and it exits once it has no windows and no
pending handoff), and it opens its own top-level window for the adopted
console, not a tab in your existing one. That process neither forwards to
nor serves single-instance IPC, so `+list-windows` and `+perform-action`
cannot see its windows, and it has no jump list or global hotkeys. It also
restores no session and opens no initial window of its own.

An adopted console starts with the title and show state its client asked for.
The window title is the startup title (usually the program's path) until the
console sets another one, so cmd's `title`, PowerShell and full-screen
programs name the window as they do anywhere else. When the client set
`STARTF_USESHOWWINDOW`, `start /min` and `Start-Process -WindowStyle
Minimized` open the window minimized without taking focus, `SW_SHOWNOACTIVATE`
opens it without taking focus, and a maximized start opens it maximized. The
`maximize` and `fullscreen` settings do not apply to an adopted console.
`powershell.exe -WindowStyle Hidden` hides its own console window after it
starts. For an adopted console, noctty follows OpenConsole's show/hide
notifications as Windows Terminal does: hide minimizes the window, and show
restores a minimized window. A title set in the configuration stays in force.
A client that asked
for a hidden console gets a minimized window that takes no focus: Windows
hands every such console to the terminal, and a window nobody can bring back
would be worse. Only `CREATE_NO_WINDOW` keeps a console from being delegated.

noctty implements the terminal half of Windows console delegation and needs
a Windows Terminal OpenConsole installation to remain selected as the console
half. It does not verify that the selected console CLSID still resolves to
an installed application, so a value left behind by an uninstalled Windows
Terminal is accepted and console launches degrade until a working console
half is selected again. The handoff supports `ITerminalHandoff3` only, as
used by Windows Terminal 1.24 or newer. Older OpenConsole versions that
request v1 or v2 are not supported; Windows falls back to a normal console
window.

noctty is an unpackaged application, so it does not appear in the Windows
Settings default-terminal picker; the registration command writes the
per-user registry values directly. Candidate enumeration accepts a console
and terminal pair only when both come from the same package, and selecting
anything in the picker overwrites noctty's pair. Package identity would be
required to fix this.

For a handoff trace, set `NOCTTY_HANDOFF_TRACE=1` before launching the
delegated console application. noctty appends `event=` milestone lines and
`reason=`/HRESULT rejection lines to `%LOCALAPPDATA%\noctty\handoff.log`,
which distinguishes "never activated" from "adopted, then lost on the way to
a window". The opt-in file is truncated before an append would exceed 1 MiB.

### Security properties of registration

Registration creates a same-user activation surface, which is inherent to
Windows console delegation. Once registered, any local process running as
the same user at the same integrity level can activate noctty's handoff
class directly and call `EstablishPtyHandoff` with pipes and a window title
it controls. The result is a real noctty window rendering that process's
content, with the user's keystrokes flowing back to it: a phishing shape,
for example a window titled `Administrator: Windows PowerShell`. No
privilege boundary is crossed; such a process already runs as the user and
could impersonate a terminal in other ways.

The handoff rejects callers whose integrity level does not match noctty's
own. That rejection must stay: it stops an elevated console session from
being rendered inside a medium-integrity terminal that the user's other
processes can drive.

The per-user `Interface\{IID}\ProxyStubClsid32` mappings are required for
normal console-delegation clients, but they are configuration, not an
access-control boundary. A same-user medium-integrity process can create an
equivalent HKCU mapping to the installer-published proxy class and activate
the handoff class directly, even before the registration command has run.

`EstablishPtyHandoff` returns the two OpenConsole-side pipe ends as
`[out] system_handle(sh_pipe)` parameters, and that marshaling transfers
ownership: once the method returns `S_OK` the RPC stub duplicates each handle
into the client and closes noctty's original. noctty therefore drops those
two handles at the point of return and never closes them again. Closing them
afterwards is a double close, and `std.os.windows.CloseHandle` asserts that
`NtClose` succeeded, so it aborts the process before the adopted session can
become a window.

## Taskbar jump list

- Recent: up to 10 absolute local working directories reported by shell
  pwd/OSC integration, newest first. Selecting one launches noctty in that
  directory. Entries persist in
  `%LOCALAPPDATA%\noctty\jump-list-recents.json`. To clear them, close
  noctty, delete that file, and start noctty once so Windows receives the
  empty list.
- Profiles: the profiles the picker shows (`profile-hidden` ones are left
  out). Selecting a detected one launches noctty with that profile's command.
  A [user profile](#user-profiles)'s entry names the profile instead
  (`--default-profile=user:<id>`): a jump-list entry is stored on disk and can
  roam with your Windows profile, so it never holds the profile's environment
  variables, and the new process reads them from your config. A
  [Visual Studio shell](#visual-studio-developer-shells)'s entry names it the
  same way (`--default-profile=vs:<instance id>:cmd`), and the new process asks
  Visual Studio for it again. That entry also passes on a
  `--visual-studio-profiles` option noctty was started with, so a shell listed
  because of `--visual-studio-profiles=all` still starts from the jump list. A
  value from your config files is not copied into the entry, so a later edit
  of that line still applies to the windows it starts.

From 1.3.133 a portable copy builds no jump list and writes no
`jump-list-recents.json`, so a machine with only a portable copy gets none;
it also cannot clear one an earlier copy left, which you remove by
right-clicking its entries. See [App identity](#app-identity).

### Explorer context menu

| Explorer target   | Classic verb key                    |
| ----------------- | ----------------------------------- |
| Selected folder   | `Directory\shell\noctty`            |
| Folder background | `Directory\Background\shell\noctty` |
| Drive             | `Drive\shell\noctty`                |

Each verb is named `Open noctty here` and launches `noctty.exe` with
`--single-instance=false --working-directory="%V\."`. The explicit new
instance keeps the selected path in the launched process, so UNC folders do
not cross the single-instance IPC boundary, which rejects UNC working
directories. The trailing `\.` is required: Explorer expands `%V` for a
drive root as `C:\`, and a backslash right before the closing quote would be
read as an escaped quote when Windows splits the command line.

The installer writes the verbs under `HKA\Software\Classes`. The current
administrative install mode maps `HKA` to `HKLM` and `{autopf}` to the
common Program Files directory; in non-administrative mode Inno Setup maps
`HKA` to `HKCU` and `{autopf}` to the user Program Files directory.

Portable users opt in per-user under `HKCU\Software\Classes` with
`noctty +register-shell-menu` and remove the same six owned keys with
`noctty +unregister-shell-menu`. The running app never registers these verbs
itself and never writes them to `HKLM`. A per-user verb wins over a
per-machine one, because `HKCU\Software\Classes` overrides `HKLM` in the
merged `HKCR` view. So if you registered the verbs from a portable build and
later install noctty per-machine, the per-user copy keeps pointing at the
portable executable until you remove it: before deleting a portable copy,
run `.\noctty.com +unregister-shell-menu` as the user that registered the
verbs. The installer's uninstaller removes only its own registration, and
`+unregister-shell-menu` cannot remove the installer's all-users one (it never
writes or deletes `HKLM`): on an installed copy it reports the current user's
keys as already absent and then says the all-users entries remain, which only
uninstalling noctty removes.

On Windows 11 these classic verbs appear under **Show more options**;
`Shift+F10` opens the classic menu directly. There is no top-level modern
command. Shipping one requires a sparse MSIX manifest with package identity,
an `IExplorerCommand` COM server, `windows.comServer` plus
`Windows.FileExplorerContextMenus` (`windows.fileExplorerContextMenus` in the
manifest) extension registration, and a signed package whose Publisher
matches the signing certificate.

## Notifications and progress

Desktop notifications use WinRT toasts when available and fall back to
in-app banners when Windows refuses a toast: when notifications are turned
off for noctty or for the user, or when app identity or runtime availability
prevents one. Under Focus Assist (Do not disturb) Windows may refuse the toast,
which brings the banner, or file it in Action Center without a popup, which
does not; which one happens has not been measured for noctty.
`desktop-notifications` gates every
toast, including command-finish toasts, which additionally need
`notify-on-command-finish` and a `notify-on-command-finish-action` that
includes `notify`, and [program status](#program-status-osc-7501) toasts.

Every toast from a terminal pane (OSC 9, OSC 777, command finished, program
status, and noctty's own "Copied ... to clipboard" notices) ends with a line
that names its tab: `Tab 2: <tab title>`, `Tab 2 of window 1: <tab title>`
while more than one window is open, or `Tab 1 of the quick terminal: <tab
title>`. The quick terminal is not counted as a window. A window's number
appears nowhere else in noctty and can change when another window closes. The
tab title is that of the tab's focused pane, without bidirectional overrides,
invisible characters or control characters, and cut to 64 bytes. An OSC 9
notification, which has no title, is titled by its tab. When the toast falls
back to a banner, the banner ends with the same tab line. Clicking the toast's
popup focuses the pane that sent it: noctty restores its window if it is
minimized, switches to its tab and pane, and asks Windows to bring the window
forward, which Windows may refuse.

A click on a toast's entry in Action Center (or on a toast Focus Assist sent
there without a popup) reaches noctty through a COM activator that only a
copy installed with the installer has: the installer registers it and sets it
on the Start menu and desktop shortcuts, and the installed copy names it in
its AppUserModelID registration (`CustomActivator`) and listens for it while
it runs, unless it runs as administrator, in safe mode, or as the process
Windows starts to host a console while noctty is the default terminal. Such a click focuses the pane the
same way, and a running noctty with no window open opens one for it. When the toast came from another noctty process (the toast's
process has ended, or a second instance showed it), noctty brings its own
window forward instead of guessing at that process's tabs. When no installed
noctty is running, Windows starts one, which hands the click to a running
single-instance noctty together with its right to come to the foreground,
or else opens as an ordinary launch would and brings
its window forward. A portable copy registers nothing, so without an
installed copy only its popup clicks focus a pane. Where one is installed, a
click on a portable copy's entry in Action Center goes to the installed
copy's activator, which hands it to the portable copy when that is the
running single-instance noctty. Uninstalling removes the activator and its
`CustomActivator` value. None of this has been exercised against Windows'
notification platform yet. Row W10-23 of the
[Windows 10 manual checklist](windows10-release-checklist.md) checks most of
these paths. It does not cover a toast shown by a second instance, or a copy
running as administrator, in safe mode or as the default terminal's console
host.

A pane keeps at most one toast in Action Center: a newer toast from the same
pane that Windows takes replaces its older one (one Windows refuses, or one
whose tag and group noctty cannot set, becomes a banner and leaves the older
toast where it is). noctty takes a pane's toast
out of Action Center when you look at its tab (its window comes forward with
that tab active, or a pane in the tab gets focus), when the pane closes, and
when its tab is closed, also while that close can still be undone; an undo
does not bring the toast back. A toast from a pane whose tab is in undo
history is taken out right after Windows shows it. When noctty exits it removes
every toast it showed for a pane. Toasts are grouped by process id, so a
noctty never removes those of another noctty that is running. A noctty that
ends without exiting (a crash, or Windows ending it at sign-out) leaves its
toasts until you dismiss them, or until a later noctty that Windows happens to
give the same process id shows a pane toast and then exits.
noctty's own notices that come from no pane (configuration reloaded, Settings
saved) are not removed.

Terminal progress reports map to Windows taskbar progress for the active
surface in each host window when `progress-style` is enabled; with
`progress-style = false` the sequences are silently ignored. Terminal apps
can also set in-terminal progress state through Ghostty's shared VT/OSC
support.

### Program status (OSC 7501)

Programs that speak the
[program status protocol](https://www.superlogical.com/rex/docs/build/program-status),
such as coding agents, build tools and deploy scripts, tell noctty whether
they are idle, working (with optional progress), done, blocked on you (for a
permission, an answer, or a sign-in), or failed. noctty answers the
protocol's support query (`OSC 7501 ; ?`) and advertises it with the `Pst`
terminfo capability, so a program can check before it reports. Claude Code
and Codex report by themselves: see [agent-status.md](agent-status.md).

- **Tab badge.** A tab shows the most urgent status of the programs in its
  panes: a ring for working (a bright arc for the progress, when reported), a
  filled amber dot for blocked, a green check for done, and a red cross for
  failed. Each state has its own shape, so high contrast, which draws every
  badge in the text color, still tells them apart. A step that finishes or
  fails inside work that is still going, such as one region of a deploy
  whose parent record is still working, doesn't show or notify; the work
  reports when it ends.
- **When it clears.** Working and blocked last until the program reports
  something else, or until it ends: a new shell prompt (OSC 133 A, which
  noctty's shell integration emits) or the shell exiting. Done and failed
  stay until you look at the tab, meaning the tab is active and its window is
  in the foreground. A full reset (`ESC c`) clears everything.
- **Taskbar.** The active pane's root status drives the taskbar button like
  OSC 9;4 does: working is normal or indeterminate progress, blocked is the
  paused (yellow) bar and failed the error (red) bar. Once a program has
  reported status, OSC 9;4 from the same terminal no longer changes the
  taskbar until a full reset, as the protocol asks. A program that is blocked
  or failed in any other tab or split pane of the window turns the button
  yellow or red too, even while noctty is minimized or behind another window:
  blocked outranks failed, as on the tab badges and in `goto_attention`, and
  the active pane's progress value stays. It clears when the badge does.
  `progress-style = false` turns this off too.
- **Notifications.** When a tab you are not looking at becomes blocked,
  done or failed, noctty shows a toast that names the program, the tab and,
  with more than one window open, the window; clicking it focuses that pane.
  It follows `desktop-notifications`, and it is rate-limited: at most one
  per pane every 5 seconds and three across noctty every 10 seconds. One the
  limit holds back arrives as soon as the limit allows, with what the pane
  shows then, if it still needs you and you haven't looked.
- **Go to the tab that needs you.** The `goto_attention` action, also in the
  command palette as "Go to Tab Needing Attention", focuses the most urgent
  other tab: blocked, then failed, then done, and among equals the next one
  after the current tab, across windows. Done and failed clear once you
  look, so repeating it works through them. It has no default key binding;
  bind it with, for example,
  `keybind = ctrl+shift+g=goto_attention`. `noctty +perform-action
goto_attention` runs it from scripts.
- **Screen readers.** Each tab's UI Automation `ItemStatus` reads the status,
  such as "claude needs permission: Allow edit to main.rs?". A new state,
  request or result raises a property-change event; progress updates
  don't.

Program status text shown outside the terminal (in toasts and UI
Automation) has bidirectional overrides and invisible formatting characters
removed and is cut to 240 bytes. noctty never sends anything a program reported back to a
program.

With Windows' built-in console host, replies to OSC queries, including this
one, don't reach Windows console programs; the ConPTY that noctty ships
delivers them. Programs may also report without asking first.

## Power and battery

noctty reads AC/battery and saver state from `GetSystemPowerStatus` and
subscribes to Windows power-setting notifications for the power source
(`GUID_ACDC_POWER_SOURCE`) and Battery Saver (`GUID_POWER_SAVING_STATUS`).
It also registers for Windows 11 Energy Saver (`GUID_ENERGY_SAVER_STATUS`),
which can engage while plugged in; Microsoft currently documents that GUID
as prerelease, so registration is best-effort and has no effect on Windows
builds that lack it. Battery Saver and Energy Saver are tracked as two
independent flags and combined with OR only when pacing is decided, so one
turning off cannot cancel pacing the other still requires.
`GetSystemPowerStatus` reports only Battery Saver, so the fallback query
carries the last notified Energy Saver value forward instead of clearing it.
A fallback query runs at most once every 30 seconds. None of this has been
verified on a machine with a battery; see the
[status caveats](status.md#known-caveats).

- `unfocused-render-fps` caps presentation for visible, unfocused surfaces.
  Default `30`. Values below `1` are treated as `1`; from `125` up an
  unfocused surface is capped no more than a focused one (saver pacing
  still caps both). The cap holds on average. Frames the renderer's own
  timers bring (a deferred update, a custom-shader animation) wait for the
  system timer tick, 15.6 ms by default, so one can land up to a tick late
  and the next comes that much sooner, and such frames never come faster
  than one a tick (64 fps).
- `power-saver-rendering` accepts `auto`, `on`, or `off`. Default `auto`,
  which follows Windows Battery Saver or Energy Saver; `on` forces saver
  pacing and `off` disables it. `auto` does not key off battery power alone:
  running unplugged with saver off keeps the normal cadence, because
  throttling a focused terminal just because a laptop is unplugged is a far
  more aggressive default than following the saver signal the user opted
  into.

Focused surfaces keep their normal cadence when saver pacing is inactive.
Saver pacing caps presentation at about 30 fps. Minimized and DWM-cloaked
host windows do not present until they become visible again.

Focus is per surface, not per window. In a split, only the pane with
keyboard focus presents at the full rate. The other panes count as unfocused
even though you can see them, so a split tailing fast output next to your
active pane is capped at `unfocused-render-fps` (30 by default). Raise that
value if you watch live output in a background split.

Cloak and uncloak have no window message, so noctty hooks the documented
`EVENT_OBJECT_CLOAKED` / `EVENT_OBJECT_UNCLOAKED` WinEvents with a single
`SetWinEventHook` scoped to this process and the UI thread. Without it, a
virtual-desktop switch that uncloaks a background window need not send
`WM_ACTIVATE`, `WM_SHOWWINDOW`, or `WM_WINDOWPOSCHANGED`, and since hidden
surfaces skip rendering entirely there would be no path back to visible.
Those messages remain as a fallback for a missed event or a failed hook
registration, which degrades to the previous behaviour rather than failing
window creation. The callback forwards which event fired; the refresh it
triggers re-queries `DwmGetWindowAttribute(DWMWA_CLOAKED)`, and if that
query fails the observed transition is used instead of the last known cloak
state, because a stale "cloaked" across an uncloak would leave the window
hidden with nothing left to re-query it. This hook path is argued from the
Win32 contract and covered by unit tests over the pure event filter and the
pure cloak-resolution policy. It has not been observed on hardware; see the
[status caveats](status.md#known-caveats).

Set `NOCTTY_RENDER_TRACE_FILE` to an absolute output path to write a JSON
render trace when the first traced surface is destroyed. Presented fps is
`(swap_buffers_count - 1) * 1000 / (last_swap_at_ms - first_swap_at_ms)`
when at least two swaps are present and the time difference is positive.

## Font zoom

Changing the font size with a key binding keeps the window at its current
size. If you set both `window-width` and `window-height`, the
`reset_window_size` action sizes the window from those dimensions and the
current font. Tabs and splits can leave less space for an individual pane.

A zoom step or font reset that would grow the pane past 262,144 cells
is ignored. At very small font sizes, a large window can otherwise spend
minutes processing a console resize. Shrink the window or split the pane
to zoom out further. You can still zoom in to reduce the grid. The limit
leaves startup font settings and window resizing unchanged.

## Installed variable fonts

Font discovery includes the system and per-user font directories and both
the HKCU and HKLM Windows font registrations, including registered fonts
outside those directories. Config reload checks both registry keys for
changes before deciding whether to rescan.

The first launch or `+list-fonts` run after an upgrade reads the installed
fonts with FreeType. Later scans still enumerate all four sources, but
reuse [cached face information](../PRIVACY.md#data-stored-on-your-pc)
when the path, file ID, size, last write time and change time match.
Replacing a font in place may leave the directory and registry timestamps
unchanged. Restart Noctty to pick up that change. If the cache is missing
or unreadable, discovery reads the fonts directly. Noctty skips the cache
on network drives and when a directory link redirects the cache path.
If you set `XDG_CACHE_HOME`, create that directory first. Noctty can
create the `noctty` folder inside it.

For a variable font with a `wght` axis reaching at least 600, a bold request
uses `wght=700` (limited to the font's supported range by FreeType). For
example, `font-family = Cascadia Code` can use the font's variable weight
for bold text. An explicit `wght` in `font-variation-bold` or
`font-variation-bold-italic` takes precedence; other configured axes are
preserved. Regular and italic-only requests receive no automatic weight
override.
For bold requests, otherwise equal matches prefer a static face unless
variations were explicitly requested. A variable font's Regular name does
not outrank the same family's static Bold. Regular and fallback queries
retain their existing ordering.

`noctty +list-fonts --family="Cascadia Code" --bold` lists matching installed
faces. Discovery does not enumerate variable fonts' named instances or add
localized family-name aliases. Scan cancellation is checked between files;
one blocked font-file open, including an unreachable network path in an
HKCU or HKLM registration, can still delay shutdown.

## Font stroke weight

`font-thicken = true` thickens FreeType grayscale outline glyphs before
cell fitting. `font-thicken-strength` ranges from `0` (the lightest positive
stroke) to `255` (the default strength, approximately 1/32 em). The stroke
scales with font size and DPI; the terminal's cell grid stays the same.
Bitmap fonts and color emoji keep their original pixels. When a font needs
synthetic bold, noctty uses the stronger stroke instead of stacking both.
Thickening is off by default.

## Keyboard

Key events are translated with the active Windows keyboard layout, so the
terminal receives the text a key produces on that layout rather than a
US-layout approximation. Control chords are encoded from the unmodified
layout text: `ctrl+c` sends `0x03`. While no application has enabled the Kitty
keyboard protocol, `ctrl+m`, `ctrl+i` and `ctrl+[` send their console C0
bytes (`0x0D`, `0x09`, `0x1B`), so they are the same as Enter, Tab and
Escape, and `ctrl+,` and `ctrl+.` have no C0 byte and send their plain text.
An application that enables the protocol, as Neovim and Helix can, receives
the fixterms `CSI <codepoint>;5u` form for these chords and can tell them
apart. In ConPTY's Win32 input mode the keys travel as console key records
instead; see [windows-vt-conformance.md](windows-vt-conformance.md#measured-win32-input-mode-records).

AltGr is a layout shift, not a Ctrl+Alt chord. Windows synthesizes left Ctrl
plus right Alt whenever AltGr is pressed, and noctty drops that synthetic
pair so `AltGr+<key>` produces the layout character (or nothing) instead of
a Ctrl+Alt terminal sequence. The collapse applies only on layouts that
define AltGr mappings, the only layouts where Windows injects the synthetic
Ctrl. On a layout without AltGr, such as plain US, left Ctrl plus right Alt
can only be a chord you pressed and passes through as one. On a layout with
AltGr, the modifier state noctty reads cannot tell the two apart, so left
Ctrl plus right Alt is always read as AltGr there; use left Alt or right
Ctrl for a deliberate Ctrl+Alt chord.

An Alt chord does not ring the Windows default beep. `TranslateMessage`
turns the key message of `Alt+<key>` into a `WM_SYSCHAR`, and a window that
lets that message reach `DefWindowProc` gets `SC_KEYMENU`: with no menu bar
to match, the shell plays its default sound on every chord, which is what
`Alt+/` and `Alt+w` in Neovim did before the fix for #250. The terminal
surface now consumes the message, since the chord was already encoded from
the key message. That sound is the shell's, not the terminal bell, so
`bell-features` never affected it. The same chord typed into the tab strip,
the search field or the Settings window is silenced one step later, when
the window answers the empty menu loop's `WM_MENUCHAR`. `Alt+Space` still
opens the window menu on a decorated window, which Windows reserves for
moving and resizing the window from the keyboard; a key that matches
nothing inside that open menu leaves it open and, measured on Windows 11,
does not beep either. A `keybind` on `alt+space` runs its action and then
opens that menu as well, as it did before.

While a program has the Kitty keyboard protocol's `report_all` flag enabled,
typed text travels on the physical key event rather than a separate character
commit, so the press and release a program pairs share one key identity. This
includes AltGr characters and dead-key sequences. `key-remap` affects
keybinds and terminal encoding but not `global:` hotkeys, which register the
literal chord you configured.

Console applications reached through ConPTY see these sequences through
conhost's own decoder, which does not translate every form back into a
console key record. `[Console]::ReadKey()` therefore reports less than the
terminal sent; applications that read the byte stream directly see
everything. Measured on the in-box conhost of Windows `10.0.26200.0` and on
the bundled OpenConsole `1.24.260710001`, an unrecognised CSI-u key encoding
is not dropped: ConPTY hands the child the same bytes noctty wrote. Older
in-box conhosts, including Windows 10 build 19045, were not measured. See the
[key encoding differential](windows-vt-conformance.md#measured-master-to-child-key-encoding-differential).

`Ctrl+F6` and `Ctrl+Shift+F6` run `cycle_focus_region` and move keyboard
focus between the terminal pane, the tab strip, the docked search query, and
the host banner, skipping whatever is not on screen. A bare `F6` is left to
the program in the pane (htop, Midnight Commander). `Esc` returns to the
terminal. In the tab strip, Left/Right/Home/End move between tabs,
Enter or Space activates one, `Delete` closes one, `F2` renames, and Ctrl
with an arrow or Home/End moves the tab. These chrome keys are fixed:
chrome controls are native windows that never reach the keybind path, so
rebinding `cycle_focus_region` changes only the terminal end of the cycle.
The command palette and other overlays keep their own focus handling and
are not part of the cycle.

## Windows, tabs, and splits

The native Win32 host window provides a tab bar with overflow handling,
drag reorder, exact-pane drag-to-split with reversible subtree transfer, and
tab tear-off (drag a tab out of the bar for a new window, or onto another
window's bar of the same noctty process, since a drop onto another process's
window opens a new window instead; `move_tab_to_new_window` from the
keyboard, which does nothing for a window's only tab; see the
[tab dragging notes](windows-capability-matrix.md#tab-dragging)), which keeps
the tab's programs running; horizontal and vertical splits; per-monitor DPI handling;
a DWM dark caption; high-contrast palette switching; IME support;
drag-and-drop of files, plain text, URLs, and HTML into a pane; and native
right-click context menus.

In a tab with two or more panes, the renderer dims every pane but the one the
tab has selected (`unfocused-split-opacity`, toward `unfocused-split-fill`,
which defaults to the configured `background`), and `split-divider-color`
colors the gap between them. The selected pane of a window that is not in
front stays undimmed, and a zoomed pane is never dimmed. The dim covers the
terminal content, after any custom shader, but not the overlay scrollbar or a
docked search bar; High Contrast turns it off and keeps the system colors for
the gap.

`background-opacity` below 0.999 makes only the terminal background
translucent while every pane of the window draws with OpenGL, the default
renderer. The window is not layered: `DwmEnableBlurBehindWindow` with an empty
region lets DWM keep the alpha the renderer draws, and the tab strip, the title
bar, dividers, the search bar, overlays and controls stay solid (the chrome's
own background in the terminal lane takes the opacity too). What is behind the
window shows through unblurred by default. On Windows 11 build 22621 or
later, `background-blur = true` uses the same OS `AcrylicBrush` as Windows
Terminal, with `BackgroundSource::Backdrop` to retain blur without focus.
The finished OpenGL frame reaches a XAML `SwapChainPanel` through
`WGL_NV_DX_interop` and a premultiplied DXGI swap chain. No terminal pixels
are read back through the CPU. The host is created with `WS_EX_NOREDIRECTIONBITMAP`. A single XAML canvas
contains each pane's Acrylic brush and swap-chain panel, plus the existing
GDI chrome as a `WriteableBitmap` image. Pane rectangles are transparent in
that image, so chrome neither covers terminal pixels nor tints their backdrop.
Existing native controls retain their own input and accessibility providers. Mesa uses the DWM fallback because the GPU sharing probe loads the system OpenGL driver. The native path requires that driver's GPU sharing extension and the
pinned `TerminalThemeHelpers.dll` used by Windows Terminal. `zig build` downloads,
verifies and stages that helper automatically. The scene, WinRT ABI and GPU
transport are implemented in Zig; no C++/WinRT bridge is compiled.
`zig build test-acrylic` checks native material and resource handling;
`zig build test-acrylic-app` also checks the actual executable on a private
desktop. Composed DWM pixels still require a visible run.
No Windows App SDK runtime installation is required. Before creating each window, noctty tests the helper, XAML and GPU sharing
on its destination monitor. A failed preflight logs the HRESULT and selects
the previous DWM Acrylic fallback, whose inactive appearance Windows controls.
The native host style cannot be changed after creation: enabling this path
requires a new window. Turning blur off retains GPU composition with a clear
background. A later presentation failure retries native composition with a
bounded delay; it cannot switch that HWND back to ordinary WGL presentation.

Microsoft does not expose the brush's blur radius: `true` and every positive
numeric `background-blur` select the same blur. `background-blur-tint-opacity`
and `background-blur-luminosity-opacity` tune the brush's tint and luminosity
layers, from 0 to 1. Both default to 0 so `background-opacity` remains the
terminal background's own color and alpha over the blurred desktop. The tint
color is the configured `background`. These parameters do not apply to the
DWM fallback. A window with
a pane on the D3D11 beta fades as a whole instead, as a layered window, because
DirectComposition presents that pane with its alpha ignored; once every pane
runs OpenGL (after a fallback), only the background is translucent again.
`toggle_background_opacity` and the Settings opacity preview change it live,
and High Contrast shows every window opaque. The visible result was checked on
one NVIDIA GPU with OpenGL; other GPUs, drivers and HDR displays have not been
checked.

The dark caption is chosen at runtime, not by build number:
`DWMWA_USE_IMMERSIVE_DARK_MODE` (20) is tried first and the legacy attribute
(19) is used when DWM rejects it. Windows 11 additionally gets an integrated
title bar (app-owned caption with native caption actions and Snap Layout
hover) while the tab bar and window decorations are visible;
`window-show-tab-bar = never` falls back to the stock caption, as do older
builds.

`window-decoration = none` removes the title bar and the window border. On
Windows 11 the window keeps its frame otherwise: it resizes from its edges
(the top edge is a thin band along the top of the window), keeps its shadow
and rounded corners, maximizes to the work area, and has the Alt+Space window
menu. Snap should work through the frame but was not measured. Drag the empty
part of the tab strip to move the window; double-clicking it maximizes and
restores, and right-clicking it opens the window menu. The same right-click
opens the window menu on the empty caption of the integrated title bar. These
were checked with real mouse input on Windows 11 build 26300; an earlier
check with posted messages on a hidden desktop had passed while a real
right-click on an active window opened nothing. With
`window-show-tab-bar = never` there is no strip to drag, so move the window
with Alt+Space, then Move, or with Win+arrow keys (Snap, not measured). On
Windows 10 the window is frameless: no border, shadow, or resize edges, no
Alt+Space menu, and no tab-strip drag, and maximizing it covers the taskbar.
The quick terminal is frameless on both, so it sits flush with its screen edge.

`maximize = true` and `fullscreen = true` apply to every new window: the
first one, `new_window`, a profile opened in a new window, a window forwarded
from another launch (`noctty --maximize`, `noctty +new-window
--fullscreen=true`), a launched layout, and a window restored from the saved
session (see [Session restore and recovery](#session-restore-and-recovery)).
They do not apply to new tabs or splits, to the quick terminal, or to a
console handed off as the default terminal, which starts in the show state
its program asked for. Changing them with a config reload does not
change windows that are already open. A window with no other window to copy
(the first one, or one opened when none is open) is shown in that state from
the start. A window opened from another one (`new_window`, a forwarded
launch) is shown first and then maximized or made fullscreen, as a window
opened from a maximized one already was. A window that starts fullscreen
leaves fullscreen to the window it would otherwise have been: its normal size
and place, or maximized when `maximize` is also set. The settings win over a
minimized launch (`start /min`, a shortcut set to Run: Minimized): such a
window starts maximized or fullscreen, not minimized, and the windows opened
after it (Settings, a new window) are not minimized either.

With `window-show-tab-bar = never` and the OpenGL renderer, a fullscreen
window covers its monitor plus one physical pixel. Windows can take a window
whose OpenGL surface covers a monitor exactly out of desktop composition, and
then every switch back into it (Alt+Tab, an IME candidate window) flashes the
screen black ([#598](https://github.com/amanthanvi/noctty/issues/598)). The
extra pixel goes past the first of the bottom, right, top and left edges that
has no other monitor next to it, so it lands on no screen. A monitor that
touches only at a corner does not count. With a monitor on every side, or
when Windows does not report every monitor (or there are more than 16), the
window covers its monitor exactly, as before. With the Direct3D 11 renderer
or the tab bar shown, nothing changes. The extra pixel is part of the
terminal's area: the default padding takes it, but with `window-padding-y`
(or, at a left or right edge, `window-padding-x`) set to 0 on that edge, the
terminal's last pixel row or column can be off-screen. The larger rect is
never what leaving fullscreen returns to, and never what the session saves:
both start from the window as it was before fullscreen. As before this
change, when the window's monitor or scaling changed while it was
fullscreen, that place is moved and scaled to fit where the window is now.
The choice is made when the window enters fullscreen, or when a window is
opened from a fullscreen one. These do not redo it while the window stays
fullscreen: a config reload (`renderer`, `window-show-tab-bar`), a switch
from Direct3D 11 to OpenGL after a renderer failure, a scaling change, or a
monitor added, removed or moved. A monitor attached at the extended edge then
shows a one-pixel line of the window along its edge until you leave
fullscreen (F11).

The universal palette puts actions, live tabs, panes, Windows profiles,
named layouts, and native settings in one fuzzy-ranked, keyboard-driven
list. Type a prefix to filter one category: `>` actions, `@` tabs, `/`
panes, `~` profiles, `:` settings, `%` themes, `!` recent commands, `^`
layouts, or `?` for help. The line under the search field says what to
type, how many results match and what Enter does; `command-palette-hint =
false` hides it and makes the palette one row shorter. A message shown while
the palette is open (a help answer, an action that could not run, a
notification that falls back to a message) brings that row back until you
type again or close the palette. The native Settings window stages edits
until Save
(or Discard changes, which first asks how many fields would be lost) and
patches your config without rewriting unrelated text. While you edit, Window
theme and Background opacity preview in the open windows; the other fields,
font size among them, take effect when you save.
A preview stays a preview: a config reload or a Windows light/dark switch
keeps it unsaved and still shown, and Discard changes or closing without
saving takes it back. The one exception is a reload whose file now has the
same value: Settings takes that as saved, and the preview ends with it in
effect. The window's "Open in default editor" button, and
`noctty +edit-config` when neither `VISUAL` nor `EDITOR`
is set, open the config through the `.txt` association rather than the
file's own; they refuse a network or mapped-drive path and a link (symlink
or junction) whose target is not a local file, but follow a checked local
link. Settings also still refuses an executable-type extension, and a
failure shows in Settings' status line (a banner from the app, stderr from
the CLI).
Details for both
are in the [capability matrix notes](windows-capability-matrix.md#notes).

A Settings field whose value differs from noctty's built-in default has a bar
in front of it (the accent color, or the text color in High Contrast) and a
**Reset** button after it, and UI Automation reports its `ItemStatus` (MSAA
its description) as "Changed from the default". The button, the field's context menu (right-click
the field's label, a dropdown or a checkbox, or press Shift+F10 on one; a text
field keeps its own Cut/Copy/Paste menu) and Ctrl+Shift+Delete in the field
all put the default back. A reset is an edit like any other: it previews where
the field previews, waits for Save, and Discard changes takes it back. Save
writes the default as that key's line (`font-size = 12`); for Default profile
it removes the line, since its default is no line at all. The comparison is
with the value in effect, so a field an included file sets is marked too, and
after a reset and Save the include still wins: Settings then says the saved
value is overridden, as it does for any edit. A reset made after the file changed under
an edit is measured against the file as it is now, so Save writes the
default over the file's value. Background blur and link
previews, which Windows does not support, keep whatever the file says and
offer no reset.

A field's label also says, at its right end, where the saved value comes from
when a line sets it: "Set in noctty.conf, line 4" for a line of a config file
(the one Settings saves to, or a file `config-file` names, by its file name),
"Set by the theme Nord, line 7" for a line of the theme's file, and "Set on
the command line" for an argument noctty was started with. A field that no
line sets says nothing there: its value is the default, or one noctty worked
out when it read the config. MSAA reads the same in the field's description,
after "Changed from the default" when that applies. The label describes the
saved value in effect, not an edit waiting for Save, so a field whose value
comes from an included file or the command line says so before you change it.
Save writes the edit to the config file Settings saves to, and to no other
file. When a file read after it (one that `config-file` names) or the command
line sets the same key, that value still wins, and Settings says so, naming
each such setting with the line that wins: "overrides font-size (line 2 of
included.conf)". The theme is read before the config file, so a value the
config file sets wins over the theme's. When noctty's command line names a
Default profile (a jump-list entry does), that choice is for that process
only: Settings shows and saves the config files' value, and its label names
the file and line that set that value, if any.

**Search settings** at the right of the Settings header (Ctrl+F from
anywhere in the window) narrows every page to the settings whose name,
description or keywords contain every word typed, ignoring the case of ASCII
letters; `@modified`
narrows it to the settings that differ from their defaults, and combines with
words (`@modified font`). Each page keeps its own place: its button on the left
shows how many settings the search found there, and a page with none says
which pages have them. The line under the page title says how many match in
all and on the page shown (or, on a page with none, how many the first page
with matches has), and screen readers hear it as a polite live region once
typing pauses. Enter in the field goes to the first setting found, on the
page shown or else on the first page that has one; Escape in the field clears
it. Escape in an empty field, or while the close prompt is up, does what it
does elsewhere in Settings: it asks to close, or is the prompt's Keep editing. Rows the search hides
are out of the Tab order and the UI Automation tree. With `@modified`, the list
is taken when the search runs: an edit, a reset, Discard changes or a reload
leaves the rows where they are until the search changes or a page is shown
again. A command palette jump to a setting the search hides clears the search,
and so does Settings showing a field whose value it will not take.

**All settings**, the last page on the left, lists every key the config file
can hold, with the value in effect and the first sentence of what it does; a
key that Windows accepts but does not honour (background blur, the GTK keys)
says so instead. Up and Down select a key, which opens to its whole
description and the line of the config file that sets it. A value set
elsewhere names the file and line that set it (a file `config-file` names,
the theme's file) or the command line, and says when a line of the config
file sets the key too and does not take effect (for a key whose lines can add
up, such as `font-family` or `keybind`, only that the file has a line for it
too, since a later line can clear or replace it). Only a line noctty took when
it read the file is said to set a key: a line whose value it refused, or one
written since it last read the file, is said to mention the key and not to
take effect. A command
line's `command` or `initial-command` wins over a file read after it, and is
named as the command line's. A command line's `default-profile` is for that
process only: the page shows the config files' value, as the Shell page does,
and names the file and line that set it. A value no line sets but
noctty worked out when it read the config (`click-repeat-interval`, from
Windows' double-click time) says that. The file is read
for this only from a local drive, as UTF-8 or as UTF-16 with a byte order
mark. It is never read through a symlink or junction, on the file or a folder
above it, that leads anywhere else, such as a network share. Nor is it read
when it or a folder above it is a cloud placeholder of OneDrive or another
cloud-file provider, which a read would make the provider fetch first while
the window waits. When it cannot be read, the page says so instead of a line.
Enter, or double-clicking
the key, opens the config file the way "Open in default editor" does (through
the `.txt` association), which takes no line number, and the editor may put
the cursor anywhere: go to the line shown. Ctrl+C copies the key's name. A key
that has a control in Settings (font size, opacity, the clipboard policies and
the rest) has an **Edit on _page_** action: F2, or clicking it, goes to that
control on its own page, focused, so the edit is the control's own, previews
or waits for Save as it does there, and Save patches only that key's line. A
key with no control says it is changed in the config file; background blur and
link previews, whose controls Windows does not support, have no Edit and say
why. Shift+F10 or a
right-click offers the row's actions. The value shown is the one in effect: a field you
have changed on another page but not saved yet, even one whose change you can
already see in the open windows, keeps its saved value here and is marked as
changed and not saved yet. The search covers
this page too, by each key's name, value and description, so its count counts
every setting once: searching "padding" finds the three padding fields on
Appearance and the four `window-padding-*` keys here, "4 settings match".

**Keybindings** lists every key binding in effect: the defaults, with the
config file's `keybind` lines applied, key tables and sequences included. Each
row shows the keys (with a key table's name and `/` first, and flags such as
`global:`), the action, and the first sentence of what the action does; Up and
Down select a binding, which opens to the action's whole description and says
whether it is one of noctty's defaults or the config file's own. The list is
read-only: Enter opens the config file, where bindings are changed, and Ctrl+C
copies the binding as `keybind = ...` lines to paste there. The search covers
the bindings too, by keys, action and description, and counts each as one
match on this page; `@modified` keeps the ones the defaults do not have.

## Running elevated

Use **New Elevated Window** in the command palette, or bind
`new_window_elevated:`. The empty payload uses the current/default Windows
shell profile; `new_window_elevated:<profile-key>` selects a detected profile
by key. Windows shows a UAC prompt before the new process starts. Cancelling
the prompt leaves the current window unchanged. The relaunch call is
synchronous, so the initiating window is unresponsive while the UAC prompt is
open.

The roadmap originally asked for a per-profile `run elevated` flag. There is no
such profile property, for the detected shells or for
[user profiles](#user-profiles); the per-profile equivalent is a
`new_window_elevated:<profile-key>` binding, for example
`new_window_elevated:user:py312`. An elevated user profile from a config file
is named to the elevated process, which builds it from the same files, and so
is a [Visual Studio shell](#visual-studio-developer-shells)
(`new_window_elevated:vs:<instance id>:cmd`), unless UAC would run the window
as another account (see [User profiles](#user-profiles), Limits).

An elevated noctty is a separate process and a separate window. Its title is
prefixed with `Administrator: `. Elevated and non-elevated tabs cannot be
mixed in one window: Windows isolates the processes with UIPI, and injecting a
shell across that boundary is not a supported design.

Single-instance IPC is scoped by integrity level. A normal launch and
`+new-window` forward only to an existing noctty at the caller's integrity
level. From an elevated shell, `+new-window` therefore opens in the elevated
group (and starts an elevated noctty when that group is absent). A
default-terminal handoff does not use this forwarding at all (see
[Default terminal](#default-terminal)), so it never joins an integrity group.
It has not been run from an elevated console, and whether COM would serve
such a console from a per-user registration is not established. The
automation surface is scoped identically:
`+list-windows` sees only its integrity group and `+perform-action` can target
only windows in that group. The same commands from a non-elevated shell see
only the non-elevated group; neither direction silently forwards or automates
a window across the integrity boundary.

Toast activation, Explorer, and jump-list launches start a medium-integrity
process. They cannot activate into an existing elevated window and instead use
or start the `.medium` group.

A split-token elevated process (`TokenElevationTypeFull`) does not read or
write `%LOCALAPPDATA%\noctty\session-state.json`. It never restores an earlier
workspace, overwrites the non-elevated saved workspace, or gets resurrected by
session restore. With UAC disabled, or under the built-in Administrator
account, Windows reports the process as elevated but uses the default token
elevation type. In that case the `Administrator: ` title prefix and
`.elevated` pipe grouping still apply, while session restore remains enabled
because there is no non-elevated split-token counterpart to protect.
Configuration and other per-user state still resolve from the same
`%LOCALAPPDATA%\noctty\` profile as the non-elevated process.

An elevated noctty loads the same config files as the non-elevated process:
`%LOCALAPPDATA%\noctty\config.ghostty` (unless that process was started with
`--config-default-files=false`) and the same explicit `--config-file`
overrides. Those files remain writable by the ordinary user account, so
anything that can modify the configuration, including `command`,
`shell-integration`, and theme paths, runs at high integrity the next time an
elevated window opens. When a standard user enters an administrator's
credentials instead, the elevated process runs as that administrator and reads
that account's `%LOCALAPPDATA%` config; a forwarded `--config-file` still names
the same file.

An elevated window started by noctty is given only a short command line: the
config files above (`--config-file` and `--config-default-files`),
`--visual-studio-profiles`, the working directory of the pane it was opened
from (noctty's own when there is none), the `class` setting when one is set,
and the profile it should run. Other command-line
overrides are not forwarded, so `--env=NAME=value`, `--font-size` and the rest
do not reach it. That is deliberate for `--env=`: a forwarded value would
appear on the elevated process's command line, where other programs can read
it (process tools and process-creation auditing), and an `--env=` value may be
a secret. To give an elevated window a setting, put it in a config file both
processes read (an `env = NAME=value` line, for example) or in a profile
defined there. Such a profile's command and variables stay off the elevated
command line, except in the cases listed under Limits in
[User profiles](#user-profiles) and when Windows cannot say what kind of token
the process has.

At process startup, noctty restricts bare-name DLL resolution to the
application directory, System32, and explicitly added DLL directories. The
current directory and inherited `PATH` are excluded from that search order.

UIPI also prevents files from being dragged from non-elevated Explorer into
an elevated noctty window. No message-filter exception is installed; use a
shell command or an elevated file manager when the elevated terminal needs a
path.

Global bindings remain desktop-wide Win32 `RegisterHotKey` registrations.
Whichever noctty process registers a chord first owns it, regardless of the
process integrity level; a later process logs a registration conflict. The
losing process retries on configuration synchronization or restart, not
automatically when the winner exits.

## Session restore and recovery

Session restore persists host windows, tabs, split layout, selected
profiles, working directories, and explicit titles. It does not restore
child process state. Terminal contents come back only when
`window-save-state-scrollback` is set to a nonzero line count; the default
is `0` (off) because terminal output becomes data at rest and can contain
secrets. The value is a request clamped to 10,000 lines, not a guarantee:
all panes share a 512 KiB encoded budget, each pane is pre-limited by its
current width, and any line over 16 KiB is omitted, so wide panes and panes
captured later can keep fewer lines.

Snapshots are plain text without colors or styles. Soft-wrapped rows become
separate hard lines, a row containing invalid UTF-8 or control bytes other
than tab is dropped whole rather than sanitized, and a capture taken while
the alternate screen is active records the TUI screen instead of the shell
history. Each restored pane ends with a
`--- RESTORED SNAPSHOT END | ...Z ---` separator carrying the capture time,
and the whole snapshot sits above the live prompt in scrollback so the
shell's startup repaint cannot destroy it. Engaging `toggle_secure_input`
once excludes that pane from snapshots for the rest of the session, even if
the indicator is later turned off.

One noctty process owns the saved session: the first one started normally,
which restores it (or opens its first window when there is nothing to
restore). Only that process saves it: as the session's last window goes, at
sign-out, shutdown or reboot, when the display configuration changes, and one
second after a burst of window, tab or pane structural changes settles. These
checkpoints use the same ownership, scrollback opt-in and sensitive-input
exclusions as the save when the last window goes; startup restoration
completes before checkpointing is enabled.

The saved session is what was open when the session ended, taken just before
it went. When windows close one at a time, that is what the last window held,
however it went: its close button, Alt+F4 or the taskbar, `close_window`, the
X of its only tab, `close_tab:this` on its last tab (saved as the tab closes,
not when its undo time runs out), `close_surface` on its last pane, or its last
shell exiting. A `quit`, `close_all_windows` or an update install saves every
window it closes. The quick terminal is never a session window, and neither is
a window left empty after its last tab closed, which stays only for undo. Undo
history is never saved: a tab or pane closed while other tabs or windows stayed
open does not come back on the next launch, even if noctty quits before its
undo time runs out. Undoing the close of the last tab, or opening a new tab or
window, continues the session. No save deletes the file: with no window to
record, a save writes nothing.

One exception: a restore that ended by itself before anyone used it. If
nothing has used the session since startup restored it, and every program in
the panes it still holds has ended by itself (a WSL distribution that fails to
start, say), saving it back would open and close it again at every launch.
"Used" means input reached a pane while its program ran: a key, a click, the
mouse wheel, a paste or drop, a command run from the command palette, or text
sent by automation (`+send-text`). Opening a tab, pane, window or the quick
terminal counts too. An action sent with `+perform-action` counts only when
it opens one of those: it cannot send input to a program. A key pressed in a pane whose program has already ended only closes it,
and does not count. When the session ends that way, noctty renames the saved
session to `session-state.json.restore-ended` (or `.1` up to `.4`) instead of
saving it, writes no checkpoint for it meanwhile, and the next launch opens a
fresh window. Rename the file back to try that session again. Nothing is
deleted or replaced: with all five names taken, the file is left where it is
and the next launch restores it again. These names are separate from the
`.restore-failed` names below, so they never stop a session that keeps
ending the process from being moved aside.

The save at sign-out, shutdown or reboot is the last one: the sign-out also
ends the shells, and the panes they leave are not saved over it. A launch that forwards
to a running noctty, a window opened with `--working-directory` (Explorer's
"Open noctty here" and the jump list's recent folders), with
`--default-profile` (the jump list's user profiles and Visual Studio shells)
or with `-e` or `initial-command`, the startup profile picker, a `--launch-layout` or
`initial-window = false` run, a default terminal handoff and a second
instance under `single-instance = false` start without the saved session and
leave it untouched when they exit. When one of these is the first noctty
running, windows later forwarded into it are not saved either, and the saved
session stays as it was until a normally started noctty owns it again. The
owner holds `session-state.json.lock` while it runs, so a second instance
does not restore the same windows again.

If the session-state file is unreadable, noctty moves it aside to a sibling
with a `.corrupt` suffix, logs the failure, and starts with a fresh window.
When an earlier quarantine file already exists, a numeric suffix is added
(`.corrupt.1` up to `.corrupt.4`). Once all five exist, the one written
longest ago is replaced, so a file that keeps failing cannot fill the folder.
If the move fails, the original file is left untouched.

A field this build does not know is skipped, so a file from a build that added
one within the same schema version still restores, whether it sits on a window,
a tab, a pane or beside a node's `pane` or `split`; a window `state` name it
does not know restores as a normal window. A new kind of node or a new `axis`
name is not additive and needs a new `schema_version`. A file with a newer
`schema_version` is not unreadable, only not understood: noctty leaves it
exactly as it is, starts with a fresh window, and does not save a session over
it for the rest of that run. The startup history (`startup-attempts.json`) is
read the same way, and `integration.ps1` is not replaced by a build whose copy
declares an older `noctty-integration-revision`. Builds that predate this
still parse strictly, so downgrading to one while a saved state contains
`scrollback` can quarantine that file as `.corrupt`. For a saved fullscreen
window, v1.3.132 and later restore it as normal at its saved rectangle if they
do not understand fullscreen; v1.3.131 and older reject the unknown state and
move the session file aside as `.corrupt`.

A restored window comes back at the rect it was saved with, in screen
coordinates, and as maximized if it was or was minimized from maximized. If
the title bar would no longer be reachable on any monitor (a monitor was
unplugged or the layout changed, or Windows capped an extreme size or position),
the window moves to the nearest monitor's
work area, its size capped to it. A window with a caption's worth of title bar
(48 px wide) on some monitor stays where it was, even if the rest
of it hangs off the screen. A launch that asked for a minimized window
(`start /min`, a shortcut set to Run: Minimized) restores windows the same
way: they come back at their saved rect, not minimized.

`maximize = true` and `fullscreen = true` (or `--maximize` and
`--fullscreen=true` on the command line) apply to restored windows too: each
is placed at its saved rect first and then maximized or made fullscreen, so
the saved rect is the one it returns to. Without them a window comes back in
its saved state, including fullscreen. A window saved while fullscreen comes
back fullscreen even with `fullscreen = false`. With `fullscreen = true`, every
window starts fullscreen and is saved that way unless you leave fullscreen before
the session saves. This includes windows made fullscreen by that setting.
After changing it to `fullscreen = false`, restored windows still come back
fullscreen until you leave fullscreen in each window (F11) and the session saves
again; this matches Windows Terminal's persisted layouts. Leaving fullscreen returns to
its saved normal rectangle, or to maximized if it was maximized before entering
fullscreen; restoring that maximized window then returns to the saved normal
rectangle. Named layouts continue to save only their tab and pane shape.
The state file remains schema version 1: older builds that tolerate unknown
state names restore a saved fullscreen window as normal at its saved rectangle
and ignore the optional `fullscreen_maximized` field.

A snapshot that merely exceeds the limits above (too many lines, a line over
16 KiB, or the shared budget) is dropped on load and the window's layout still
comes back. A snapshot of the wrong shape, such as a hand-edited
`"lines": "not-an-array"`, makes the whole document malformed and takes the
quarantine path instead, so that window's layout is not restored. Nothing is
deleted either way.

Three consecutive pre-ready startup failures select an ephemeral safe mode:
built-in config, no session restore. `noctty --safe-mode` picks it for one
launch. Safe mode never overwrites your config or quarantined state. A launch
that ends at the OpenGL startup dialog is recorded but not counted, and does
not end a run of other failures either: safe mode still needs working OpenGL
or WARP, so it cannot help when both failed (see
[Starting without OpenGL](#starting-without-opengl)). A crash, in OpenGL,
Direct3D 11 or anywhere else, still counts.

Each launch records in `startup-attempts.json` the noctty version that started
it, when it began restoring the saved session and whether that restore
finished. When all three failures ended during a restore, safe mode alone would
only postpone the next three, so the safe-mode launch also renames
`session-state.json` to `session-state.json.restore-failed` (or `.1` up to
`.4` if earlier ones exist) and its notice says so; the next normal launch
starts with a fresh window. Nothing is deleted or replaced: rename the file
back to try that session again. A session another running noctty owns, or one
with all five `.restore-failed` names already taken, is left where it is, and
that safe-mode launch says only that the session was not loaded.

## Named layouts

A named layout captures the focused window's tabs, split trees, selected
profiles, working directories, and explicit pane and tab titles. It omits
window position, size, and state. Each layout is the session-state JSON
schema with exactly one window, stored as
`%LOCALAPPDATA%\noctty\layouts\<name>.json`. Per-pane commands come from the
saved profiles; layout files have no separate command field.

- Names accept ASCII letters, digits, spaces, dots, underscores, and
  hyphens, up to 64 bytes. Leading or trailing spaces and dots are rejected,
  as are Windows reserved device names such as `CON` or `COM1`.
- A corrupt or structurally invalid layout file is quarantined with the same
  `.corrupt` rules as session state. A transient read failure is reported
  without quarantining, so a locked or briefly unavailable layout is not
  moved aside.
- A layout that would open more than 16 tabs or 64 panes is refused without
  quarantine.
- Window position, size, and maximized state are stripped before validation
  and ignored on launch; a layout describes a shape, not a placement.
  Partial or stale geometry such as `x` without `y` or a zero width does not
  quarantine an otherwise valid shape.

Treat the `layouts\` directory as config-level trust. Launching a layout
starts one shell per pane, using the working directories and profiles the
file names. Anyone who can write to that directory can influence what your
next layout launch runs, exactly as they could by editing your config.

Run **Save Current Window as Layout…** from the command palette (or bind
`prompt_save_layout`) to prompt for a name and save the window the prompt was
opened from; if a layout with that name already exists, noctty asks once before
replacing it. You can also bind `save_layout:<name>` to save or atomically
replace a layout directly, and `launch_layout:<name>` to open it in a new
window. Saved layouts appear in the command palette as `Launch layout: <name>`
(filter with `^`). From the command line,
`noctty +new-window --launch-layout=<name>` forwards the request to a running
instance or launches cold when none is running.

The warm (running-instance) half of that command is not a forwarded
configuration argument. It is a dedicated IPC request whose whole payload
is the layout name, revalidated on the receiving side against the same
character, length, traversal, and reserved-device rules the CLI applies, and
resolved server-side against `%LOCALAPPDATA%\noctty\layouts\`. So
`--launch-layout` cannot be combined with other `+new-window` arguments;
mixing them is refused. `launch-layout` is not on the forwarded-argv
allowlist and will not be added: a layout names a file that selects
profiles, profiles carry commands, and code selection is what that allowlist
exists to refuse. The keybind and the command palette do not go over IPC at
all.

`--launch-layout` is a command-line-only, one-shot option. Setting
`launch-layout` in `config.ghostty` is ignored with a warning, because a
configuration file is read on every start and the layout would replay on
each launch. The layout module also exposes name enumeration and the
`+new-window --launch-layout=<name>` argv builder for future jump-list
integration; noctty does not currently add jump-list layout entries.

## Updates

Open **Settings → Updates** to choose a mode, release channel and feed.
Save to apply changes. On the stable channel, **Check for Updates** in the
command palette checks immediately, even with automatic checks off.
Safe mode blocks all update checks. If noctty cannot read the update
settings reliably, fix the config problems and reload before checking.

| `auto-update`     | What happens                                                                              |
| ----------------- | ----------------------------------------------------------------------------------------- |
| `check` (default) | Check in the background. Choose **Download** to fetch and verify the update.              |
| `download`        | Check, download and verify in the background.                                             |
| `off`             | Stop automatic checks and downloads. You can still check and download by hand in the app. |

Choose **Install** and confirm when you are ready to close your windows
and sessions. No mode installs silently. You can **Cancel** a download
you started. The notice shows **Cancelling** until you can retry.
Choose **Dismiss** to skip that version. A manual check can bring it back.
If a newer version appears between the notice and your click, noctty
shows the new version and waits for you to choose **Download** again.

Automatic checks run on startup and every six hours while a window is open
and no staged update is waiting. A successful check is reused for 24 hours.
The cache remembers which packages the feed offered for your architecture.
Switching to `download` during that time does not repeat the transfer.
Choose **Download** or **Check for Updates** to refresh immediately.
The channel follows this build by default. Prereleases (`tip`) are managed
manually. See [PRIVACY.md](../PRIVACY.md) for what the updater sends.

### Using an internal mirror

For a segmented network, put the mirror URL in your main config before
first launch. This takes precedence over themes, which can also supply
update settings. You can also set **Update feed URL** in Settings.

```ini
auto-update = check
auto-update-channel = stable
auto-update-feed-url = https://updates.example.org:9443/noctty/latest.json
```

A nonblank config value takes precedence over `NOCTTY_UPDATE_FEED_URL`.
When both are blank, noctty uses its latest stable release on GitHub.
An invalid or unreachable override stops the check without trying GitHub.
Changing the feed clears the old release and dismissal. The new feed
cannot install a download from the old one. If another copy is launching
Setup, retry the check after launch. Once Setup starts, other copies can
check their own feeds while the installed copy keeps its recovery record.
Restart the installed copy after Setup finishes to check the result.
Saving a different mode, channel or URL cancels pending work and removes
the old notice.

Serve a GitHub Releases JSON object encoded as UTF-8 without a byte order
mark over HTTPS with a Windows-trusted certificate. The feed and `html_url`
are stored locally, so use plain URLs
without credentials, query strings or fragments. Use absolute HTTPS URLs
on the feed's **same host and port** for the release page, checksums and
assets. Redirects must also stay on that origin. Only the official Noctty
GitHub API endpoints for the latest release and specific stable tags can
follow links to GitHub's release and download hosts. The updater connects
directly without proxy discovery, cookies or automatic authentication.

A minimal setup feed for x64 looks like this. Replace the example version
and URLs with those for the signed release you mirror.

```json
{
  "tag_name": "v1.4.100",
  "html_url": "https://updates.example.org:9443/noctty/1.4.100",
  "assets": [
    {
      "name": "SHA256SUMS-windows-x64.txt",
      "browser_download_url": "https://updates.example.org:9443/noctty/1.4.100/SHA256SUMS-windows-x64.txt"
    },
    {
      "name": "noctty-1.4.100-windows-x64-setup.exe",
      "browser_download_url": "https://updates.example.org:9443/noctty/1.4.100/noctty-1.4.100-windows-x64-setup.exe"
    }
  ]
}
```

Mirror the original files unchanged. A portable-only mirror can omit the
setup executable. For portable copies list the checksum file alongside
`noctty-1.4.100-windows-x64-portable.zip` and
`noctty-1.4.100-windows-x64-portable.manifest.ps1`. For ARM64 add the
corresponding files with `arm64` in place of `x64`. Publish the feed after
the files are available. Use a stable version tag and omit draft and
prerelease flags or set both to false. Windows may contact certificate
issuers during signature verification.

### Download and installation safeguards

Update requests allow 30 seconds for connection setup (including DNS and TLS),
the response headers, and each body read. A stalled request is canceled before
the worker finishes, so a later check can retry. A download that keeps making
progress may take longer than 30 seconds. Requests use Windows' certificate
trust with TLS 1.2 or later. Checksum and publisher verification still apply.
They accept only uncompressed responses, and a response that arrives
compressed anyway is refused.

Both **Download** and automatic downloads verify the selected installer or
portable ZIP against the architecture-specific SHA-256 file. The installer
or extracted noctty executable must have a valid Authenticode signature.
Its major, minor and patch versions must match the release on offer, both
when it is staged and before installation. Changing the offer invalidates
any pending installation confirmation. Portable updates additionally
require a signed payload manifest whose SHA-256 entries cover every
extracted file. Each extracted `.exe`, `.com`, and `.dll` must pass its own
Authenticode check.

Starting with v1.4.102, the updater recognizes Noctty's Azure Artifact
Signing identity. Windows must trust the signature, and both the policy CA
and the subscriber EKU must match the updater's pins. It still checks
self-signed releases against the SHA-256 pin for the legacy public key.
If an older updater rejects an Azure-signed release,
[verify the download](verify-release.md) and install it manually.

Microsoft's bundled `conpty.dll` and `OpenConsole.exe` each need a trusted
signature and an exact match for the SHA-256 in `dist/windows/conpty-redist.json`.
See [ADR 0005](adr/0005-pin-updater-publisher-public-keys.md) and
[ADR 0006](adr/0006-code-signing-certificate-decision.md) for the two
publisher policies.

Only a setup-managed copy or one with the `noctty.portable` marker stages
anything. A copy installed another way (Scoop, a ZIP extracted without the
marker) cannot apply a staged update, so `download` mode downloads nothing for
it and its notice opens the release page. A version that is already staged and
still verifies is reused instead of downloaded again, whether the check was
forced or answered from the 24 hour cache, and dismissing the notice for a
staged update keeps the staged files and records the dismissal.

For installer-managed installs, the update notice can launch the verified
staged installer. Applying an update is always user-initiated. The notice says
that installing closes all windows and running sessions. While the Settings
window has unsaved changes, a banner asks you to save or discard them
and then press **Install** again. Otherwise noctty asks you to confirm,
even if no terminal would prompt on close. After you confirm, it checks
Settings again, then re-verifies the staged installer, launches it
elevated (UAC may prompt), records apply intent, and exits the app. If that
record cannot be written, noctty logs it and exits anyway, and the check for
an unfinished update described below has nothing to go on. The silent setup
starts noctty again when it finishes, through Explorer so that it is meant to
run as the logged-on user and not elevated, so an update that works ends with
a new window. (The wizard's "Launch noctty" box starts it the same way.) That
de-elevation is the intended result and has not been measured on a real
install. If a later
start finds that the build is still the old one after an Install, and that
Setup is no longer running, a banner says the update did not finish and names
the setup log (`updates\<version>\logs\apply.log` under the noctty state
directory); the staged installer is kept, so **Install** is offered again. A
banner that says Setup left no log means it started but could not write one,
or was stopped first. Only a setup-managed copy reports this, because the
update state is shared by every copy of the user's. Declining the elevation
prompt does not quit noctty or record anything: the banner just says the
installer could not be launched.

For portable installs, the notice's button is also **Install**, and it behaves
the same way up to the point where it starts: Settings, the same question, and
the second Settings check. It then re-verifies the staged ZIP payload, records
the pending update, and exits noctty. On the next launch, noctty backs up the
files being replaced, swaps in the staged payload, and starts the new build.
The new build confirms the update only when its version matches the staged
target; otherwise noctty restores the backup. A new build that exits with an
error during the bounded startup check, or a swap that remains unconfirmed on
a later launch, also rolls back and relaunches the previous build.

If recovery files are lost after a swap, noctty abandons the unrecoverable
transaction, launches the installed build, and shows a warning with manual
recovery guidance. `NOCTTY_PORTABLE_UPDATE_BYPASS=1` is the manual escape hatch
for portable-update startup recovery: set it only for the process being
launched to skip that recovery attempt. This bypass does not verify, complete,
or roll back the update, so reinstall or update manually afterward if the
installed build is inconsistent.

Portable apply fails closed until a release publishes that signed complete-file
manifest. Releases without it are not downloaded or staged for portable apply;
the notice offers **Open Release** for manual updating.

### Installing and upgrading while noctty runs

Setup (run by hand, by WinGet or by Chocolatey) asks a running noctty to close
through Windows Restart Manager before it replaces the files. noctty agrees
when quitting would ask nothing, and closes. The process that owns the saved
session, the first noctty started normally, first saves its windows, tabs and
splits, as `quit` does; the quick terminal is not saved. It also asks Windows
to let Setup start it again when Setup finishes, with the last
`--config-file` and the `--class` it was started with (no other arguments,
and no earlier `--config-file`), and that start restores the session; the
programs that ran in its terminals are not started again. Any other noctty
process closes without saving and is not started again; the session owner
brings the session back. No process saves or is started again in safe mode,
when elevated through UAC, or with `window-save-state = never`. Ownership
is per process: a process started with `--working-directory` (Explorer's
"Open noctty here"), `-e` or `initial-command`, the startup profile picker,
`--launch-layout` or `initial-window = false`, or as a default terminal
handoff, does not own the session, and windows forwarded into it are not
saved either, but a later noctty started normally that does not forward to
it (under `single-instance = false`) can still own the session
([Session restore and recovery](#session-restore-and-recovery)). Setup
starts noctty before its last page, so in the setup wizard, leaving
**Launch noctty** checked there opens one more window.
Setup's restart of noctty itself has not been tried on a real install.

With the default `confirm-close-surface`, noctty declines, without a prompt,
while a terminal runs a program (the programs `confirm-close-surface` asks
about), and it always declines while Settings has unsaved edits. The
declining process stays open and loses nothing, but Setup cannot replace the
files and stops; a silent Setup under a package manager exits with code 5.
When several noctty processes run, one that agreed may already have closed
(as described above); a Setup that stops does not start it again. Finish or
close those programs and run the upgrade again. For the same reason an
upgrade started from inside a noctty tab is declined: the package manager is
a program running in that terminal, and closing noctty would end it. Run it
from another terminal. With `confirm-close-surface = false`, noctty asks
about no program, so it agrees and closes even while a package manager runs
in one of its tabs, which ends that upgrade.

When the copy being upgraded is 1.3.134 or older, the running old version
answers Setup, so it behaves as that version did: Setup may fail to close it,
or close its windows one at a time so that the saved session keeps only the
last one. Quit noctty before such an upgrade. The in-app **Install** is not
affected: it quits noctty itself and Setup starts it again, through Explorer,
as described under [Updates](#updates).

## Quick select & copy mode

`Ctrl+Shift+Space` runs `toggle_quick_select` for the focused terminal
surface. Quick select scans the visible viewport once when it opens and
labels matching URLs, paths, git SHAs, IP addresses, and UUIDs. Type a label
to select its target. Backspace removes one typed label character; Esc
cancels and returns keyboard focus to the terminal. Quick select also closes
on resize, on a click, and when the surface loses focus.

Completing a label copies the matched text to the clipboard. Hold Ctrl while
completing to open a target that begins with an allowed URL scheme or names a
file or folder on this machine (`C:\dir\file.txt`, `.\src\main.zig:12:5`,
`src\a.cs(3,4)`, and outside WSL `/c/dir/file.txt`, as described below);
other targets, network shares included, are copied. A path
opens through the same checks as a Ctrl+click on it, with a trailing
`:line:col` or `(line,col)` left off: it must exist and must not be a program
or script. When it is refused, a banner says it was not opened. Hold Alt to
paste through the normal protected-paste path. Opening is narrower than
matching: `file:` URLs are labeled and can be copied, but Ctrl will not open
them, because the system handler would run `file:///C:/...exe` straight from
terminal output. Alt-paste also runs the same classifier as the
drag-and-drop path, so a match carrying shell metacharacters,
environment-variable expansion, or control bytes raises the paste
confirmation.

A Ctrl+click (or Ctrl in quick select) opens an `http`, `https` or `mailto`
link at once. A link with one of the other schemes noctty opens (`ftp`,
`ssh`, `git`, `tel`, `magnet`, `ipfs`, `ipns`, `gemini`, `gopher`, `news`)
asks first: the prompt shows the exact link and the app currently set to
open it (or says no app is set), and starts on Cancel. Windows opens the
link with whatever app is set when you accept. A Ctrl+click on a `file:`
link to this machine follows the path rules below. Links with any other
scheme are not opened.

The same matcher finds paths for Ctrl+click links and double-click selection:
`C:\dir\file`, `C:/dir/file`, `\\server\share\file`, `.\file` and
`dir\file.ext`, with an optional `:line:col` or `(line,col)`. A path ends at
`;`, `,`, `"`, an unbalanced bracket, and a trailing `.`, `!`, `'` or `}`; a
pair of brackets inside it, as in `Program Files (x86)`, stays. Spaces inside
a path stay part of it: a space continues the path after a word whose last
segment has no dot (`Program`), and after one that has a dot (`git.exe`,
`Node.js`) only when the next word starts like a folder name and has a
backslash in it (`Tools\x.exe`), so a URL or another path after a file name is
its own link. So `C:\a.txt copied` ends at `.txt` and
`C:\Program Files\Git\bin\git.exe failed` at `git.exe`, while
`C:\Program Files\Node.js Tools\x.exe` stays whole. A path whose last segment
has no dot still takes the words after it (`C:\Users\amant and then` is one
match), because that cannot be told from a folder with a space in its name.
A path inside single or double quotes ends at its closing quote.

In a pane that does not run WSL, an absolute drive path as MSYS2, Git Bash
and Cygwin print it opens as the Windows path it names: `/c/Users/me` and
`/cygdrive/c/Users/me` open `C:\Users\me`, and a relative link resolves
against a pane directory reported in that form (`/c` included). The Windows
path then goes through the same checks as one written `C:\Users\me`: it
opens only if it exists on a local drive and is not a program or a file
Windows would run or install when opened (`.cmd`, `.ps1`, `.msi`, `.lnk` and
the like). So a letter that is not a local drive, a network drive, a missing
file and `/c/x/run.cmd` are refused, while `/c/x/config.fish` opens like any
document. A drive's root is never opened from text, just as `C:\` is not a
link: `/c` alone is a switch in `cmd /c` far more often than a drive.

### Opening a file location in your editor

Set `editor-command` to open a compiler's file location, such as
`src\main.zig:142:9`, `src/app.ts:18` or `src\file.cs(12,3)`, in your
editor at that line and column, with a Ctrl+click or with Ctrl in quick
select:

```
editor-command = "C:\Program Files\Microsoft VS Code\Code.exe" -g {path}:{line}:{col}
```

```
editor-command = C:\Users\me\AppData\Local\Programs\Zed\zed.exe {path}:{line}:{col}
```

```
editor-command = "C:\Program Files\Notepad++\notepad++.exe" -n{line} {path}
```

The first word is the editor's full path, an `.exe` on a local drive, in
double quotes when it holds a space; noctty does not search `PATH`. For VS
Code, name `Code.exe`: the `code` command on `PATH` is a `.cmd` script.
`{path}` (required), `{line}` and `{col}` are filled in inside the argument
they are in, so `{path}:{line}:{col}` stays one argument; a location with
only a line gives `{col}` the value 1. Write `{path}` without quotes. noctty
starts the editor itself, without a shell, and quotes each argument, so a
file name with spaces, `%`, `&` or `^` reaches the editor as written. A value
that both starts and ends with a double quote loses that outer pair when it is
read, as every config value does, so such a value needs one more pair around
it:

```
editor-command = ""C:\Program Files\Microsoft VS Code\Code.exe" --goto "{path}:{line}:{col}""
```

The config load refuses, as a config problem, a program that is not a full
path to an existing Windows program this PC runs, a script (`.cmd`, `.bat`,
`.ps1`), a Scoop shim, and a program that runs what it is given: cmd,
PowerShell, pwsh, WSL, bash, zsh, fish, Nushell, Elvish and other shells,
Windows Script Host, mshta, rundll32, Python, Perl, Ruby, PHP, Lua, Tcl,
Node, Bun, Deno, Java and the like, also under a version-numbered name such
as `python3.12.exe`. Opening a file with one of those could
run it. A Windows program here is an `.exe` whose headers are a Windows GUI
or console program's (x86, x64 or ARM64; not a DLL, a DOS program or a
native-subsystem image), that Windows maps as a program image without
running it, and whose machine this PC runs: an ARM64 program only on Windows
on ARM, and an x64 program on Windows 11 on ARM, not Windows 10 on ARM.
noctty checks it again before each start.

Only a link whose text ends in a line and column (`:12`, `:12:5`, `(12)` or
`(12,5)`, each number from 1 to 2147483647) and names an existing file opens
in the editor, and only a file a Ctrl+click would open anyway: on a local
drive, and not a program or a file Windows would run or install. A relative
path resolves against the pane's directory, as for any link, and a file
whose whole name ends like a location (`report(1)`) is still that file, with
no location. It opens at once, as a local file opens without
`editor-command`. If the editor does not start, the banner says the link was
not opened. A link to a folder, a URL, a file link
with no location, and everything else open as before, and without
`editor-command` nothing changes. A bare file name with no folder
(`main.zig:12`) is not a link.

A pane counts as WSL when its command starts `wsl.exe` or WSL's `bash.exe`
launcher (the one in the Windows folder, or the WindowsApps alias), directly
or as `command = wsl.exe ...`; a bare `bash` counts when the first `bash` on
the pane's `PATH` is that launcher. There `/c/...` is a Linux path and is
not opened. Some WSL sessions are not recognized, so a `/c/x` printed in
them opens `C:\x` when that exists: WSL started by another program in the
pane (`cmd /c wsl`, `wsl` typed at a prompt), a distribution's own launcher
such as `ubuntu.exe`, and a session handed to noctty as the default
terminal.

A quick select with nothing to label, or with too many targets to label
without overlap, says so in the banner.

Targets are re-checked against the live screen when you act. If the running
program rewrote a labeled region while the overlay was up, that target is
ignored, so you only act on what was on screen.

`quick-select-patterns` is repeatable and accepts bare regex values or
quoted Zig string literals. An empty value clears configured patterns; when
the configured list is empty, the built-in patterns apply.
`quick-select-alphabet` sets the unique printable ASCII characters used for
labels. It requires at least two characters and treats ASCII letters that
differ only by case as duplicates. Use Zig string literal syntax to preserve
leading or trailing spaces.

`Ctrl+Shift+X` runs `toggle_copy_mode`. Copy mode starts a selection at the
terminal cursor when it is visible, or at the bottom edge of a scrolled
viewport.

| Keys                                   | Action                  |
| -------------------------------------- | ----------------------- |
| `h`/`j`/`k`/`l` or arrow keys          | Move                    |
| `Ctrl+U`/`Ctrl+D` or Page Up/Page Down | Move by a viewport      |
| `g`/`G` or Home/End                    | Jump through scrollback |
| `0`/`$`                                | Jump within a line      |
| `y` or Enter                           | Copy and exit           |
| `q` or Esc                             | Cancel                  |

Other keys are consumed instead of reaching the PTY. Mouse selection and
reporting keep working: a left click replaces the copy-mode selection, and a
program with mouse reporting enabled still receives mouse escape sequences.
Legacy non-OLE file and text drop paths are ignored while copy mode owns
input; OLE drops remain mouse gestures and continue through paste inspection
and confirmation.

The active pane shows a persistent `COPY MODE` banner while copy mode is
active. Other key tables show `KEY TABLE: name`; if a table is nested inside
copy mode, both are shown. A key sequence that waits at least 250 ms shows
`KEY SEQUENCE: waiting for key`. Mode changes and a return to normal input
send a UI Automation notification. The banner follows the active pane and
tab, and clears when that mode ends. It overlays the top-right content area
without changing terminal rows. Error or informational messages take
precedence, and overlays temporarily hide the banner; an update notice
reappears after the mode ends. The mode banner has no dismiss button: exit
the mode using its bindings (the default copy-mode bindings include Esc
and `q`).

These bindings live in the `copy_mode` key table and can be replaced with
normal `keybind = copy_mode/...` entries. `copy_mode` is one mode, not a
re-enterable table: activating it again from a nested table does not stack a
second copy mode, and leaving copy mode unwinds every table pushed on top of
it.

## Mouse input

Right-click follows `right-click-action`. With its default `context-menu`,
mouse-reporting applications receive the click; hold Shift to use the terminal
menu unless the application is configured to capture Shift. `ignore`, `copy`,
`paste`, and `copy-or-paste` perform their configured action without opening a
menu.

Wheel reports use the position carried by the wheel event. The number of
reports per notch retains the Windows scroll-lines setting and the configured
multiplier. If a mouse-reporting TUI scrolls too quickly, try
`mouse-scroll-multiplier = discrete:1`; this also slows normal viewport
scrolling.

## Clipboard and paste

Pasting a clipboard that holds text sends the text, bracketed when the
program turned on bracketed paste (mode 2004), after the usual paste
protection. When the paste prompt asks, its body line says why, such as
"It contains a line break, which can run a command." With
`clipboard-paste-protection` on, text that reads differently from what runs
asks first even when it would be bracketed: a hidden bidirectional-text
control ("Trojan Source": `U+202A`-`U+202E`, `U+2066`-`U+2069`), a C1
control, a Unicode line or paragraph separator, or Unicode tag characters
outside the England, Scotland and Wales flag emoji. Emoji, Arabic, Persian,
Hebrew and Thai text, with
their joiners and directional marks, pastes without asking. The full list is
in the [capability matrix](windows-capability-matrix.md#clipboard-and-drag-drop).
Paste protection covers the pastes noctty makes (the ways listed below,
copied files, drops and quick select). Ctrl+V is not bound, so it reaches the
program: PowerShell's PSReadLine pastes on Ctrl+V by reading the clipboard
itself, and noctty never sees or checks that paste. A program that turned on
Kitty paste events (mode 5522) gets a paste event instead and reads the text
itself, so that paste is not checked either.

Files copied in Explorer (Copy, Ctrl+C) put no text on the clipboard, only
their names. Pasting such a clipboard types the paths of all the copied files,
space-separated and quoted the way a drop quotes them (`"C:\a b\x.txt"
C:\plain\y.txt`); Windows Terminal pastes only the first. The paths go through
the same paste protection as a drop: with `clipboard-paste-protection` on, a
path with shell metacharacters (`&`, `;`, `%VAR%` and so on) or control
characters raises the paste prompt, and the paths are typed only once you
allow it. Text on the clipboard always wins over copied files, a program's
OSC 52 read never returns file names, and a clipboard with neither text nor
files falls through to the empty paste below.

When the target pane runs WSL (launched through `wsl.exe` or WSL's `bash.exe`
launcher; not `ubuntu.exe`, `wsl` typed at a prompt, or an adopted console),
dropped and pasted file paths are translated to POSIX paths using WSL's
default `/mnt` automount root (`'/mnt/c/a b/x.txt'`) and single-quoted
individually without spawning `wslpath`; if `/etc/wsl.conf` sets a custom
automount root, drive paths still use `/mnt`. `\\wsl.localhost\<distro>\...`
and `\\wsl$\<distro>\...` paths become `/...` when the pane's `-d` or
`--distribution` argument names that distribution, while other distributions,
implicit-distribution panes, and other UNC shares stay in Windows form (still
single-quoted). Because detection comes from the pane's launch command, a WSL
pane that later runs `ssh` to another host still translates Windows drive
paths as `/mnt/...`. Panes started from the detected Git Bash profile
translate drive paths to MSYS form (`'/c/a b/x.txt'`) and single-quote each
path the same way. The Git Bash profile can fall back to a `bash.exe` found
only on `PATH` (MSYS2's or Cygwin's); it gets the same `/x/...` form, which
Cygwin (`/cygdrive/x/...`) does not use.

When a paste finds no text and no copied files on the clipboard, such as an
image copied from a screenshot tool, and the program has bracketed paste on in
a writable pane,
noctty sends an empty
bracketed paste, `ESC[200~ESC[201~`, the same twelve bytes Windows Terminal
sends. A program can take that as "the user pasted" and read the clipboard
itself, which is how herdr and opencode attach an image. noctty transfers no
image bytes: the program reads the clipboard through its own means, so it
works only where the program runs on this machine or has its own clipboard
bridge. An empty text on the clipboard counts as no text.

This applies to every way of pasting from the clipboard: `paste_from_clipboard`
(Ctrl+Shift+V, Shift+Insert, the Paste key, the command palette, your own
bindings), the context menu's Paste, `right-click-action = paste` and
`copy-or-paste` with nothing selected, and the middle mouse button. A program
that has mouse reporting on receives the mouse gestures instead, as before.
Drops, automation `send_text`, quick select and typed text never send an
empty paste, and neither does a program's OSC 52 read of an empty clipboard,
which still gets its empty reply.

With bracketed paste off, or in a read-only pane, a clipboard with neither
text nor copied files sends nothing and the paste action counts as not
performed. The default Ctrl+Shift+V binding is `performable`, so on such a
clipboard, in a writable pane with bracketed paste off, it still reaches the
program as a key; a read-only pane discards the key, as it discards all input.
With bracketed paste on, in a writable pane, the key no longer reaches the
program: the empty paste consumes it, as in Windows Terminal. A program that
exits without turning bracketed paste off leaves the shell receiving the empty
paste on such a clipboard.

In a writable pane, a program that turned on Kitty paste events (mode 5522)
gets a paste event instead of any of these pastes, whether bracketed paste is
on or off: see [the Kitty clipboard protocol](#kitty-clipboard-protocol-osc-5522).

A clipboard of copied files is a paste like one of text, so Ctrl+Shift+V is
consumed whether bracketed paste is on or off, and a paste prompt for a flagged
path takes the key too. The files are read on the UI thread with the clipboard
open, as text is, so a source that renders them late (Explorer on a large
folder or a network share) can stall the window for a moment.

### Kitty clipboard protocol (OSC 5522)

noctty serves the read side of the Kitty clipboard protocol (OSC 5522) for
text, and nothing else:

- A program that turns on Kitty paste events (mode 5522) gets a paste event
  instead of the text when you paste. The event lists the clipboard's types:
  `text/plain` when the clipboard holds a text format, even an empty one, and
  none otherwise. It carries a one-time password, and no clipboard data is read
  for it.
- The program's read of text that carries that password, with a `name` of its
  own as the protocol requires, is served with no prompt, once. Under the default
  `clipboard-read = ask`, a read of data without them is answered `ENOSYS`,
  because Win32 has no prompt for it yet; `clipboard-read = allow` serves it. A
  type listing needs no password. `clipboard-read = deny` answers every read
  `EPERM`, listings and password reads included.
- Copied files and image formats are never listed or served, and a read of the
  primary selection is answered `ENOSYS`: Windows has one clipboard.
- Writes are never applied: under `clipboard-write = deny` a write is answered
  `EPERM` as it starts, otherwise a complete, valid write is answered `ENOSYS`,
  and the clipboard is not changed. A write is answered `EFBIG` once its data
  passes the size limit, and `EINVAL` for malformed data (a bad or unpadded
  base64 payload, an alias without a target type), before it gets that far.

### Images and remote agents

A program that reads the clipboard itself reads the clipboard of the machine it
runs on. For an agent CLI running over SSH that is the remote host, which does
not hold this PC's image unless something bridges the two clipboards.

The workaround is to move the file yourself. Save the image to a file on this
PC, copy it to the remote host over the SSH connection you already use (`scp`,
or an SFTP client for the same host), and give the agent the path on the remote
host. For example, from the folder that holds the file:
`scp shot.png host:/home/you/shot.png`. noctty does not copy the file for you.

## Quick terminal and global hotkeys

The quick terminal uses the same `toggle_quick_terminal` action and
`quick-terminal-*` configuration family as Ghostty where the settings map to
Windows. Global keybinds use Win32 `RegisterHotKey` while noctty is running.
Windows or other applications may reserve hotkeys first; check logs when a
global binding does not register.

`quick-terminal-keyboard-interactivity = exclusive` maps to focused input on
Windows. Global keyboard capture is intentionally not implemented.

## Automation

noctty exposes a local automation surface over the same single-instance IPC
pipe that `+new-window` uses. The verbs, JSON schema, exit codes, and policy
are in [automation.md](automation.md).

```powershell
noctty +list-windows
noctty +perform-action new_tab
noctty +perform-action --surface-id=<surface_id> toggle_fullscreen
noctty +new-tab --window-id=<window_id>
noctty +new-split --surface-id=<surface_id> --direction=right
noctty +focus --surface-id=<surface_id>
noctty +send-text --surface-id=<surface_id> -- "hello"
```

### Pipe security

The pipe accepts only processes running as the same user: it is created with
`PIPE_REJECT_REMOTE_CLIENTS`, a protected DACL that grants access to the
owning token's SID alone, and a `NO_WRITE_UP` mandatory-integrity label at the
process's exact integrity level. An elevated instance therefore refuses a
non-elevated client of the same account at `CreateFileW` (`win32=5`); the
client reports "No matching noctty instance is listening" and `+new-window`
starts its own instance instead. An elevated client still reaches the
elevated instance.

Clients authenticate the server too, because the pipe name derives from
`--class` and any local account could create it first. Before writing, a
client reads the owner SID and integrity label from the connected pipe
object; the owner must match the client's SID and the integrity must be at
least the client's, or the client treats it as no reachable instance. Clients
also connect with `SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION`, so a
squatting server could learn who connected but could not use the token.

The elevated endpoint is labelled `NRNW`, so a medium-integrity process
cannot open it even for `GENERIC_READ` and cannot occupy its listening
instance. Non-elevated endpoints keep the write-only-up label, where the
same occupancy behaviour still applies within one integrity level. An
elevated client additionally requires the server to be elevated, owned by the
same token user, and running the same executable image; the image check is
defence in depth, not a boundary, and refuses a forward between two different
noctty installations.

None of this is a privilege boundary. Code already running as your user can
list your windows, perform allowlisted actions, and open new windows. Treat
the channel as you would your own shell.

### Commands

`+list-windows` returns the `noctty.windows.v3` schema: instance, window,
tab, and pane metadata, including nullable pane titles and working
directories. It never includes terminal text, scrollback, selection, clipboard
contents, pending shell input, or pane process IDs.

`+perform-action` takes the same names as `keybind` values. `--surface-id` is
valid only for surface-scoped actions. The running instance refuses actions
that inject terminal input or touch arbitrary files (`text`, `csi`, `esc`,
`paste_from_clipboard`, `write_screen_file`, `end_key_sequence`,
`clear_screen`, `crash`), refuses `undo` and `redo` because they replay a
captured action, and leaves new action variants disabled until reviewed.
`launch_layout:<name>` and `save_layout:<name>` are allowed; saving is the
one action that writes a file, limited to a validated name under
`%LOCALAPPDATA%\noctty\layouts\`, written atomically, replacing an existing
layout without prompting, and only for the focused target.

### Forwarded arguments

`+new-window` forwards command-line arguments to the running instance, which
honors only allowlisted window-scoped presentation settings: window geometry
and decoration (`--window-width`, `--window-height`, `--window-position-*`,
`--window-padding-*`, `--window-decoration`, `--maximize`, `--fullscreen=true`),
`--title`, non-name font settings (`--font-size`, `--font-thicken`), and
colors (`--background`, `--foreground`, `--palette`, `--cursor-color`,
`--background-opacity`). They are set on the new window's first terminal; a
tab or split opened in it later starts from the instance's own configuration.
These settings apply to every window of the instance and are not forwarded:
`--window-theme`, `--window-titlebar-background`,
`--window-titlebar-foreground`, `--split-divider-color`,
`--window-show-tab-bar` and `--window-new-tab-position`, and neither is
`--accent-follow-system`, which no longer has any effect. A second `noctty` and
`noctty +new-window` leave them out (with a warning on standard error, where
there is one) and still open the window.

The new window copies one of the running instance's windows, the way a
`new_window` copies the window it is pressed in: the window that was active
last, never the quick terminal or a window whose last tab was closed and is
kept only for undo (if none of the others has been active yet, as with windows
started minimized, one of them). A window a forward opens becomes the active
one as it is shown, so the next forward usually copies it, with any
decorations or opacity it was given. The new window takes the copied window's
size, one step down and right of it, its maximized or fullscreen state,
always-on-top, its decorations and its background opacity. Forwarded arguments
win over the copy: `--window-width` and `--window-height` give it its own size
(both must be set, by the arguments or the config; from a maximized or
fullscreen window, it is the size the new window returns to),
`--window-decoration` its decorations and `--background-opacity` its opacity.
`--window-position-*` place it as the config's `window-position-*` do, at the
copied size unless a size is forwarded, except that a window opened from a
maximized or fullscreen one returns to that window's normal place. When there
is nothing to copy (no window is open, or only the quick terminal and windows
kept for undo), the arguments apply as they do to a first window.

Anything that runs code (`--command`, `--initial-command`, `-e`, `--input`,
`--env`), loads a file (`--background-image`, `--custom-shader`,
`--bell-audio-path`), changes the configuration source (`--config-file`,
`--config-default-files`, `--theme`), or writes to the terminal (`--keybind`,
`--command-palette-entry`, `--enquiry-response`) is refused, and the whole
request with it. Keys not on the allowlist, including ones added later, are
refused by default.

`--working-directory` accepts `home`, `inherit`, `~/...`, or a drive-letter
absolute path. UNC paths are refused so the running instance never
authenticates to a remote SMB host; this is a syntax check, so a mapped
drive or junction can still resolve off-box.

A normal launch while an instance is running drops any argument the instance
would refuse, logs a warning, and forwards the rest so you still get a
window. The running instance re-checks every argument regardless.

## Crash reports and diagnostics

Crash dumps stay under `%LOCALAPPDATA%\noctty\crash` (under
`%XDG_STATE_HOME%\noctty\crash` when that is set), and noctty never uploads
anything from it. A portable copy writes them to the `crash` folder beside its
`noctty.exe` instead, with that folder's permissions: whoever can read the
portable folder can read its dumps. On Windows the Sentry initialization path
is a no-op. Instead, noctty installs a local unhandled-exception filter that
writes `.dmp` minidumps for process-level crash exceptions. Some hard-abort
paths may still terminate before Windows can produce a dump.

```powershell
noctty +crash-report
noctty +diagnostic-bundle --output=noctty-diagnostics
```

`+crash-report` reads whatever is there. Dumps can contain sensitive memory
from the crashed process; review them before sharing.

To read a dump, use the symbols zip of the same release and architecture
(v1.3.133 and later). Release binaries keep their unwind tables, so a debugger
can walk noctty's stacks without symbols, but only the PDBs turn frames into
function names and source lines. Extract the zip and add its `symbols` folder
to the debugger's symbol path. A debugger accepts a PDB only when its GUID and
age equal the ones recorded in the binary, so a PDB from another build is
rejected rather than misread. With `cdb` or WinDbg, and the dump from the
crash folder above (`noctty-<pid>-<timestamp>.dmp`):

```text
cdb -z <dump>.dmp -y <extracted folder>\symbols -i <folder that holds the release's noctty.exe>
0:000> .reload /f
0:000> ~*k
```

`-i` is the image path: a minidump holds no module images, and the debugger
needs the release's own `noctty.exe` (from the portable ZIP of the same
release and architecture) for its unwind tables. The release workflow checks,
before and after publishing, that every PDB in the zip has the GUID and age of
the matching binary in the portable ZIP.

`+diagnostic-bundle` writes a local-only, inspectable support bundle.
Terminal content, commands, environment, working directories, and config
values are excluded by default. Crash dumps are excluded too unless you pass
the explicit `--include-crash-dumps` flag.

## Troubleshooting

SmartScreen can warn about an unfamiliar download even when Windows
verifies the publisher. Releases through v1.4.102 also use a self-signed
certificate that Windows does not trust by default. Follow the
[verification steps for your version](verify-release.md) before running
the file. Stop if any check fails.

Desktop notifications missing: check Windows notification settings, Focus
Assist, and whether you are running an installed build with Start menu
shortcuts. In-app banners should still appear for important app notices.

Global hotkey fails: another application or Windows itself owns the same
hotkey. Pick a different trigger or close the conflicting app, then reload
config.

A whole family of chords does nothing (for example every Ctrl+Shift letter,
so Ctrl+Shift+C neither copies nor works in another terminal): another
program has probably registered them as system-wide hotkeys. Windows hands a
registered hotkey to the program that registered it before any window sees
the key. Driver control panels (AMD Radeon Software, NVIDIA, Intel), screen
recorders and clipboard tools are common owners. noctty registers a
system-wide hotkey only for `global:` keybinds, so unless you bound one to
that chord, noctty is not the owner.
[Hotkey Detective](https://github.com/ITachiLab/hotkey-detective) is one tool
that can find the owner.

WSL fails to launch: set `command = wsl.exe` explicitly. If it still fails,
verify the distribution starts in a normal PowerShell session first.

### A copy does not reach a Remote Desktop session

noctty writes a copy in one Win32 clipboard transaction, owned by the
pane's window. `Surface.writeClipboardText` in
`src/apprt/win32/terminal_window.zig` writes `CF_UNICODETEXT` for
`copy_to_clipboard:plain` and a program's OSC 52
write. The default copy bindings (including Ctrl+Shift+C) and
`copy-on-select` use the `mixed` format: `Surface.writeClipboardHtml`
writes `HTML Format` and `CF_UNICODETEXT` together. `copy_to_clipboard:html`
also uses that writer. Windows adds `CF_LOCALE`, `CF_TEXT` and
`CF_OEMTEXT`. noctty never writes an OLE data object.

A program can replace that copy with its own clipboard write. Claude Code
on Windows also runs Windows PowerShell 5.1 `Set-Clipboard` about a quarter
second after its OSC 52 write. That second, OLE write happens in several
steps, and RDP clipboard redirection can announce an offer with no text
formats. Windows Terminal users have reported the same failure:
[anthropics/claude-code#101328](https://github.com/anthropics/claude-code/issues/101328)
and [#87480](https://github.com/anthropics/claude-code/issues/87480) describe
the two writes and the RDP observations. Both reports concern copies out
of a session. The same double write is a likely cause when copying into
one, but that direction has not been measured.

To check which write remains, inspect metadata only: list formats with
`EnumClipboardFormats` and the owner with `GetClipboardOwner`, without
reading the contents. `DataObject` plus `Ole Private Data` with no owner
means the last writer was not noctty. A missing owner alone does not
identify the writer.

Hold Shift while dragging so noctty makes the selection, then use noctty's
copy binding (Ctrl+Shift+C by default). `mouse-shift-capture` controls
whether Shift goes to the program; if the program overrides the default,
set `mouse-shift-capture = never` to keep Shift selection in noctty.
`copy-on-select` also works with a Shift selection. A copy binding with no
noctty selection copies nothing, leaving the program's earlier write on
the clipboard.

The clipboard writers were compared in an isolated window station. RDP
itself was not exercised.

### Neovim types base64 after an OSC 52 paste

With `clipboard-read = ask` (the default), choosing Cancel or pressing
Escape in a read prompt sends an empty OSC 52 response for the selection
the program requested. Neovim can finish waiting immediately, but a paste
from that empty response can report an empty register. Configured
`clipboard-read = deny` sends no response. A prompt dismissed because
another overlay replaced it, or because its tab was detached or closed,
also sends no response; the program keeps its own timeout in those cases.

Neovim's OSC 52 clipboard pastes by asking the terminal for the clipboard.
Neovim uses it when `vim.g.clipboard = 'osc52'` is set, and falls back to it
when it finds no other clipboard tool and `'clipboard'` is empty, which is
common over SSH and in WSL. noctty answers with one escape sequence that
carries the clipboard as base64 and ends with `ESC \`. Neovim waits at most
`'ttimeoutlen'` milliseconds for the next piece of an unfinished escape
sequence. If a longer pause falls inside the answer, Neovim gives up and
types what it has so far as keys. The paste fails, the keys run as
Normal-mode commands, and the first one that starts Insert mode types the
rest of the base64 into the buffer.

With `'nottimeout'` or a negative `'ttimeoutlen'`, every OSC 52 paste fails
this way, whatever the connection: Neovim splits the answer at the `ESC` of
its terminator and gives up on the first part at once. Unlike Vim, Neovim's
terminal input does not fall back to `'timeoutlen'` for a negative value; it
waits for the rest of a sequence only while `'ttimeout'` is on and
`'ttimeoutlen'` is 0 or more, and otherwise processes it immediately
(`tk_getkeys` in `src/nvim/tui/input.c`, the same in 0.10 through 0.12).

Otherwise, what runs between noctty and Neovim decides how long the pauses
are. Measured on Windows 11 with Neovim 0.10.4, 0.11.7 and 0.12.5:

- Native Windows Neovim gets the answer from the bundled pseudo console
  without pauses; a console test program received a 266 KB answer in 16 ms.
  A `'ttimeoutlen'` of 0 did not leak.
- Neovim in WSL gets it from `wsl.exe` in pieces of 16 to 32 bytes, mostly
  less than a millisecond apart. A `'ttimeoutlen'` of 1 leaked every time,
  and 2 in one of two runs.
- Neovim over `ssh.exe` (OpenSSH for Windows 9.5) to a host on the same
  machine got the last few bytes 25 to 43 ms after the rest. OpenSSH 9.5 and
  later hold back small writes to hide keystroke timing
  (`ObscureKeystrokeTiming`), and the end of the answer is a small write.
  With nothing typed after the paste, a `'ttimeoutlen'` of 25 or less leaked
  every time, and 30 to 40 in 4 of 7 runs.
- Over SSH to a distant host, the answer can also arrive in bursts about one
  round trip apart. `ssh.exe` sends it as many small packets, and after a
  quiet spell TCP sends only a few packets per round trip until its window
  grows. noctty's clipboard prompt (`clipboard-read = ask`, the default)
  makes that quiet spell: the SSH connection sits idle while the prompt
  waits for you. With the paste typed through `ssh.exe` and Allow clicked 3
  seconds later over an emulated 60 or 100 ms round trip, the default
  `'ttimeoutlen'` of 50 leaked every time (13 of 13, from 1 KB to 200 KB).
  With an emulated round trip of 40 ms or less, none of 6 leaked, and with
  `clipboard-read = allow` or Allow clicked within 300 ms, none of 17 leaked
  at a 60 to 100 ms round trip. (That was measured before the prompt began
  ignoring Allow for its first half second; an answer that quick is no
  longer possible.)

With the default `'ttimeoutlen'` of 50, nothing leaked natively, in WSL, or
over SSH to a host on the same machine, for clipboards from 64 KB to 700 KB.
For an SSH host more than about 50 ms away, set `'ttimeoutlen'` above the
round-trip time; 150 did not leak at 100 ms (0 of 6).
`clipboard-read = allow` also avoided it, but lets any program in any tab
read your clipboard without asking. If you lower `'ttimeoutlen'` below about
45 for a nearby SSH host, `ObscureKeystrokeTiming no` in your SSH
configuration removes the SSH client's pause, at the cost of that
protection.

Short timeouts also break Neovim's startup. With a `'ttimeoutlen'` of 20 or
less over SSH, or 0 in WSL, the replies to Neovim's own startup queries
arrive in pieces too and run as Normal-mode keys. One of them contains `r0`,
which replaces the character under the cursor.

noctty 1.3.130 and earlier could also drop part of a large answer when input
arrived while it was being sent, which caused the same symptom at any
`'ttimeoutlen'` (#261).

Very large pastes into native Windows Neovim fail differently. Neovim reads
console input one key event at a time, and a 700 KB paste was still not
through after the 10 seconds Neovim waits; keys pressed after it reached
Neovim 13 to 14 seconds later. The paste stops with `Timed out waiting for a
clipboard response from the terminal`, and nothing is typed.

### ConPTY source

Releases since 1.3.125 ship Microsoft's ConPTY pair, `conpty.dll` and
`OpenConsole.exe`, beside `noctty.exe`, and `zig build` stages the same pinned
pair in `zig-out\bin`. `noctty +version` reports `ConPTY : bundled (<DLL path>)`,
or `ConPTY : inbox` with the reason, for example
`inbox (conpty.dll is not next to noctty.exe)`. `+diagnostic-bundle` records
the same selection and reason (`"fallback": "NotFound"`). Set
`NOCTTY_CONPTY=inbox` before launch to force the in-box conhost for diagnosis.

When noctty falls back on its own it shows a banner naming the reason, in
every build. One fallback happens only inside a running noctty: if the
bundled pair loads but fails to create a pseudo console, that process moves to
the in-box conhost for every terminal it opens from then on, and its banner
says so, while `+version` and the bundle, which run as separate processes,
still report `bundled`. The shell still
works, but the in-box conhost is a different
terminal path. On the Windows builds measured it re-renders output instead of
forwarding it, answers DA, DSR and DECRQM itself (reporting synchronized
output, mode 2026, as unsupported), never returns the OSC 4/10/11/12 colour
or XTGETTCAP replies, and strips Kitty-graphics APC and Sixel DCS payloads. A
program that asks for the terminal's colours waits for replies that never
come. See the
[query differential](windows-vt-conformance.md#measured-query-ownership-differential)
and the
[transport catalog](windows-vt-conformance.md#conpty-transport-generations-and-mangling-catalog).

### A Kitty image sent by file path is not drawn

A Kitty graphics command can name a file for noctty to read the image from:
`t=f` for a file, or `t=t` for a temporary file that noctty tries to delete
once its path passes the checks below, even if the image then fails to load.
noctty opens that file only by a drive-absolute path on a local drive
(`C:\...` or `C:/...` on a fixed, removable, CD-ROM or RAM disk), follows a
symbolic link or junction on the way only when it leads to a local drive, and
requires the opened file's final path to be on a drive letter
(`terminal/kitty/windows.zig` `checkPath`, then `os/local_path.zig` `open`,
then `checkCanonicalPath`, also in `terminal/kitty/windows.zig`, on the
opened file). It refuses each of these without contacting a share:

- a UNC path, including WSL's `\\wsl.localhost\<distro>\...` and
  `\\wsl$\<distro>\...`, or a device path (`\\?\`, `\\.\`, `\??\`);
- a path that is not drive-absolute: a relative path, or a Linux path that a
  program inside WSL sends (`/tmp/image.png`, and `/mnt/c/Users/me/image.png`
  too), which Windows would read as rooted on noctty's own current drive
  (`\tmp\image.png` for the first);
- a path with a component that names a reserved device (`CON`, `NUL`,
  `COM1`);
- a file on a mapped network drive or a SUBST drive, behind a link to a
  share, or in an alternate data stream (`image.png:stream`).

A cloud placeholder (OneDrive and the like) on a local drive opens as its
provider presents it, which may first download it.

A `t=t` file must also be in noctty's temporary folder (the one
`GetTempPath` gives noctty, normally `%TMP%` or `%TEMP%`), with
`tty-graphics-protocol` in its resolved path; otherwise it is refused and
left in place. Shared memory (`t=s`) is not supported on Windows. A refused
image draws nothing. While Kitty images are enabled (`image-storage-limit` is
not 0), a transmission that carries an image id or number gets an error reply
unless it sets `q=2`, and a query (`a=q`) gets one only with an image id
(`i=`; see the replies item under
[Inline graphics](#inline-graphics-replies-sixel-and-memory)):
`EINVAL: invalid data` for a refused, missing or unreadable file,
`EINVAL: file path too long` for one over 32,767 bytes,
`EINVAL: temporary file not in temp dir` or
`EINVAL: temporary file not named correctly` for a `t=t` file outside those
rules, and `EINVAL: unsupported medium` for `t=s`.

The WSL spellings are refused like any other UNC path. Opening one makes
Windows resolve the name, and can make it connect and authenticate to a
server; output from a program in a pane must not be able to cause that.
WSL's own file provider normally serves `\\wsl.localhost` and `\\wsl$`
locally, but noctty cannot tie an open to that provider beforehand. Windows
picks the provider for a UNC name from its cache or by asking its registered
network providers in order, so if WSL's does not claim the name, another one,
such as SMB, could; the spelling alone does not tell noctty which provider
will answer. The program in the pane also chooses every byte of the path, the
distribution included, and Windows reads a file through `\\wsl$` as that
distribution's default Linux user, who need not be the pane's user.

A program running in WSL can still show images in two ways. Both need what
every Kitty image needs: a ConPTY that passes Kitty commands, and the OpenGL
renderer (see
[GPU floor and OpenGL driver issues](#gpu-floor-and-opengl-driver-issues)).
Use the bundled ConPTY, which passed a measured Kitty command byte for byte;
the tested in-box conhost dropped the whole command, and a command that names
a file travels the same way (see [ConPTY source](#conpty-source)).
That command came from a native console program; neither way was run end to
end through `wsl.exe` for this page. In each, keep the image and display
keys, such as `a=T` to display the image and `f=100` for a PNG, and change
the medium and its payload.

- Send the image bytes inline (`t=d`, the default). If the file command used
  `O` or `S`, send only the bytes they select and drop both keys. For a still
  image, base64-encode the bytes and split the base64 text into chunks of at
  most 4096 bytes, each but the last a multiple of 4 bytes, one Kitty command
  per chunk: the image and display keys on the first only, later chunks with
  only `m` (and `q`), `m=1` on every chunk but the last and `m=0` on the
  last. Finish one image before sending another Kitty command. Resizing the
  pane during a long transfer can break it (see the
  [transport catalog](windows-vt-conformance.md#conpty-transport-generations-and-mangling-catalog)).
- Write the image to a file on a local Windows drive (under `/mnt/c/`, for
  example) and send, base64-encoded as for any file path, the Windows path
  that `wslpath -a -w` prints for it, such as
  `C:\Users\me\Pictures\image.png`. For `t=t`, write it under noctty's
  temporary folder instead (normally
  `/mnt/c/Users/<Windows user>/AppData/Local/Temp/`) with
  `tty-graphics-protocol` in its name.

Either way, noctty takes at most 400 MiB of image data (under that for a file
read to its end without `S`) and at most 10,000 pixels a side, and
`image-storage-limit` bounds what it keeps (see the memory item under
[Inline graphics](#inline-graphics-replies-sixel-and-memory)).

A program that sends only Linux paths shows no images in a WSL pane. If it
has a Windows build that sends drive-absolute paths on a local drive, run
that from a PowerShell or Command Prompt pane instead.

### Inline graphics: replies, Sixel and memory

- **Kitty animations use the same OpenGL path as still images.** Transmit
  the root image with `a=t`, add frames with `a=f`, place it with `a=p` and
  start playback with `a=a,s=3`. Give the root frame a gap with `r=1,z=100`
  on the control command to show it for 100 ms. Without a gap, playback
  skips it. Use `v=1` to loop indefinitely or `v=2` to play once. A program
  can also select a frame with `a=a,c=N`, stop playback with `a=a,s=1` or
  compose a rectangle from one frame into another with `a=c`. Hidden panes
  suspend repainting. Power saver and unfocused frame limits can slow
  playback. The bundled ConPTY carries Kitty commands, while the tested
  in-box conhost strips them.
- **Kitty graphics replies reach the child as input.** A command that carries
  an image id or number (`i=` or `I=`) is answered on the child's input with
  `ESC _ G ... ESC \`, an `OK` or an error, unless `q=1` (suppress success
  replies) or `q=2` (suppress all replies) is set. Successful deletes and
  animation controls (`a=a`) send no reply. A successful `a=f` reply
  includes the assigned frame number (`r=`).
  noctty has no ConPTY-specific suppression. Measured through the bundled
  ConPTY with Win32 input mode on (REPLY-PATH-01 in
  `docs/agents/log/conpty.md`): a console program that reads with
  `ENABLE_VIRTUAL_TERMINAL_INPUT` on, as records or as bytes, gets the reply
  whole; one that reads records with it off (PSReadLine does) gets a single
  Alt+`\` key and nothing of the body. `[Console]::ReadKey` and `cmd` read
  with it off by default and are expected to get the lone `\` the 2026-10-10
  audit saw (not re-measured). Before OpenSSH for Windows 9.8.2, `ssh.exe`
  reads a reply longer than 16 bytes in 16-record parts. That it sends each
  part as its own channel write is inferred, not observed (no channel trace
  was taken): with `ObscureKeystrokeTiming` off, a Windows far end lost
  exactly the first 16 bytes of most such replies, though not all (a 28-byte
  split reply arrived whole), and with the default timing, at most 1 of 5 in
  a run. A tool run
  directly under ConPTY that does not parse APC replies should send `q=2`.
- **Sixel is passed through but not rendered.** The bundled ConPTY delivers a
  Sixel DCS payload byte-for-byte (see the
  [transport catalog](windows-vt-conformance.md#conpty-transport-generations-and-mangling-catalog)),
  but the terminal has no Sixel decoder: `src/terminal/dcs.zig` handles only
  tmux, XTGETTCAP and DECRQSS, and the primary device-attributes reply does not
  advertise Sixel (feature 4). Kitty graphics is the one inline image protocol
  that draws.
- **`image-storage-limit` bounds the terminal's decoded copy only.** The limit
  (320 MB per screen by default; the primary and alternate screens each have
  one) is checked against the image bytes the terminal stores
  (`kitty/graphics_storage.zig`). Each extra animation frame costs the full
  image width × height × 4 bytes, even for a small patch. The root also
  converts to RGBA for composition. The renderer's own copies, pending upload
  data and GPU textures, are not counted against it (`src/renderer` never
  reads it), so the process can hold a multiple of the limit while images are
  on screen. The audit measured about 750 MB of growth from 12 zlib-compressed
  3000x3000 images sent in a 0.56 MB file. Memory fell after `cls`, and
  `image-storage-limit = 0` disables the image protocols.

### GPU floor and OpenGL driver issues

The default OpenGL backend needs OpenGL 4.3 or newer through WGL. Below that
floor, or when WGL fails, noctty switches to the D3D11 beta, which draws text
with feature level 11.0 hardware or WARP, without OpenGL (see
[Starting without OpenGL](#starting-without-opengl)). Custom shaders,
background images and Kitty images still need a working OpenGL 4.3 driver;
without one they are not drawn. The OpenGL floor is a
common issue in RDP sessions that fall
back to software GL (often `GDI Generic` at OpenGL 1.1), VMs without 3D
acceleration or a guest GPU driver, and older integrated GPUs whose driver
stops before 4.3.

If Direct3D 11 cannot start either, noctty stops before showing its window and the startup
dialog lists the required and detected OpenGL versions plus the renderer and
vendor strings the driver reports. The dialog also prints an `Architecture:`
line naming the process and native machine, so a bug report separates a
native ARM64 build from an x64 build running under emulation. Failures later
in OpenGL initialization use the same dialog to name the failed step and any
Win32 or Zig error, and the Direct3D 11 error. To get OpenGL back (for
custom shaders and images, or after that dialog), on x64 try in order:

1. End the Remote Desktop session and launch noctty locally.
2. In a VM, enable 3D acceleration and install the guest graphics driver.
3. Update or reinstall the OEM graphics driver for the active GPU; on an
   AMD+NVIDIA hybrid system, the AMD driver first, then NVIDIA.
4. On a hybrid-GPU system, force `noctty.exe` to the discrete or integrated
   GPU in Windows Graphics settings.
5. If OpenGL 4.3 is not available at all, noctty already draws text with the
   [D3D11 renderer beta](#d3d11-renderer-beta); set `renderer = d3d11` (or
   `renderer = d3d11-warp`) and remove custom shaders and background images
   to start with it and skip the OpenGL attempt. See
   [Starting without OpenGL](#starting-without-opengl).

Steps 3 and 4 do not apply on an ARM64 PC whose GPU vendor ships no desktop
OpenGL driver (any Snapdragon PC), where there is no vendor driver to
reinstall. Use
[Windows on ARM without a vendor OpenGL driver needs the Compatibility Pack](#windows-on-arm-without-a-vendor-opengl-driver-needs-the-compatibility-pack)
instead.

If startup fails with `LoadLibrary failed with error 126` or the startup
dialog reports `Win32 error: 126 (ERROR_MOD_NOT_FOUND)` during OpenGL/WGL
initialization, Windows could not load a graphics-driver DLL or one of its
dependencies. This shows up most often on AMD+NVIDIA hybrid-GPU laptops
while WGL loads the AMD OpenGL ICD from DriverStore; use the driver order in
step 3 before retrying.

#### Windows on ARM without a vendor OpenGL driver needs the Compatibility Pack

Qualcomm Snapdragon PCs ship no desktop OpenGL driver. No Qualcomm
implementation has ever appeared in the Khronos OpenGL conformant-products
register, so a fresh Snapdragon machine has no OpenGL ICD for WGL to load at
all, whatever else its Adreno driver supports. noctty's startup dialog
reports that as `Detected OpenGL version: 1.1`, `Detected renderer: GDI
Generic`, and `Detected vendor: Microsoft Corporation`, alongside
`Architecture: ARM64 process on ARM64 Windows`. Those GL strings are the GDI
software fallback Windows uses when no ICD is present, not a driver that
stopped short of 4.3.

Install the free **OpenCL, OpenGL, and Vulkan Compatibility Pack** from the
Microsoft Store, then restart noctty. (Without the pack, noctty draws text
with the [D3D11 renderer beta](#d3d11-renderer-beta) on its own; see the end
of this section.) The pack installs Microsoft's
GLon12 mapping layer, which implements desktop OpenGL on top of Direct3D 12 and
supplies the ICD that is otherwise missing. Microsoft's own support statement
for the pack promises OpenGL 3.3, below noctty's floor, but a measured report
on an Adreno X1-85 shows it exposing a 4.6 core profile through the D3D12
path, with the capabilities noctty's renderer needs (vertex-stage SSBOs,
`GL_ARB_texture_rectangle`, and `GL_ARB_framebuffer_sRGB`):

```text
GL_VERSION  : 4.6 (Core Profile) Mesa 26.1.3
GL_RENDERER : D3D12 (Qualcomm(R) Adreno(TM) X1-85 GPU)
```

The Mesa version is whatever the installed pack ships; only the `D3D12 (...)`
renderer prefix and a version at or above 4.3 matter.

On a Snapdragon PC, or any ARM64 PC whose GPU vendor ships no desktop
OpenGL driver, the Compatibility Pack is required for noctty's default OpenGL
4.3 backend; an ARM64 PC with its vendor's own OpenGL driver does not need it.
With the pack, OpenGL comes from a Microsoft mapping layer rather than a GPU
vendor's driver, but noctty neither knows nor cares which supplied it.

Without the pack, noctty switches to the D3D11 renderer (beta), which the
ARM64 release build includes, when OpenGL cannot start, and says so in a
banner. To start with it, add `renderer = d3d11`
to the config file (hardware Direct3D 11, then Microsoft's WARP software
renderer) or `renderer = d3d11-warp` (WARP only). The config file is
`%LOCALAPPDATA%\noctty\config.ghostty`, or the `config.ghostty` beside
`noctty.exe` in portable mode. With either setting, and no custom shader or
background image configured, noctty creates no OpenGL context for a new
terminal, so a PC whose only OpenGL is the GDI software implementation can
start (read from `Surface.init` and `renderer/Windows.zig`; the CI smoke on the
ARM64 runner covers the WARP lifecycle, not a Snapdragon GPU). Custom shaders,
background images and Kitty images are not drawn by the beta: noctty tries
OpenGL for them and, if that fails, keeps drawing text with a visible notice.
WARP can use a lot of CPU under heavy output.

See [starting without OpenGL](#starting-without-opengl) for how failed
starts interact with safe mode.

There is no AMD or NVIDIA driver to reinstall on ARM64 and no second GPU to
select in Windows Graphics settings, so noctty's startup dialog leads with
the Compatibility Pack when it detects an ARM64 native machine, and keeps the
Remote Desktop and VM guidance, which applies on any architecture. That dialog
now appears only when Direct3D 11 could not start either; the 1.3.132 dialog
says the build has no software, DirectX, or ANGLE fallback renderer, which is
out of date for builds that include the beta. The dialog and `noctty +version`
both report the architecture: `ARM64` for a native build, or
`x64 (running on ARM64)` if you installed the x64 build by mistake. Prefer the
ARM64 artifacts on a Snapdragon PC.

### Stale installed build

When testing a local build, make sure the `noctty` you invoke is the current
`zig-out\bin` binary rather than an older Scoop shim or a manually added
install directory earlier on `PATH`. A `noctty.com` executable may be
selected before `noctty.exe` for CLI invocations, because `.com` ranks
before `.exe` in `PATHEXT`. `noctty.com` is the console launcher and the
recommended way to run CLI actions. `noctty.exe +<action>` also works: the
Windows-subsystem binary attaches to the console it was launched from before
running the action, and leaves redirected output alone.
