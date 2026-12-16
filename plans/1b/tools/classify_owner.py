"""Classify the content conflicts (UU/AA) of conflicts.tsv by OWNERSHIP, not churn.

Usage: python -I classify_owner.py <conflicts.tsv>

Classes follow docs/upstream-merge-policy.md ("Fork-owned files") plus path areas.
Prints counts, hunks and conflicting lines per class, and the files in each class.
"""
import collections
import re
import sys

POLICY_FORK_OWNED = {
    "src/config/Config.zig", "src/Surface.zig", "src/renderer/Thread.zig", "src/renderer/Pacer.zig",
    "src/renderer/pacer_sim.zig", "src/renderer/generic.zig", "src/termio/Termio.zig", "src/termio/Exec.zig",
    "src/termio/stream_handler.zig", "src/termio/shell_integration.zig", "src/terminal/search/sliding_window.zig",
    "src/terminal/search/Thread.zig", "src/terminal/PageList.zig", "src/terminal/Terminal.zig", "src/Command.zig",
    "src/font/discovery.zig",
}


def cls(path):
    if path.startswith("src/apprt/") or path in POLICY_FORK_OWNED:
        return "1 policy fork-owned seam"
    if re.match(r"^(src/os/|src/pty\.zig|src/termio/|src/crash/|src/global\.zig|src/main_ghostty\.zig|src/App\.zig)", path):
        return "2 Windows platform / process (fork wins)"
    if re.match(r"^(src/terminal/c/|include/ghostty/|src/lib_vt\.zig)", path):
        return "4 libghostty-vt C API (upstream wins)"
    if path.startswith("src/terminal/"):
        return "3 terminal core (VT/protocol: upstream wins, adapted)"
    if path.startswith("src/shell-integration/"):
        return "6 shell integration"
    if re.match(r"^(build\.zig|src/build/|pkg/|\.github/|nix|flake|CODEOWNERS|typos|valgrind|\.gitignore|test/)", path):
        return "7 build, CI, packaging, tests"
    if re.match(r"^[A-Z][A-Za-z_]*\.md$|^src/.*\.md$|^test/.*\.md$", path):
        return "8 docs (fork wins)"
    return "5 other shared core (renderer, font, input, config, cli, lib)"


rows = [l.rstrip("\n").split("\t") for l in open(sys.argv[1], encoding="utf-8")][1:]
content = [r for r in rows if r[1] in ("UU", "AA")]
agg = collections.defaultdict(lambda: [0, 0, 0, []])
for r in content:
    c = cls(r[2])
    a = agg[c]
    a[0] += 1; a[1] += int(r[5]); a[2] += int(r[6]); a[3].append((r[2], r[0], int(r[6])))
print(f"content conflicts: {len(content)}")
for c in sorted(agg):
    n, h, l, files = agg[c]
    print(f"{n:4d} files {h:5d} hunks {l:6d} lines  {c}")
churn_fh = [r for r in content if r[0] == "fork-heavy-shared-core"]
outside = [r for r in churn_fh if not re.match(r"^(src/apprt/|src/os/|src/termio/|src/pty\.zig)", r[2])]
print(f"\nold churn class 'fork-heavy-shared-core': {len(churn_fh)} files, {len(outside)} outside apprt/os/termio/pty")
for c in sorted(agg):
    print(f"\n== {c}")
    for f, old, l in sorted(agg[c][3], key=lambda x: -x[2]):
        print(f"  {l:6d}  {f}   (churn class: {old})")
