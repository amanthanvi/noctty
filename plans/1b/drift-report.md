# 1B drift report: Ghostty v1.4.0 → `main`

- **Report date:** 2026-12-25
- **Tree checked:** `main` at `1f9dd7642`. Every "open" and "closed" below was read in that tree; nothing was built
  or run for this report.
- **Sources:** the 1A and 1B ledgers and the 2026-08, 2026-09 and 2026-10 drift reports. The files under `plans/` that
  a row names and the tree no longer has are at tag `v1.4.102`: `git show v1.4.102:<path>`. So is the October report's
  deferred table, which the shorter copy here leaves out.

## Identity

| Item                         | Value                                                                                                   |
| ---------------------------- | ------------------------------------------------------------------------------------------------------- |
| Upstream base                | tag `v1.4.0`, `83fb95624b0439ee660c2679b43b38c8b63769cd` (2026-10-27)                                   |
| `main` before the landing    | `fde39050e561f67192c531745f003cd32db5e42d`                                                              |
| Gated tip                    | `0edc84a0ccca5f7d4676b0db6558109853217d7b`                                                              |
| Landing merge (`main` after) | `d6da0a5b5` (2026-12-12), a merge commit of #766: first parent `fde39050e`, second parent the gated tip |
| Tree                         | `0eb37557a3f52405f8d3723e29b7b8680e74effa`, equal to the gated tip's tree                               |
| Classified tip               | `5e59dfb11`                                                                                             |
| First release on the base    | `v1.4.100`, at `6e2442927` (2026-12-12)                                                                 |
| Previous base                | the stepping stone `74d0c72fd` ([`../stone-1a/drift-report.md`](../stone-1a/drift-report.md))           |

The gate evidence for the landing is in #766. Five more pull requests, #788 to #792, landed before `v1.4.100`.
Run `git diff --stat d6da0a5b5 6e2442927` to see the 15 files they changed. In the application, #788 corrected
how Settings matches `scrollback-limit` and `background-blur-radius` and handles the config line length limit
(`src/apprt/win32.zig`, `src/apprt/win32_settings_reference.zig` and `src/config/origin.zig`). PR #791 changed
a benchmark. The repository does not record the policy checks at the final head.

## How the merge resolved

- 1,125 resolution rows: 447 upstream, 396 fork, 255 by hand, 21 both sides, 6 neither
  (`plans/1b/resolution-ledger.tsv`).
- 2,199 differences from v1.4.0 remain on shared paths, each with its reason
  ([`residual-ledger.tsv`](residual-ledger.tsv)).
- At the classified tip `5e59dfb11`, `plans/1b/dropped-delta.tsv` names 348 distinct upstream commits across
  three overlapping groups. The `upstream-dropped` rows name 193 commits with lines left out, `platform-parallel`
  names 152 with changes to removed runtimes, and `upstream-deletion-reverse` names 37 with deletions the fork
  did not take. Count distinct values of `upstream` within each `kind` and across all three together.
- The earlier review at `bdaab78df` recorded dispositions in `plans/1b/dropped-commits.tsv` for 189, 152 and 42
  commits respectively, 344 distinct. For example, both snapshots count `7a171895ddf7` in the first two groups.
- Every upstream commit the three older reports deferred is an ancestor of v1.4.0, so the merge brought it in. The
  exceptions are six tmux commits from after the tag (see "After v1.4.0"). What is still missing is the Win32 half of
  some commits, and the lines the merge left out on purpose. Both are listed next.

## Open: upstream work Windows does not have

`T1-`, `TP-`, `C-` and `U2-` rows are in `plans/1b/dropped-delta.tsv` unless another file is named; `R-` rows are in
[`residual-ledger.tsv`](residual-ledger.tsv).

1. **Release GPU memory for hidden surfaces:** `c4e16970a`.
   - Missing: a hidden pane keeps its swap chain, targets, buffers and font textures. Upstream measured 384.6 MiB
     before and 18.3 MiB after, with 20 hidden tabs on Metal. Nothing is measured on Windows.
   - Goes in: `src/renderer/generic.zig` (an optional swap chain, `releaseGpuResources`, `setVisible`) and
     `src/renderer/Thread.zig` (the `.visible` message). Release and rebuild must run on the thread that owns the WGL
     or D3D11 context. Measure both backends first; without a clear gain, record an exclusion.
   - From: 17 `T1-` rows on `src/renderer/generic.zig`, `T1-20d24fb3f3831c21` the first by line.
