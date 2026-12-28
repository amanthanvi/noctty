# Upstream drift analysis — October 2026

- **Analysis date:** 2026-10-30
- **Fork:** `amanthanvi/noctty`
- **Issue:** #141, C33 — upstream merge cadence and published merge policy
- **Scope:** the 2026-10 merge window for Ghostty v1.4.0: drift analysis,
  security review, ten subsystem sync PRs, and the deferred list

This is the part later work still needs. The rest of the report is at tag
`v1.4.102` (`git show v1.4.102:plans/upstream-drift-2026-10.md`), including the
sections named below that are not in this file. The v1.4.0 merge has since
settled its deferred list: [`1b/drift-report.md`](1b/drift-report.md) has what
is still open.

## Conclusion

Ghostty v1.4.0 (tag `v1.4.0` = `83fb95624b04`, 2026-10-27) is the first tagged
upstream release past the fork's base. The base does not move:
`ba398dfff3e3` (2026-04-05). v1.4.0's `build.zig.zon` declares
`minimum_zig_version = "0.17.0"`, and the fork is pinned to Zig 0.15.2, so the
tag can be neither merged nor rebased onto. This window is cherry-picks and
hand ports only. At `main` `11895f36e` the fork is **602 commits ahead and
2,734 behind** v1.4.0, on a **273-file live conflict surface** (192 in the
2026-09 window).

