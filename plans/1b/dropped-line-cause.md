# 1B.8 part 3: the dropped-line review and the reverse pass, counts against the band, cause statement, search coverage

Read at the 1B.8 pin `bdaab78df` (Q-1B8-3). The rows are in `plans/1b/dropped-delta.tsv` (kinds upstream-dropped,
upstream-deletion-reverse and platform-parallel), the commits in `plans/1b/dropped-commits.tsv`.

## 1. Counts against the band

The band (PLAN.md:1103) comes from §2.2.7's scale table (PLAN.md:436-446). That table was measured on trials re-made at
`263eacfa0`. Its 1B row is a direct-merge proxy, "Default sides (hybrid)" to "All fork side (upper bound)".

| Set | Band | Measured at the pin | Against the band |
|---|---|---|---|
| Dropped-line commits | 212-322 | 167 in the pass (`passes/drop-commits.tsv`, code lines only). The ledger's `upstream-dropped` rows cover 189: 22 more commits whose dropped lines are only in non-code files (list below) | 45 below the low end (-21%); 189 is still 23 below |
| Reverse pass | "10-12 more", i.e. deleting commits not already in the dropped set (PLAN.md:445-446: 10 of 102 in all, default sides; 12 of 137, all fork side) | 42 in all, 5 not in the dropped set (`passes/kept.txt`) | Below on both measures: 5 against 10-12, 42 against 102-137 |
| Platform-parallel | 125-128 | 152 (`passes/drop-platform.tsv`) | 24-27 above |

On the plan's own measure, the reverse set is below its band. The "excess" in lead-rulings-1b4.md:154-161 compares the
42 in all with a "more" figure. For the platform set the band is the trial's count of commits "not in the sets above".

The 22 non-code dropped commits are 0fca3d34a, 16074385f, 1a174c063, 2485de98f, 30e5eabe9, 3110fb358, 48a9e29f7,
4b586231a, 501e7b5c1, 59e565ea0, 659ca22c0, 6ce1e6058, 74e0bfdf2, 7a171895d, 84c100fe1, 87f69a12e, 88b4cd047, 8b8aa5d88,
8b9433839, ab773665b, f58891279 and fab348fd4. Their files are CODEOWNERS, HACKING.md, flake.*, build.zig.zon.*,
.gitignore, passthrough.glsl and shell-integration docs. 7a171895d is also a platform-parallel commit; the ledger lists
it under both kinds.

## 2. Cause statement (from `plans/1b/resolution-ledger.tsv` and its upstream-side hunks)

**Sides.** The ledger has 1,125 rows: 447 upstream, 396 fork, 255 hand, 21 both and 6 neither. That is 1,029 conflict
hunks plus 96 `clean:*` rows, 80 of them hand. The upstream-side text left out by those choices is 8,509 upstream lines
in fork-side rows and 4,110 in hand rows (the `upstream_lines` column; `work/causestats.txt`).

**Dropped set.** It is the upstream side of fork-side and hand hunks, resolved by policy:
- class 1 fork seams (Surface, App, termio, the renderer lifecycle, QA-1);
- class 7 build files;
- the must-keep-fork paths (flake.*, CODEOWNERS, HACKING.md, build.zig.zon.*);
- S8's whole-file fork side of +ssh;
- the 0.16 port's Io-threading lines at fork-side sites.

173 of the 189 commits are cited in the `upstream_commits` of at least one row: 72 by fork-side rows only, the rest by
mixed sides. The other 16 are dropped through clean merges or `+N` overflow lists.

Of the 1,596 rows:
- 1,182 adapted, 198 keep and 3 n/a;
- 55 later: 29 G3-4a, 4 G3-5 and 22 Phase 3 (PLAN §9.10 row 34);
- 158 fix, every one under a restore the lead already ruled: A-6 144, A-4 8, A-2 3, A-3 1, A-5 1 and A-7 1.

This review found no new restore.

**Why it is below the band.** This is inference; I did not re-run the trial. The proxy's default-sides figure assumes
the class default for every hunk. 1B.1 instead took upstream in 447 hunks, including 81 hunks whose class default was
"fork (policy seam)". It also hand-resolved 255, porting upstream lines into fork sides, and 1B.3-1B.7 ported more
(`plans/1b/catch-up-ledger.tsv`). The proxy also ran on a different base: pre-stone trials at `263eacfa0`, not the cut
`e95d0bff3`.

**Reverse 42.** Every kept line is text that upstream deleted and that the tip still has at a fork-side site (351 rows:
303 adapted, 2 keep, 46 fix):
- 0.15-era forms the fork's wrappers still use: StateMutex's no-Io unlock, which is 39 rows of 48d85eaeb matched by
  occurrence count, and much of e8525c0fd's 73;
- the fork's WGL renderer lifecycle (2f0b65346's 68 rows, c4e16970a, a177ba90a, ffaaf5d7a, aee7bf347's Pacer timers);
- the fork's hostname validator (e663d5405);
- the +ssh files, which are S8's fork side: 45 rows, restored by A-6;
- OpenGL.zig:217's 0.15 callconv field, restore A-7.