2. **Edit the config in a terminal tab:** `0a183c923`.
   - Missing: `open_config:new_window` opens Settings, as `open_config` does, and the palette hides its row.
     `getConfigEditCommand` in `src/os/edit.zig` has no caller, and it quotes for a POSIX shell.
   - Goes in: the `.open_config` arm of `performAction` in `src/apprt/win32/app.zig`, `listsAction` in
     `src/apprt/win32_palette_catalog.zig`, and `windowsEditorArgv` in `src/cli/edit_config.zig`, which already splits
     an editor command by Windows rules.
   - From: `T1-b974df0b917f88fa` (`src/App.zig`); `T1-b2661b5ba35a23b2`, `T1-a315694f0ba0274f`, `T1-30d1bdecfa415af9`
     and `T1-c5a8b9ea80bdaecf` (`src/cli/edit_config.zig`).
3. **The `test-lib-vt-schema` build step:** `c75559589`.
   - Missing: no build step or CI job checks libghostty-vt's ABI manifest against `src/terminal/c/types.schema.json`.
     The schema and `types-schema-verify.py` are in the tree.
   - Goes in: `build.zig`, beside `test-lib-vt-build`, and the `windows-lib-vt` job, which needs Python's `jsonschema`.
   - From: `T1-023a9e78e02a0c61`, `T1-43e996dd8beae8f7`, and the build-step row of
     [`test-absences.tsv`](test-absences.tsv).
4. **Control characters in dropped paths:** `0c234a04d` (GHSA-mxqx-236q-wrv7, a macOS flaw).
   - Missing: upstream refuses such a path. A drop here asks first, while `clipboard-paste-protection` is on (the
     default), and names the reason, but it can still be accepted. The prompt's preview passes C0 and DEL through as
     they are, so they may not be visible in it. This is optional hardening: the advisory's own route, typing a file's
     path as input, does not exist on Windows.
   - Goes in: `pasteFilePayload` in `src/apprt/win32.zig` or the path formatting in `src/apprt/win32_surface_drop.zig`
     (refuse), and `previewUpTo` in `src/apprt/win32/confirm_text.zig` (show).
   - From: `TP-0c234a04d86f`, and the "GHSA-mxqx Windows hardening" row of `plans/upstream-drift-2026-10.md`.
5. **Visibility reports (mode 2033 and `CSI ? 998 n`):** `6c8c07981`.
   - Missing: the code is in the tree behind `StreamHandler.report_visibility_available`, which is false. A shell gets
     a stale report as typed text, so the prompt integrations must reset 2033 before the switch flips.
   - Goes in: `src/termio/stream_handler.zig`, and every place that sends `CSI ?5522l` at the prompt
     (`integration.ps1`, Clink's `noctty-shell-integration.lua`, `cmd_prompt_prefix` in
     `src/termio/shell_integration.zig`).
   - From: `T1-a3f6da2e08f92b91`, `T1-6187d60f78073e04`, `T1-2e1ff78c72f68bee`, `T1-805b4576d3906368`;
     `R-13ae67a63c273b7e`, `R-979210f350d4a972`, `R-809c2c5377d00f3d`, `R-92a5e37be670b1f6`.
6. **Kitty clipboard (OSC 5522) writes, prompted reads and other formats:** `25c61e852` (writes), `0ce9054bf` (reads)
   and `c1f0ef73a` (copied files as `text/uri-list`); GTK's version is `297ff5292`.
   - Missing: a write, and a read that would prompt, are answered `ENOSYS`. Only text is listed and served, never
     images or copied files. Paste events and plain-text reads work.
   - Goes in: `clipboardRequest` and `serveKittyClipboardRead` in `src/apprt/win32/terminal_window.zig`,
     `ClipboardSource.mimes` in `src/apprt/win32.zig`, `src/apprt/win32/clipboard_write.zig` and the confirm overlay.
   - From: `TP-25c61e852ff8`, `TP-0ce9054bf9ff`, `TP-c1f0ef73a9f3`.
