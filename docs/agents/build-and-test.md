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
  (full suite, several thousand tests; it can take tens of minutes, and
  `-Dtest-shards=4` below shortens it). This is the only invocation that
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
- **Formatting:** `zig fmt <files you changed>`, with Zig 0.17.1. CI checks
  `build.zig`, `src` and `pkg` with `scripts/check-zig-format.ps1`; run it
  through `scripts/dev-windows.cmd`, because an older `zig` on `PATH` reports
  files that are correct. `zig fmt .` also rewrites the generated
  `src/build/uucode_tables.zig`, `ci/astdump.zig` and every package unpacked
  under a `zig-pkg/`. Other files are not checked, and `prettier -w .` would
  rewrite about 90 tracked ones.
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

## Reading a failed test run

- Search for `error: '`. Each test that failed, leaked, crashed, timed out or
  logged an error has one line that starts `error: '<test name>'`. The text
  below it is everything the process printed since the previous one, mostly
  other tests' warnings; the test's own output, if it printed any, is at the
  end.
- `failed command:` is not a failure: it follows every shard that printed
  anything. The `run test ghostty-test K/4` lines at the end of the log count
  the failures (`1 fail`, `1 error logs`).
- The error a test returned is not printed, and a ReleaseSafe run (CI's ARM64
  job) prints no trace either. To see it, or to repeat a failure that depends
  on test order, run that shard's executable with the `--shard` and `--seed`
  of its `failed command:` line. It prints `FAIL (<error>)` after the test's
  name (test-harnesses.md: 2026-10-31, a failing test's error name):

  ```
  zig build -Demit-test-exe=true -Demit-exe=false <the failed step's other -D options>
  zig-out\bin\ghostty-test.exe --shard=K/4 --seed=0x... 2> shard.log
  ```

  Keep those options (CI's suite passes `-Dcustom-shaders=true`): a shard is
  every fourth test in the executable, so a different set of tests can put the
  failing one in another shard.

- Read a CI job's log with
  `gh run view --job <job id> --attempt <n> --log-failed --repo amanthanvi/noctty`.
  Without `--attempt`, gh 2.106.0 ignores which attempt the job ID belongs to
  and prints the newest one, so after a passing rerun the failure is not in it.
- For a failed "Flagship verification contract checks" step, see
  [test/windows/flagship/README.md](../../test/windows/flagship/README.md).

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