The 5 commits outside the dropped set are text matches on fork-only lines (0fb6d2940, 0ce9054bf, efa3c66ed, 5b2d3b7df,
f9ab34f10). The pass flags 17 commits as duplicated blocks. By my reading (each commit's reason in `plans/1b/dropped-commits.tsv`), only
9313d580c holds two real forms (the fork's scrollClear
fix beside upstream's cursorReload fix); I infer it is benign, and upstream's regression test is in the tip. The other
16 are old and new spellings, or text the fork's code shares with upstream.

**Platform 152.** 144 of the 152 are cited by no ledger row: their lines are in the removed runtimes, deleted whole as
must-be-empty paths. This matches the lead's inferred cause, that every delete/modify conflict resolved as a delete. The
excess over 125-128 is my inference: 21 platform commits also touch core or shared files whose lines the tip kept
(`work/platscan.txt`). A commit whose core lines are all kept leaves the dropped set and counts here, so the low
dropped count and the high platform count are partly the same effect.

**D10.** D10 (1b/carry-over.txt:62) has 169 post-stone commits. 33 are in the dropped set (13 fix, 12 keep, 7 adapted,
1 later: G3-5), 15 in the reverse set (10 fix, 4 adapted, 1 keep) and 1 in the platform set. D10's "no fork-side hunk
dropped them" does not hold for those 13 dropped commits and 10 reverse commits. Each of them carries only A-6, A-4 or
A-7 rows (`plans/1b/dropped-commits.tsv`).

## 3. QR-71 (b): the class, the search, its coverage

**A class the tool misses systematically: yes.** The dropped-line tool follows upstream's lines: v1.4.0 lines missing
from the tip, by occurrence count. The reverse pass follows lines upstream deleted. Neither follows a line only the fork
wrote. So when a test both sides have resolves to upstream's body, a fork-only assertion disappears without any tracked
line going missing. The same holds for any shared function body resolved to upstream's side.
- That is how graphics_storage.zig lost its ten checks (QR-71 (a), restored in 1B.7), and why the sweep, not the tool,
  found them.
- At the pin, the 71 rows outside `kitty/graphics_*` show no loss (`plans/1b/dropped-tests-qr71b.tsv`):
  - 40 n/a: upstream-authored lines that upstream rewrote by v1.4.0;
  - 31 keep: fork assertions present in their 0.17/1.4 form (16 fork-only rows, 15 mixed);
  - every tip body has every expect line of v1.4.0's same-named body.

My authorship split (40/16/15) differs from R1B's 36/16/19 because I leave out the lines the sweep's 400-character cut
truncated (`?` in `work/qr71.txt`).

**The search that found them.** e6T's sweep (`scratch/e6T/sweep.py`; test-harnesses.md:2026-11-27
SHARED-TEST-BODY-01). It compares, by test name, the cut `e95d0bff3`, v1.4.0 and branch `8ee181cd1`, and lists the
fork-body expect lines that the branch body lacks, after e6T's normalization.

**Did it cover every conflicted file? No.** It searched 139 of the resolution ledger's 188 files. It skipped 49
(`plans/1b/dropped-sweep-coverage.tsv`):

| Reason the sweep skipped a file (a file can have several) | Files |
|---|---|
| not `.zig` | 25 |
| outside `src/` | 31 |
| absent at v1.4.0 | 10 |
| absent at the cut | 2 |
| absent on 8ee181cd1 | 3 |
| 8ee181cd1 equal to the cut | 7 |

**The same search over those 49 at the pin** (e6T's `tests()`, `norm()` and expect rule, copied unchanged; nothing
wider) gave **0 rows** (header only). Of the 49:
- 28 searched: 6 have cut tests (pkg/wuffs deflate.zig 3 and zlib.zig 7; src/cli diagnostic_bundle 6, perform_action
  6, send_text 1; src/os/env.zig 4), and none is shared by name with v1.4.0;
- 18 equal the cut at the pin, so their fork side is whole;
- 3 are absent at the pin.

- Script: `scratch/e8D/tools/sweep_rest.py`
- Command: `python -I scratch/e8D/tools/sweep_rest.py scratch/pin scratch/pin/plans/1b/resolution-ledger.tsv scratch/e8D/sweep-coverage.tsv scratch/e8D/sweep-rest-rows.tsv`

**Limits of the same search:**
- It matches tests by name only, so renamed or moved tests are never compared (zlib.zig's 7 fork tests share no name
  with upstream's).
- It reads only `expect` lines and only Zig `test "..."` blocks, so PowerShell harnesses are outside it.
- I did not re-run it over e6T's 139 files at the pin, because that would be wider than the condition asks. I re-checked
  only e6T's 71 rows there.

## 4. The lead's rulings on part 3 (2026-11-29)

- Qe8D-1: the dropped set is the ledger's 189 commits (the pass's 167 plus 22 whose dropped lines are only in non-code
  files), all dispositioned.
- Qe8D-2: PLAN §9.10 row 34 (Win32 move-tab-to-new-window) is done-verify (#690); the lead records the PLAN-delta
  correction.
- Qe8D-3: both reverse-pass numbers are recorded: 5 outside the dropped set against the band's 10-12, and 42 in all.
- Qe8D-4: three cleanups outside 1B.8's restores go to the §7.6 audit: DistResource.exists keeps 0.15's access with no
  caller; SharedDeps' zig_js lazyDependency is undeclared in the fork's manifest (it predates the merge); the macOS
  display-link text is comptime-dead in generic.zig.
- D10: its "no fork-side hunk dropped them" is false for the 13 dropped and 10 reverse commits named in section 2. Each
  carries only A-4, A-6 or A-7 rows, and all three restores landed in 1B.8: A-4 `bac839756`, A-6
  `3ca75a187..4a612ee7e` (with `27017a399`), A-7 `54a2b73f1`.
- At the code head `707db3620` the ledger's upstream-dropped rows are 1,467 (from 1,596) and the reverse rows 307 (from
  351): the restores brought those upstream lines back.
