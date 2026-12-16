"""Upstream-added lines that a merge result drops, and the upstream commits they come from.

Usage: python -I dropped_upstream.py <repo> <merge-base> <upstream-rev> <result-rev> <out-prefix> [<stone-rev>]

Method (the T1 hook rule):
  1. `git diff -U0 --no-renames <upstream-rev> <result-rev>`: every "-" line is a line of the
     upstream revision that the result does not contain at that place.
  2. `git blame --porcelain` of those lines in <upstream-rev> names the commit that last wrote them.
  3. Lines whose commit is an ancestor of <merge-base> are base text the fork changed (fork delta),
     not upstream additions; they are dropped from the count.
  4. Paths the plan deletes on purpose (must-be-empty), `.github/**` (fork-owned CI) and non-code
     files are excluded from the code count but reported.
If <stone-rev> is given, commits are split into "<= stone" and "after stone".
Writes <out-prefix>-commits.tsv (commit, lines, files, subject), <out-prefix>-files.tsv, and
<out-prefix>-platform.tsv: the platform-parallel commits, whose dropped lines are all in the
GTK, macOS or embedded apprt and which are not already in the code set.
"""
import collections
import importlib.util
import os
import re
import subprocess
import sys

repo, base, up, res, out = sys.argv[1:6]
stone = sys.argv[6] if len(sys.argv) > 6 else None


def git(*a, check=True):
    r = subprocess.run(["git", "-C", repo, *a], capture_output=True)
    if check and r.returncode != 0:
        sys.exit(f"git {' '.join(a[:3])} failed: {r.stderr.decode('utf-8', 'replace')[:300]}")
    return r.stdout.decode("utf-8", "replace")


here = os.path.dirname(os.path.abspath(__file__))
src = open(os.path.join(here, "classify_owner.py"), encoding="utf-8").read()
ns = {}
exec(src.split("rows = [l.rstrip")[0], ns)
cls = ns["cls"]

EMPTY = ("macos/", "dist/macos/", "dist/linux/", "flatpak/", "snap/", "po/", "src/apprt/gtk",
         "src/apprt/embedded.zig", "include/ghostty.h", "src/main_c.zig", "src/config/CApi.zig",
         "src/renderer/metal/", "src/renderer/Metal.zig", "src/renderer/Dmabuf.zig",
         "src/renderer/DisplayLink.zig", "src/font/face/coretext", "src/font/shaper/coretext",
         "src/font/discovery/coretext", "nix/", "pkg/gtk4-layer-shell/", "example/swift-vt-xcframework/",
         "test/esctest/", ".github/")
CODE = re.compile(r"\.(zig|c|cc|cpp|h|hpp|zon|ps1|lua|bash|sh|nu|fish|elv|zsh)$|/ghostty-integration$")


def kind(path):
    if path.startswith(EMPTY) or "LibsystemOverride" in path or "coretext" in path.lower():
        return "excluded"
    if not (path.startswith(("src/", "pkg/", "include/")) or path in ("build.zig", "build.zig.zon")):
        return "noncode"
    return "code" if CODE.search(path) else "noncode"


in_base = set(git("rev-list", base).split())
after_stone = set(git("rev-list", f"{stone}..{up}").split()) if stone else set()

diff = git("diff", "-U0", "--no-renames", "--no-color", up, res, "--", ".")
ranges = collections.defaultdict(list)
path = None
for line in diff.splitlines():
    if line.startswith("--- "):
        path = line[6:] if line.startswith("--- a/") else None
    elif line.startswith("@@") and path:
        m = re.match(r"@@ -(\d+)(?:,(\d+))? ", line)
        start, n = int(m.group(1)), int(m.group(2) or "1")
        if n:
            ranges[path].append((start, n))

per_commit = collections.defaultdict(lambda: [0, set()])
# platform-parallel: dropped lines in excluded apprt code (GTK, macOS, the embedded apprt)
PLATFORM = ("src/apprt/gtk", "macos/", "src/apprt/embedded.zig", "include/ghostty.h")
per_platform = collections.defaultdict(lambda: [0, set()])
per_file = {}
kind_lines = collections.Counter()
for p, rs in sorted(ranges.items()):
    k = kind(p)
    args = []
    for s, n in rs:
        args += ["-L", f"{s},+{n}"]
    txt = git("blame", "--porcelain", *args, up, "--", p, check=False)
    commits = collections.Counter()
    for l in txt.splitlines():
        m = re.match(r"^([0-9a-f]{40}) \d+ \d+", l)
        if m:
            c = m.group(1)
            if c not in in_base:
                commits[c] += 1
    n_up = sum(commits.values())
    if not n_up:
        continue
    kind_lines[k] += n_up
    per_file[p] = (k, cls(p).split()[0], n_up, len(commits))
    if k == "code":
        for c, n in commits.items():
            per_commit[c][0] += n
            per_commit[c][1].add(p)
    elif p.startswith(PLATFORM):
        for c, n in commits.items():
            per_platform[c][0] += n
            per_platform[c][1].add(p)

with open(out + "-files.tsv", "w", encoding="utf-8", newline="\n") as fh:
    for p, (k, c, n, nc) in sorted(per_file.items(), key=lambda x: -x[1][2]):
        fh.write(f"{p}\t{k}\tclass {c}\t{n}\t{nc}\n")
rows = []
for c, (n, fs) in per_commit.items():
    subj = git("show", "-s", "--format=%h %s", c).strip()
    parents = git("show", "-s", "--format=%p", c).split()
    rows.append((c, n, len(fs), "merge" if len(parents) > 1 else "", "after" if c in after_stone else "before", subj))
rows.sort(key=lambda r: -r[1])
with open(out + "-commits.tsv", "w", encoding="utf-8", newline="\n") as fh:
    for c, n, nf, mg, side, subj in rows:
        fh.write(f"{c[:12]}\t{n}\t{nf}\t{side}\t{mg}\t{subj}\n")

plat_rows = []
for c, (n, fs) in per_platform.items():
    if c in per_commit:
        continue
    subj = git("show", "-s", "--format=%h %s", c).strip()
    plat_rows.append((c[:12], n, len(fs), "after" if c in after_stone else "before", subj))
plat_rows.sort(key=lambda r: -r[1])
with open(out + "-platform.tsv", "w", encoding="utf-8", newline="\n") as fh:
    for r in plat_rows:
        fh.write("\t".join(str(x) for x in r) + "\n")

code_files = [p for p, v in per_file.items() if v[0] == "code"]
by_class = collections.Counter(per_file[p][1] for p in code_files)
print(f"upstream-added lines dropped: code {kind_lines['code']}, excluded {kind_lines['excluded']}, noncode {kind_lines['noncode']}")
print(f"code files with dropped upstream lines: {len(code_files)}; by class: {dict(sorted(by_class.items()))}")
print(f"upstream commits behind them: {len(rows)} (merge commits {sum(1 for r in rows if r[3])})")
if stone:
    print(f"  of which at/before stone: {sum(1 for r in rows if r[4] == 'before')}, after stone: {sum(1 for r in rows if r[4] == 'after')}")
print(f"commits with >= 5 dropped lines: {sum(1 for r in rows if r[1] >= 5)}; >= 20: {sum(1 for r in rows if r[1] >= 20)}")
print(f"platform-parallel commits (dropped lines only in GTK/macOS/embedded apprt, not in the code set): {len(plat_rows)}"
      + (f" (<= stone {sum(1 for r in plat_rows if r[3] == 'before')}, after {sum(1 for r in plat_rows if r[3] == 'after')})" if stone else "")
      + f" -> {out}-platform.tsv")