The window shipped as ten sync PRs, one per subsystem: tmux (#619), Kitty
graphics (#624), shell integration (#616), links (#625), terminal core
(#623), VT (#621), search and selection (#622), input (#618), misc (#620) and
render (#617). Each passes the full suite with zero failures on its own head.
All ten merged together on the local integration branch `w14/integration`
pass with **6132 passed, 74 skipped, 0 failed**, run before the links
round-2 fix joined that branch; #625's own run covers that fix (see
"Validation gates").

Fourteen advisories were reviewed: the 13 published with 1.4.0 and
GHSA-4jxv-xgrp-5m3r from March. Six reached fork code: the Kitty graphics
advisory (three of its five sub-issues), both tmux advisories, the OSC 7
directory-name injection, the `Capacity.adjust` row overflow and, by analog,
the 1-row line-limit use-after-free (the same cursor-page prune, reached
through tmux control mode and `cursorScrollAbove`). The two link advisories
are macOS flaws, but their Windows analog (an 8.3 alias of a dot-named file
passing the Win32 link gate) was likely reachable. This window fixes all of
them. Three were already fixed before the window (4jxv by upstream's fix at
the base, 4hwh by #163, w9q4 by #314), and three do not apply to a Windows
build. Details are under "Security review".

**Certified:** the renderer and input picks passed the interactive Windows 11
runs the policy names (the composite, the key-input harness and the
IME-candidate harness) on a visible desktop, on the local integration branch
(see "Interactive certification"): the Kitty renderer hunks of
`52190a5d8da4` and `c5a3c7e2e5b4` (#624), the `render.zig` picks
`4af7e19c7165` and `c9ad708ef77a` (#622), the key-encoding picks #12226,
#14508, #14144 and #14145 with their `windows_legacy` adaptations (#618), and
the preedit pick `5beb94c1620e` (#617). Two keypad fixes went into #618 after
those runs, after review; their re-run on `main` is pending (see "Merge
record").

## Maintainer decisions

- **tmux control mode in the Win32 build: kept.** `tmux_control_mode` is
  compiled in and entered from program output, but no Win32 UI reads the
  viewer. The maintainer kept it, for a future tmux UI. In
  answer to spoofed output it writes fixed tmux commands (`list-windows`,
  `capture-pane` and others) to the child's stdin, and one crash it can reach
  stays open as upstream has it: a forged history reply trips
  `receivedPaneHistory`'s `runtime_safety` assert (measured in Debug;
  compiled out of ReleaseFast). Dropping the feature from the app build
  would remove all of it.
- **A per-pane cell cap for tmux: taken in #627.** A 65535x65535 pane
  passed upstream's checks and allocated about 34.4 GB up front (measured
  with production page sizes). #627 rejects a pane over tmux's own
  `WINDOW_MAXIMUM`, 10000 x 10000 cells, which goes beyond upstream. Within
  the cap a pane can still allocate about 1.0 to 1.7 GB up front, and a
  session can hold many such panes; a per-session limit is not taken.
- **Custom-scheme link policy: confirm.** Allowed schemes other than
  http, https and mailto (`ssh:`, `git:`, `tel:`, `magnet:`, `ipfs:`,
  `ipns:`, `gemini:`, `gopher:`, `news:`, `ftp:`) opened with one Ctrl+click
  when the window closed. The maintainer chose upstream's macOS policy: show
  the target and its handler, and open only after a confirm. It is
  implemented in its own PR after this window.
- **Git for Windows' `git-prompt.sh` title.** noctty's Git Bash injection
  sources `/etc/bash.bashrc`, which loads Git's prompt, whose title expands
  `$PWD` raw; a probe sent a complete OSC 52 through it. #616 closes only
  noctty's own emitter. Filtering or replacing that title means editing a
  user's `PS1`.

Smaller choices left to the maintainer: whether `link-osc8 = false` should also
drop OSC 8 anchors from HTML copies (#625 documents the exception), and the
four no-effect config keys that #620 adds to the All settings page.

## Deliberate exclusions and residual risk

- No merge commit, no rebase of fork history, and no write to the `upstream`
  remote, whose push URL stays `DISABLED`. The base cannot move until the
  fork reaches Zig 0.17; `upstreamBaseVersion` stays `1.3.2`.
- The interactive certification ran on the local integration branch, not on
  `main`; it carries over only as far as the tree comparison under "Merge
  record" shows the same `src`.
- Some fixes rest on code reading, not a test: `Surface.init`'s config
  ownership and the `Windows.init` contract (#620), and every ReleaseFast
  consequence marked "inferred" above. Every fail-first result comes from a
  Debug test build.
- Picks that change what users see: ED 2 at a mid-screen prompt now scrolls
  into scrollback; DECSTR resets palette, margins and modes when a program
  sends `CSI ! p`; Kitty `d=A` and ED 2 keep scrollback images, auto ids start
  at 1, and `q>2`, `C=2`, `U=2` and `f=0` are accepted; unquoted `\xNN`
  config escapes are bytes; Back and Forward reach console-record programs as
  nothing (ConPTY 1.24 drops buttons 8 and 9); link targets with a raw space
  or quote are refused; Nushell older than 0.108 no longer loads the
  integration.
- Conformance replies (DECRQM's ANSI form, DECXCPR, CSI 19 t) reach a Windows
  program only where the bundled ConPTY forwards the query; in-box conhost
  answers some itself. Not measured through a live pseudo console.
- Upstream's page-map rewrite (#13294) changes every page's layout, and the
  search slice allocates a node-to-serial map on each 24 ms refresh of a
  complete search. Both rest on the full suite; neither was benchmarked on
  Windows.
- Rows shifted in place (other than a split's source) keep their page serial
  until the deferred renewals land, so a stale trailing search chunk can
  highlight shifted text until the search resets.
- Kitty `t=f`/`t=t` still contacts a share before refusing it, as upstream
  does; the deferred `OBJ_DONT_REPARSE` open would stop that.
- Since the window, the path-policy series closes that on Windows and
  diverges from upstream there: `readFile` opens through
  `os/local_path.zig` `open`, which refuses a share behind a link or a
  mapped drive before any SMB contact, and refuses a path that is not
  drive-absolute (relative, rooted or drive-relative), which upstream
  resolves against the process's current directory. The same open also
  refuses an alternate data stream (`C:\x\img.data:s`), a drive whose
  DOS name is not a direct volume device (a SUBST drive), and, behind a
  link, a name with a reparse tag that is no link and no cloud
  placeholder (WOF, dedup); upstream's open loads all three. The
  maintainer approved these three as fail-closed on 2026-10-30, matching
  the link opener's measured SUBST refusal (the 2026-10-30 PATH-POLICY
  part 5 entry in docs/agents/log/terminal-core.md). The next window's
  report should carry this divergence.
- Of the maintainer decisions above, Git's prompt title stays an open risk,
  and the custom-scheme confirm is open until its PR lands.

## Follow-ups from review

Review bots (CodeRabbit, Greptile, Sourcery) and the sol-loop reviewer raised
these points. Each was checked against the code and declined in its PR with a
written reason, mostly because the fork's code is identical to upstream
v1.4.0's. They are recorded here so the next window, or an upstream report,
can pick them up.

| Area     | Point                                                                                                                                                                                                                | Raised on | Why not here                                                              |
| -------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------- | ------------------------------------------------------------------------- |
| Config   | `RepeatableCommand.formatEntry` writes an empty value for a cleared `command-palette-entry`, which now restores the defaults on reload; emit `clear` first                                                           | #620      | Upstream-identical; changes `+show-config` output for every config        |
| PageList | `cloneRowGrowCapacity` grows capacity mid-shift and `increaseCapacity`'s deferred `assertIntegrity` can fire (Debug only, pinned viewport)                                                                           | #623      | Upstream-identical; needs its own reproducing test                        |
| Screen   | Selection endpoints that `eraseHistory` marks garbage are neither dropped nor clamped                                                                                                                                | #623      | Upstream behaviour; the pins stay in live pages                           |
| CircBuf  | `empty()` is false for a buffer resized to zero                                                                                                                                                                      | #623      | Upstream-identical; no production caller resizes to zero                  |
| Bench    | `HyperlinkMap` benchmark: `--entries` 16 or 32 cannot hold one link, and 32768 overflows a u16 cast                                                                                                                  | #623      | Benchmark-only, upstream-identical                                        |
| OSC 133  | `click_events=2` should use a secondary prompt (`k=s`) at or above the click as the relative-row origin, as Kitty does                                                                                               | #621      | Upstream-identical; changes reported rows                                 |
| Parser   | `Action.format` at depth 1 hides CSI params and intermediates in the unimplemented-action log                                                                                                                        | #621      | Upstream's deliberate binary-size trade-off (#13715)                      |
| Tests    | `stream: invalid CSI t` still sends `19t`, which #14633 made valid                                                                                                                                                   | #621      | Upstream-identical test                                                   |
| Kitty    | POSIX `allocTmpDir` trims `TMPDIR=/` to an empty path                                                                                                                                                                | #624      | Never compiled into the Windows app; Windows' `C:\` case is fixed in #624 |
| Input    | A palette action holding a NUL collapses to the same C-string MRU key as its prefix                                                                                                                                  | #618      | Upstream contract; user-config input only                                 |
| Input    | DECBKM has no Alt+Backspace alternative in the function-key table                                                                                                                                                    | #618      | Upstream table; a protocol choice for upstream                            |
| Input    | Ctrl+numpad digit with text goes through `ctrlSeq` on the ConPTY path and sends a C0 byte                                                                                                                            | #618      | Unchanged from before the window; needs a live conhost comparison         |
| Links    | `local_target.entryName` needs `FILE_LIST_DIRECTORY`, so a document in a folder that denies listing is refused; find a stored-name query that needs neither listing nor symlink resolution (`FILE_NAME_INFORMATION`) | #625      | Fail-closed by design; a typed-name fallback reopens `setshortname`       |
| Shell    | Nushell's `@complete external` sets a 0.108 floor                                                                                                                                                                    | #616      | Upstream v1.4.0 ships the same floor; documented                          |
| Palette  | `appendInstalledThemesToPalette` silently drops themes past the 768-slot catalog; raise it before the bundled-theme refresh                                                                                          | #620      | Found while deferring the theme refresh                                   |
