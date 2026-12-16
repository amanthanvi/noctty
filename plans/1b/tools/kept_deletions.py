"""Reverse pass of the dropped-line review: upstream DELETIONS that a merge result keeps (U2).

Usage: python -I kept_deletions.py <repo> <merge-base> <upstream-rev> <result-rev> <out-prefix> [<stone-rev>] [<drop-commits.tsv>]

The dropped-line pass (tools/dropped_upstream.py) finds upstream additions the branch lost. This
pass finds the other half: lines upstream DELETED that the branch still holds.
  1. For every "+" line of `git diff -U0 <upstream-rev> <result-rev>` in a shared code file, keep
     it when upstream reduced that text's occurrences in the file (base count > upstream count)
     and the result still has more than upstream (counts, so repeated lines such as a
     `mutex.lock();` count). Lines shorter
     than 12 characters, braces and comments are skipped.
  2. The deleting commit is the most recent commit in <merge-base>..<upstream-rev> whose patch to
     that file removes the line (`git log -p`, newest first).
  3. Duplicated blocks: a deleting commit is flagged DUP in a file when the result holds at least
     3 of its added lines AND at least 3 of its deleted lines there: old and new code both kept.
With <stone-rev>, commits are split into "<= stone" and "after". With <drop-commits.tsv> (the
dropped-line set of the same trial), commits not already in it are marked NEW.
Writes <out-prefix>-commits.tsv (commit, kept lines, files, dup files, side, new, subject).
"""
import collections
import re
import subprocess
import sys

repo, base, up, res, out = sys.argv[1:6]
stone = sys.argv[6] if len(sys.argv) > 6 and sys.argv[6] != "-" else None
drop_path = sys.argv[7] if len(sys.argv) > 7 else None

EMPTY = ("macos/", "dist/", "flatpak/", "snap/", "po/", "src/apprt/gtk", "src/apprt/embedded.zig",
         "include/ghostty.h", "src/main_c.zig", "src/config/CApi.zig", "src/renderer/metal/",
         "src/renderer/Metal.zig", "src/renderer/Dmabuf.zig", "src/renderer/DisplayLink.zig",
         "nix/", "pkg/gtk4-layer-shell/", "example/swift-vt-xcframework/", "test/esctest/", ".github/")
CODE = re.compile(r"\.(zig|c|cc|cpp|h|hpp|zon)$")


def git(*a):
    return subprocess.run(["git", "-C", repo, *a], capture_output=True).stdout.decode("utf-8", "replace")


def norm(l):
    s = l.strip()
    if len(s) < 12 or s.startswith("//") or re.fullmatch(r"[{}();,\s]*", s):
        return None
    return s


def code_path(p):
    return (p.startswith(("src/", "pkg/", "include/")) or p == "build.zig") and CODE.search(p) \
        and not p.startswith(EMPTY) and "coretext" not in p.lower()


after = set(git("rev-list", f"{stone}..{up}").split()) if stone else set()
dropped = set()
if drop_path:
    for l in open(drop_path, encoding="utf-8"):
        if l.strip():
            dropped.add(l.split("\t")[0][:12])

files = [p for p in git("diff", "--name-only", "--no-renames", up, res).splitlines() if code_path(p)]
per_commit = collections.defaultdict(lambda: [0, set(), set()])
total_lines = 0
for p in files:
    base_txt = git("show", f"{base}:{p}")
    up_txt = git("show", f"{up}:{p}")
    res_txt = git("show", f"{res}:{p}")
    if not base_txt or not up_txt or not res_txt:
        continue
    base_c = collections.Counter(n for n in map(norm, base_txt.splitlines()) if n)
    up_c = collections.Counter(n for n in map(norm, up_txt.splitlines()) if n)
    res_c = collections.Counter(n for n in map(norm, res_txt.splitlines()) if n)
    res_set = set(res_c)
    # a repeated line counts: upstream removed one occurrence when base has more than upstream,
    # and the result kept it when the result also has more than upstream
    budget = {n: min(base_c[n] - up_c[n], res_c[n] - up_c[n]) for n in res_c if base_c[n] > up_c[n] and res_c[n] > up_c[n]}
    kept = []
    for l in git("diff", "-U0", "--no-renames", up, res, "--", p).splitlines():
        if l.startswith("+") and not l.startswith("+++"):
            n = norm(l[1:])
            if n and budget.get(n, 0) > 0:
                budget[n] -= 1
                kept.append(n)
    if not kept:
        continue
    # deleting commits, newest first
    deleted_by = {}
    added_by = collections.defaultdict(set)
    removed_by = collections.defaultdict(set)
    commit = None
    for l in git("log", "-p", "--no-merges", "--format=@@C %H", f"{base}..{up}", "--", p).splitlines():
        if l.startswith("@@C "):
            commit = l[4:].strip()
        elif commit and l.startswith("-") and not l.startswith("---"):
            n = norm(l[1:])
            if n:
                removed_by[commit].add(n)
                deleted_by.setdefault(n, commit)
        elif commit and l.startswith("+") and not l.startswith("+++"):
            n = norm(l[1:])
            if n:
                added_by[commit].add(n)
    for n in kept:
        c = deleted_by.get(n)
        if not c:
            continue
        per_commit[c][0] += 1
        per_commit[c][1].add(p)
        total_lines += 1
    for c in {deleted_by.get(n) for n in kept if deleted_by.get(n)}:
        if len(added_by[c] & res_set) >= 3 and len(removed_by[c] & res_set) >= 3:
            per_commit[c][2].add(p)

rows = []
for c, (n, fs, dups) in per_commit.items():
    subj = git("show", "-s", "--format=%h %s", c).strip()
    rows.append((c[:12], n, len(fs), len(dups), "after" if c in after else ("before" if stone else ""),
                 "" if c[:12] in dropped else ("NEW" if drop_path else ""), subj, ";".join(sorted(dups))))
rows.sort(key=lambda r: -r[1])
with open(out + "-commits.tsv", "w", encoding="utf-8", newline="\n") as fh:
    for r in rows:
        fh.write("\t".join(str(x) for x in r) + "\n")
print(f"kept upstream-deleted lines: {total_lines} in {len({f for r in per_commit.values() for f in r[1]})} files; "
      f"deleting commits: {len(rows)}; with a duplicated block: {sum(1 for r in rows if r[3])}")
if drop_path:
    new = [r for r in rows if r[5] == "NEW"]
    print(f"  not in the dropped-line set: {len(new)}" + (f" (after stone: {sum(1 for r in new if r[4] == 'after')})" if stone else ""))
    for r in new[:25]:
        print(f"    {r[1]:4d} lines {r[2]} files{' DUP' if r[3] else '    '} {r[4]:6s} {r[6][:90]}")
