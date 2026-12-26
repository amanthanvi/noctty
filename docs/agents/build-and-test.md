# Building and testing: the full commands and their traps

[AGENTS.md](../../AGENTS.md) holds the short form of these commands. This file
holds the details: read it when a build or test run behaves unexpectedly, when
you use `-Dtest-filter` or `-Dtest-shards`, or when you touch libghostty-vt.
Citations such as `test-harnesses.md: 2026-11-11 TEST-SHARDS-01` name an entry
in [log/](log/README.md).

## Commands

- **Build:** `zig build` (also stages the pinned `conpty.dll` and
  `OpenConsole.exe` beside the exe; staging traps: the 2026-10-10 bundled
  ConPTY entry in `log/conpty.md`)
- **Test (Zig):** `zig build test -Demit-test-exe=true --summary all --test-timeout 120s`
  (full suite, several thousand tests, several minutes). This is the only invocation that
  is trustworthy on its own, and `--summary all` is part of it: the count is
  the evidence. `--test-timeout 120s` has Zig 0.17.1's build runner report a
  test still running after two minutes as timed out instead of waiting on it.
  CI passes a timeout on every `zig build test` step: 240 s on its full-suite
  runs, where three Debug tests take 45-60 s on Zig 0.17.1 (test-harnesses.md:
  2026-11-27 ZIG017-DEBUG-TEST-TIME-01).
  - `-Dtest-shards=4` runs it as four concurrent processes with the same
    count, about a third of the time (test-harnesses.md: 2026-11-11
    TEST-SHARDS-01).
  - On Zig 0.17.1, `-Dtest-optimize` selects the test executable's mode
    independently of `-Doptimize`. It takes `debug` (the default), `safe`,
    `fast` or `small`. Use `-Dtest-optimize=safe` for a ReleaseSafe build and
    check the summary's `compile test ghostty-test safe` line (build-release-ci.md:
    2026-11-18 TEST-OPTIMIZE-01 and 2026-11-27 ZIG017-AARCH64-THUNKS-01).
  - Bare `zig build test` errors in this fork.
  - `-Dtest-filter=<token>` (one token: quote it or use a no-space
    substring, or `zig build` reads the rest as step names) runs the tests
    whose fully qualified name (file path, `.test.`, test name) contains the
    token, for quick iteration; it is not evidence on its own. Read the
    count: the `N/M tests passed` line counts the matching tests plus about
    90 unnamed `test { ... }` blocks that no filter excludes (87 at 1B.6),
    so a token that matches nothing still reports about 90 passes, not
    zero. Use `ConPTY` to
    reach the probe tests in `src/pty_transport_probe.zig`. A filtered build
    compiles the whole tree, about a minute.
    `Build Summary: 41/41 steps succeeded` counts build steps, not tests.
    Filter traps: the 2026-10-06
    entry in `log/test-harnesses.md`.
- **Formatting (Zig):** `zig fmt .`
- **Formatting (other):** `prettier -w .`
- Run `zig build*` through `scripts/dev-windows.cmd` (or an equivalent
  VS-dev + Zig shell at the Zig version AGENTS.md names); the ambient shell can miss the native toolchain
  and fail with misleading dependency errors. A build root on another drive
  than the effective Zig global cache (a review clone under `H:\scratch`
  with the default `%LOCALAPPDATA%\zig`) asserts in the build runner: set
  `ZIG_GLOBAL_CACHE_DIR` on the build root's drive first (build-release-ci.md:
  2026-11-13 BUILD-CROSS-DRIVE-CACHE). A direct `zig test <file>`
  misses the build graph's generated modules (`build_options` and others).
  For code that needs those modules, use the full-suite command above or
  `zig build test -Dtest-filter=<token>` for iteration. Pure helpers may use
  a temporary package-root harness. (test-harnesses.md: 2026-04-18
  `scripts/dev-windows.cmd` and raw `zig test`; 2026-05-01 direct
  `zig test src/apprt.zig`.)

## Watching app edits

In the Windows dev shell, run `zig build check-app --watch --summary new`
to check edits to the app with the compiler kept alive. Wait for a new
`Build Summary` after each save. On one Windows PC the first check took
65 seconds. Ordinary changes to the host and terminal then took under a
second. Regenerating help took several seconds. Running the step without
`--watch` pays the startup cost on each invocation.

**Stop with Ctrl+C and restart** after changing the build files, options,
or anything that changes the generated help. This includes fields and doc
comments in `Config.zig`, keybinding actions in `Binding.zig` and CLI actions
or their help text. The compiler can keep the old generated file and give
a stale result. Editing `build.zig` can stop updates without ending the
process. Restart if no new summary appears.

Allow about 2.5 GiB of memory while editing and more at startup. Run one
watcher per checkout. A second can wait silently, and ending just the
parent process can leave the compiler running.

This step checks code reachable from the Windows app with the selected
build options. It does not link the app, check unused functions or test
blocks, or cover the launcher and libghostty-vt. Use the regular build
and test commands above for validation.

## libghostty-vt

- Build: `zig build -Demit-lib-vt`
- Build WASM: `zig build -Demit-lib-vt -Dtarget=wasm32-freestanding -Doptimize=ReleaseSmall`
- Test: `zig build test-lib-vt -Demit-lib-vt=true --summary all` (CI's
  `windows-lib-vt` job; the step errors without `-Demit-lib-vt=true` in
  this fork). It is the only step that runs the C API tests in
  `src/terminal/c/`, so a change in a libghostty-vt file runs it as well
  as the full suite above. `-Dtest-filter=<token>` works here as above,
  for iteration only.
- All C enums in `include/ghostty/vt/` must have a `_MAX_VALUE = GHOSTTY_ENUM_MAX_VALUE`
  sentinel as the last entry to force int enum sizing (pre-C23 portability).