7. **Window sizing with `CSI 8 t`:** `714fe9b90` (GTK's half is `219cca932`).
   - Missing: Win32 answers the `resize_window` action false, so `vt-window-resize-allowed` has no effect.
   - Goes in: the not-performed arm at the end of `performAction` in `src/apprt/win32/app.zig`, the window placement in
     `src/apprt/win32/host.zig`, and the key's doc in `src/config/Config.zig`.
   - From: `TP-714fe9b90373`, `TP-219cca9329e0`.
8. **Window title override:** `8b7c57c75`.
   - Missing: Win32 answers `set_window_title`, and `prompt_title` for a window, false. The surface and tab title
     prompts work.
   - Goes in: the same arm and the `.prompt_title` arm in `src/apprt/win32/app.zig`, and the window title in
     `src/apprt/win32/host.zig`.
   - From: `TP-8b7c57c75611`.
9. **Inspector copy and export of terminal IO:** `ad96613a8`.
   - Missing: Win32 answers `export_terminal_io` false, and nothing on Windows draws the core inspector view that sends
     it: `Inspector.render` has no caller.
   - Goes in: the same arm in `src/apprt/win32/app.zig`, after a Win32 view of `src/inspector/widgets/termio.zig`.
   - From: `TP-ad96613a8c04`.
10. **Selection notifications for UI Automation:** `c4e1ab888`.
    - Missing: Win32 ignores `selection_changed`. The UIA provider raises its selection event only when a later
      snapshot finds a changed selection. The three copy-mode selections in `src/Surface.zig` also call
      `screen.select` directly, so core sends nothing for them.
    - Goes in: the `.selection_changed` arm in `src/apprt/win32/app.zig`, which runs with the renderer state mutex held
      and must neither take it nor pump messages, and `src/apprt/win32_terminal_accessibility.zig`.
    - From: `C-d9370046e2f65e1f` and `TP-selection-changed` in `plans/stone-1a/dropped-delta.tsv`.
11. **The 50 MB scrollback default:** `0fb89f4ff`.
    - Missing: a decision. The fork keeps 10,000,000 bytes where upstream has 50,000,000.
    - Goes in: `scrollback-limit-bytes` in `src/config/Config.zig` and its "scrollback limits" test.
    - From: Qg10-1 in [`../stone-1a/drift-decisions.tsv`](../stone-1a/drift-decisions.tsv); `R-d34d580d3ff1957a`,
      `R-79f31ba9c7d6dba0`, `R-647c4343726eb213`.
12. **The port in the SSH terminfo cache key:** `6fbb560cd`, `dfd7bafcd`.
    - Missing: `+ssh-cache` accepts `user@host:port`, but the six shell wrappers pass `user@host`, so two servers on
      one address share a cache entry. `+ssh` itself is refused on Windows and needs a Windows design.
    - Goes in: the `ssh` wrappers under `src/shell-integration/`, and `src/cli/ssh.zig` for `+ssh`.
    - From: the `6fbb560cd3bf` row of `plans/1b/dropped-commits.tsv`, and the "`+ssh` and the port in the terminfo cache
      key" row of `plans/upstream-drift-2026-10.md`.
13. **Upstream's selection engine:** `d86ff37a5`, `14df684a7` and the commits built on them.
    - Missing: the app selects with the fork's own press, drag and autoscroll code instead of `SelectionGesture`. This
      is a refusal for now, with the reason in the 2026-11-20 SELECTION-PATH entry of
      `docs/agents/log/terminal-core.md`.
    - Goes in: `src/Surface.zig`.
    - From: `R-1f268599b458b144`, `R-030ad34481da0f2f`, `R-901b938ae707ef59`, and the `fix:selection-path-restored` row
      of `plans/stone-1a/resolution-ledger.tsv`.
14. **The glyph protocol in the app:** `d3775d1ed`, `a979b8698`.
    - Missing: the app drops glyph APCs without a reply, because no renderer draws a registered glyph. libghostty-vt
      keeps the protocol.
    - Goes in: `src/build/Config.zig` (`glyph_protocol = false` for the app), the `.glyph` arm in
      `src/termio/stream_handler.zig`, and the renderer.
    - From: `R-67f710cbac8caa8a`.
15. **Native freestanding libghostty-vt:** `3376153a4`.
    - Missing: the static-only build for `os=freestanding` outside wasm. No consumer is known.
    - Goes in: `build.zig`.
    - From: `T1-e770d39d80d744d7`, `T1-c67b03a3c58cb4cb`, `T1-418f3fdf57fe5b46`, `T1-dcde93e17a4ced45`,
      `T1-16195ce5e37f421e`.

## Open: the fork's own leftovers

- **Nix.** #797 settled the text: it regenerated `build.zig.zon.nix` and locked a zig-overlay that has Zig 0.17.1. No
  evaluation of the flake is recorded, because neither the Windows machines nor CI has Nix. Build the flake on a machine
  that has it. From: the 2026-12-13 NIX-ZON-017 entry of `docs/agents/log/build-release-ci.md`, and the rows of
  `flake.nix`, `flake.lock` and `nix/libghostty-vt.nix` marked "unverified" in both 1B ledgers, with
  `nix/build-support/check-zig-cache.sh` in the residual ledger.
- **Two small cleanups** of the three in `plans/1b/dropped-line-cause.md`, section 4. `src/build/SharedDeps.zig` asks
  for the `zig_js` dependency, which the fork's manifest does not declare. `src/renderer/generic.zig` still holds
  macOS display-link code, which never compiles on Windows. The third, `DistResource`'s uncalled functions, was done
  in `417957b3c`.
- **Images on Direct3D 11.** `supports_images` is false in `src/renderer/Direct3D11.zig`, so Kitty and background
  images need OpenGL. From: `U2-881e6ff7da54ac99`.
- **Smaller options** from the deferred table of `plans/upstream-drift-2026-10.md`, not checked again: under
  modifyOtherKeys 2, Ctrl+P sends 0x10 while mode 9001 is off, because the Win32 runtime drops control text
  (`4406cea3e`); and for links, a hover preview that cleans up its text, a rule for the final name behind a symlink,
  `x.{CLSID}` folders, and a Settings row for `link-osc8`.

## Divergence carried from the October report

A Kitty graphics `t=f` or `t=t` path opens through `open` in `src/os/local_path.zig`, which refuses what upstream loads:
a share reached through a link or a mapped drive, a path that is not drive-absolute, an alternate data stream, a drive
whose DOS name is not a direct volume (SUBST), and a reparse tag that is no link and no cloud placeholder. The
maintainer approved this on 2026-10-30
([`../upstream-drift-2026-10.md`](../upstream-drift-2026-10.md#deliberate-exclusions-and-residual-risk)). Keep carrying
it.

## Closed since the ledgers

| Upstream                                                                             | What the ledger left open                                     | Closed by                                                                                   |
| ------------------------------------------------------------------------------------ | ------------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| `aee7bf347` (28 rows), `7bd979836` (1 row)                                           | the animation tick and its renderer deadline                  | #777, in #807: `src/renderer/Pacer.zig`, `animationTick` called by `src/renderer/image.zig` |
| `4b915e3bc`, `d8b920e50`, `d2ffeb5ba`, `eea7beaf7`                                   | the app refused `a=f`, `a=a` and `a=c` (`R-24b34760080921cf`) | #777, in #807                                                                               |
| `25b2d8a38`, `1a8f331f1`, `f6fca9aab`                                                | move a tab to a new window                                    | #690, before the landing                                                                    |
| the 12 `fix` rows on clean hunks                                                     | fork behaviour a clean merge had dropped or doubled           | restored on the merge branch; each row names its commit                                     |
| the `later` rows of `plans/1b/clean-merged-review.tsv`                               | Zig 0.17 API changes                                          | done on the merge branch; the tree builds on 0.17.1                                         |
| the +ssh and `+ssh-cache` files (`69b9abf09`, `b97e42691`, `8fca64957`, `fff9f62f3`) | upstream's rework of the cache                                | restored on the merge branch; only item 12 is left                                          |

## After v1.4.0

The fork ported these upstream commits by hand: down to `636c1d780` on the merge branch, then down to `dcdb1674c` on the
stepping-stone branch (#748), and the last in #619. They are newer than the tag, so the next window meets them again in
`v1.4.0..`:

| Upstream                                           | Fork                     | Subject and what was left out                                                        |
| -------------------------------------------------- | ------------------------ | ------------------------------------------------------------------------------------ |
| `f84279102`                                        | `1de29373d`              | surface messages identified by surface ID                                            |
| `ff61ef60d`                                        | `5a93f19b1`              | trailing punctuation in POSIX path matches                                           |
| `7a1dbc215`                                        | `3d43c6ffa`              | skin tone modifiers imply emoji presentation; not the CoreText half                  |
| `d7c36d2e8`, `df293fe86`                           | `78d754f7d`              | soft wraps kept when IL and DL shift rows                                            |
| `a0e3e2592`                                        | `96fe32b07`, `8a4cc4804` | a skin tone modifier widens its cluster                                              |
| `4c8ad9817`, `9ee1031ba`                           | `c1fd4b849`              | format an env entry of any length                                                    |
| `59621b151`                                        | `6172ed421`              | a drain wakes every waiting producer                                                 |
| `b445ef196`                                        | `75d6ab57d`              | percent-encoded HTML links; not the scheme list, because the fork's is stricter      |
| `f761046d6`                                        | `9a99e2b8c`              | a pending wrap at the right margin in the formatter                                  |
| `44385f07c`                                        | `1165517cb`              | a Kitty placeholder targets only a virtual placement                                 |
| `383a6f6ae`                                        | `c20802e66`              | the newest numbered Kitty image                                                      |
| `4441aabca`                                        | `46248cb4b`              | the oldest Kitty image is evicted first                                              |
| `f7b25c812`                                        | `1eb24c32f`              | OSC 7 host names need not follow RFC 1123                                            |
| `241a7bca3`                                        | `b8942b0cd`              | hex letters in a Unicode escape                                                      |
| `def58d386`                                        | `81ddd1d17`, `8e073b001` | flush the plain `+list-colors` output                                                |
| `5c1d15f9b`                                        | `9ca33c936`              | a UTF-8 sequence cut off at the end of a config string                               |
| `8c04d7c2e`                                        | `e8a864f27`              | a `shell:` prefix with no command                                                    |
| `0aa2f7caf`, `5e7714e71`, `9644c7571`, `c7eb3e8b9` | `eff58fee4`              | `CircBuf` at zero and near-maximum capacity                                          |
| `ef21f065f`, `efd4a82bd`                           | `f76cc05e4`              | a fallback face that fails to load                                                   |
| `2d1f9cf10`                                        | `ba6eac534`              | room for the terminator in a PATH candidate                                          |
| `0f10e6698`                                        | `4303b9c41`              | decode the valid prefix again after a UTF-8 error; not the speed-up `c1f440966`      |
| `8411b9551`, `41b725446`                           | `d6f2f4a88`              | placeholder flags and prompt marks in partial row moves                              |
| `aa7d1b66e`                                        | `376d05fd1`, `83ef05864` | `moveCells` flags a row that only has placeholders; not the single-copy speed-up     |
| `738d8f7f5`                                        | `bccfc991a`              | `RefCountedSet.deleteItem` checks the table; not the test that needs `d03983f02`     |
| `636c1d780`                                        | `f940d36af`              | `RefCountedSet.insert` reaps only an item it may displace                            |
| `faa346b06`                                        | `11c5a8d5e`              | print uses the right margin after a wrap                                             |
| `02cf8a6a2`                                        | `422b76c0a`              | libghostty-vt: callback outputs start zeroed; not the sized callback structs         |
| `5ce2325ec`                                        | `8da37cea7`              | a resize clears the cursor pin's garbage flag                                        |
| `de202be94`                                        | `64b13ac16`              | a triple-click drag keeps its selection over blank lines                             |
| `3e29fcd62`, `b543fbed1`                           | `7f71bf112`, `91ee86491` | rows stay dirty after a failed render update                                         |
| `1b8b3f55b`                                        | `054144575`              | pins remapped when the column-growth backfill stops early                            |
| `321a32a42`                                        | `e1f8343ec`, `76c069022` | the cursor row when a resize adds rows and removes columns                           |
| `8ad3f607f`                                        | `464daf5d1`              | prompt marks through column reflow; not the blank rows that keep the prompt's height |
| `dcdb1674c`                                        | `f89c85391`              | a clone's padding rows cleared only to their page's width                            |
| `7e4cc4fae011`                                     | #619                     | tmux: free parsed layouts when list-windows is rejected; not the control half        |

Not taken, and also newer than the tag: tmux `7e7968826`, `c2d93620e`, `9a9208188`, `2ddcda8e8` and `cd00d09c6`, and
`d03983f02` (dead ID reuse in `RefCountedSet`). The merge branch's ports came from an audit of `v1.4.0..1d15433c6`. Its
list of commits not taken is not in this repository, so the next window reads that range again. For part of it,
`plans/stone-1a/post-stone-audit.tsv` at the tag helps: its 75 `upstream-main` rows are commits after v1.4.0 (to
2026-11-14). The audit marked 62 for deferral to 1B, ten for immediate porting and three as already present.
The table above includes all ten immediate ports and two of the deferred commits, `636c1d780` and `738d8f7f5`,
which 1B later ported. The three already present were `ef1649c85` (test shards), `f7d91fa45` (a search thread test)
and `f4830b2f1` (integrity checks while rows grow).
