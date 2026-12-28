# Phase 1B ledger generators

These scripts wrote Phase 1B's ledgers, and the next upstream window can use them: every revision is an argument. They
are plain copies of the plan's tools: each file's bytes equal the plan tree's file named below (sha256 of both).

`plans/1b/residual-ledger.tsv` supplies the next window's `--decisions` input. For each path,
`generate_v140_ledgers.py` carries a hunk decision only when the row ID, hunk fingerprint, attribution, ownership
class, upstream range and scope match. A class 1 file can retain its single whole-file decision when the ordered
fingerprints and combined attribution match. The generator marks unmatched hunks `review required`. A changed
fingerprint can change the ID, so use the path and surrounding code to trace an earlier decision.

Recover removed repository ledgers and the 1A generator at their original paths with `git show v1.4.102:<path>`.
The external comparison `libvt-removals-v140-1b.tsv` cited in the test-floor mappings was never part of that tag.
For the later regenerations and collapsed uucode rows, read `git show v1.4.102:plans/1b/tools/README.md`.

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

The committed residual ledger carries a "Reviewed" header line that the generator does not write, with the real review
count and the disposition totals. (`generate_v140_ledgers.py`'s own "N require review" counts every disposition outside
1A's vocabulary, so it does not apply to 1B's.) Drop that line before a `--check`.
