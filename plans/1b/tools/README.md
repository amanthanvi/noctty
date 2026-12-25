# Phase 1B ledger generators

Plain copies of the plan's tools that generated Phase 1B's ledgers (1B.8, the lead's QR-91 (b)), so that
`plans/1b/dropped-delta.tsv` and `plans/1b/residual-ledger.tsv` can be regenerated from this repository. They are
unchanged: each file's bytes equal the plan tree's file named below (sha256 of both). 1A's equivalent is
`plans/stone-1a/generate_stone_ledgers.py`.

| File | Plan tree source | sha256 |
|---|---|---|
| `gen_dropped_delta.py` | `zig017/1b/tools/gen_dropped_delta.py` | `ccf9d3434c9ad74f13a00900703e584a4897a2131ec3b2b41c94704d8ca65901` |
| `dropped_upstream.py` | `zig017/tools/dropped_upstream.py` | `cfce4ee3a8699309a1c2990155793a559ec4e2d08c802dbc43f189c56ee07436` |
| `kept_deletions.py` | `zig017/tools/kept_deletions.py` | `b3454aae734849f8e61d467556cc144b4cac659015d78a254500dd178e46832b` |
| `clean_hunks2.py` | `zig017/tools/clean_hunks2.py` | `fc5101979f3964cc6091766e82cd793df405c30c195012c1cd31109d4655d776` |
| `classify_owner.py` | `zig017/tools/classify_owner.py` | `974884bcb4dd154ff7511d67f931e3fd970328c043ce7e8d95d4193e08ed73b6` |
| `generate_v140_ledgers.py` | `zig017/1b/tools/generate_v140_ledgers.py` | `c0d9b28ef5c99a97e38e2306e95427e9515b30a3a0bf29c5c509ef03ab6fe2c4` |

`gen_dropped_delta.py` runs the three passes (`dropped_upstream.py`, `kept_deletions.py`, `clean_hunks2.py`) from the
directory given as `--tools`, and `classify_owner.py` beside them; pass this directory. The tools read git objects
only and write into `--out-dir` and `--output`.

## The commands that wrote the 1B.8 ledgers (at 707db3620)

From the repository root, with `<out>` a scratch directory outside the tree:

    python -I plans/1b/tools/gen_dropped_delta.py --repo . --tools plans/1b/tools --base 74d0c72fd \
        --upstream v1.4.0 --fork fcc104228 --merge 738e3400f --tip 707db3620 --out-dir <out> \
        --prior <the reviewed ledger, expanded> --output <out>/dropped-delta.tsv

    python -I plans/1b/tools/generate_v140_ledgers.py --repo . --upstream v1.4.0 --cut e95d0bff3 \
        --merge 738e3400f --tip 707db3620 --forward e95d0bff3 --forward 076e5806f --forward fcc104228 \
        --decisions <the reviewed ledger> --output <out>/residual-ledger.tsv

## At the 1B.9 code head (8a4cc4804)

1B.9 regenerated both ledgers once, with the same arguments and `--tip 8a4cc4804`, from the committed 1B.8 ledgers:
`--decisions plans/1b/residual-ledger.tsv`, and `--prior plans/1b/dropped-delta.tsv` as committed, collapsed. With
that prior the generator leaves the 79,997 uucode rows pending: they take D-uucode-file's disposition, reason,
evidence and method once their count and the sha256 of their ids match its range, and are collapsed again. Every
other row new at the tip was read; a row whose change comes only from 1B.9's port of an upstream commit reads
`port of <sha> (§7.6)`.

## At forward merge 3 (3cbcd6d37)

1B.9's last forward merge (main bb74e9ece) regenerated both ledgers once more, from the ledgers committed at the 1B.9
code head, with `--tip 3cbcd6d37`, `--forward bb74e9ece` added to the residual generator's fork-side parents, and
`--fork bb74e9ece` for the dropped-delta generator. The residual generator left 6 rows to read. The dropped-delta
generator left the 79,997 uucode rows, which match D-uucode-file and are collapsed again, and 22 others, each read.

## At forward merge 4 (5e59dfb11)

TD D166's forward merge (main fde39050e, #780) regenerated both ledgers from the 1B.11 records at the gated tip
fb1161118 (`zig017\1b\1b11-records\`, B1's reads: one residual row re-keyed, 64 dropped-delta rows from 1B.9's
notices commits), not from the ledgers committed at forward merge 3, with `--tip 5e59dfb11`, `--forward fde39050e`
added to the residual generator's fork-side parents, and `--fork fde39050e` for the dropped-delta generator. The
residual generator left 13 rows to read: 12 re-key rows #780 changed or whose diff it realigned, and #780's own
Shaders hunk. The dropped-delta generator left the 79,997 uucode rows, which match D-uucode-file and are collapsed
again, and 24 others, each read: main's #780 lines the merge respells for Zig 0.17.1, its SetLastError extern the
branch already declares, image.zig's State realigned by #780's insertion, the four harnesses of 1B.11's 75b482f8b,
and upstream lines regrouped beside #780's. The residual ledger, without its Reviewed line, passes `--check`.

`plans/1b/dropped-delta.tsv` stores the 79,997 fork-delta rows of `src/build/uucode_tables.zig` as one row,
`D-uucode-file` (QR-90 (a)); its header gives the rule that reproduces their count and the sha256 of their ids from a
regenerated ledger. To use the committed ledger as `--prior`, give every one of those ids D-uucode-file's
disposition, reason, evidence and method.

That file is no longer in the tree: the build generates it (`src/build/SharedDeps.zig`). The rule above still holds at
the revisions the ledger names, since the tools read git objects only. At a `--tip` without the file its rows are
different ones, so they need a disposition of their own.

Both committed ledgers carry header lines the generators do not write: the collapse rule above, and a "Reviewed"
line with the real review count and the disposition totals. (`generate_v140_ledgers.py`'s own "N require review"
counts every disposition outside 1A's vocabulary, so it does not apply to 1B's.) Drop those lines before a `--check`.
