r"""Generate a phase's dropped-delta and dropped-line ledger (PLAN.md r46a sections 2.2.7, 2.2.8 and 3.3), in the
schema of plans/stone-1a/dropped-delta.tsv, around the plan's three pass tools.

Usage: python -I gen_dropped_delta.py --repo <repo> --tools <zig017\tools> --base <rev> --upstream <rev> --fork <rev>
                                      --merge <rev> --tip <rev> --out-dir <dir>
                                      [--stone <rev>] [--status-before <file>] [--prior <ledger.tsv>]
                                      [--residual <residual-ledger.tsv>] [--profile 1b|1a] [--skip-clean]
                                      [--reuse-passes]
                                      (--check | --output <ledger.tsv>)

  --base      the merge base of the fork and --upstream before this merge (74d0c72fd in 1B; ba398dfff3e3 in 1A)
  --upstream  the merged revision; --fork the latest fork-side parent; --merge the branch's merge commit; --tip the
              branch commit to classify
  --stone     only for a merge that spans the stone (the plan's 1B proxies): passed to the pass tools
  --status-before  `git status --porcelain=v1` of the merge before resolution; derived from git merge-tree if absent
  --prior     the reviewed ledger whose dispositions carry; --residual the residual ledger whose row ids go into the
              evidence of the line-attribution rows
  --skip-clean  leave the clean-hunk pass out (it is the slow one when --stone is given)
  --reuse-passes  do not run a pass tool whose output is already in <out-dir>/passes; refused unless that directory's
              inputs.txt names the same revisions. For a second run of step 2 (a --prior to carry, a --check)

Step 1 runs the plan's tools unchanged, into <out-dir>\passes\: tools\dropped_upstream.py (drop-*), tools\kept_deletions.py
(kept-*) and tools\clean_hunks2.py (clean2-*). Their commit lists are the review sets section 3's gates count.
Step 2 writes one row per reviewable unit, by the same rules, with a stable id:

  kind                       id   unit and range                                   rule
  upstream-dropped           T1-  upstream lines the tip lacks, per run of lines   2.2.7 (dropped_upstream.py's rule, per line)
                                  one commit last wrote; upstream:<a>-<b>
  platform-parallel          TP-  one upstream commit whose dropped lines are all  2.2.7 (the tool's *-platform.tsv)
                                  in the GTK, macOS or embedded apprt
  upstream-deletion-reverse  U2-  lines upstream deleted that the tip still has;   2.2.7 reverse pass (kept_deletions.py's
                                  tip:<a>-<b>                                      rule, per line)
  clean-hunk                 C-   an upstream hunk outside the conflict regions of 2.2.8 (clean_hunks2.py's rows; tier L is
                                  a conflicted file; <merge>:<line>                listed, tiers A, S and G are read)
  fork-delta                 D-   fork-authored lines of the fork-side parent that 3.3 (the fork's delta absent from the
                                  the tip lacks; fork:<start>,<count>              branch)
  fork-deletion-reverse      D-   lines the fork deleted that the tip has again;   3.3
                                  tip:<start>,<count>
The clean-hunk pass reads the Self-Correction Log at --fork (its governing entries), and takes its upstream hunks
from <merge>^1..<merge>. Not generated, because a reviewer writes them: a recorded decision (granularity `decision`),
a ran-test removal (`test`), and the clean hunks of a forward merge (1A's `forward-clean-hunk` rows); --prior carries
the first two.
Against 1A's reviewed ledger, at 1A's own merge (measured 2026-11-26): the clean-hunk rows are the same 691 keys and
the platform-parallel commits the same 63. The other kinds follow the plan's pass tools, whose commit lists the gates
count, and 1A's rows there came from a tool the repository does not hold: its upstream-dropped and fork-delta rows
are whole or part diff hunks that these rows overlap (504 of 525, and 419 of 419), and its two reverse kinds are
wider than kept_deletions.py's occurrence rule (59 of 224 and 12 of 106 of its rows are overlapped here).
It refuses to write (exit 2) unless its per-line rows add up to the tools' own lists: the same commits with the same
line counts for the dropped-line and reverse passes, the same commits for platform-parallel, and as many clean-hunk
rows as clean_hunks2.py printed that it found. A row's disposition is `review required` until --prior carries a
reviewed one (same id, kind, path and commits); tier L clean hunks are `tier L` by the tool. Reads git objects only.
Exit: 0 written (or, with --check, equal to --prior) and nothing requires review; 1 the same, with rows that require
review; 2 the rows do not add up to the tools' lists; 3 --check found a difference.
"""
import argparse
import collections
import hashlib
import os
import re
import subprocess
import sys

FIELDS = ("id", "kind", "class", "granularity", "path", "range", "fork_commits", "upstream", "ancestor",
          "disposition", "reason", "evidence", "method")
PROFILE = {
    "1a": {"ancestor": "ancestor_of_stone", "upstream_range": "stone", "name": "1A"},
    "1b": {"ancestor": "ancestor_of_upstream", "upstream_range": "upstream", "name": "1B"},
}
PENDING = "review required"

parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
for name in ("repo", "tools", "base", "upstream", "fork", "merge", "tip", "out-dir"):
    parser.add_argument("--" + name, required=True)
parser.add_argument("--stone")
parser.add_argument("--status-before")
parser.add_argument("--prior")
parser.add_argument("--residual")
parser.add_argument("--profile", choices=sorted(PROFILE), default="1b")
parser.add_argument("--skip-clean", action="store_true")
parser.add_argument("--reuse-passes", action="store_true")
mode = parser.add_mutually_exclusive_group(required=True)
mode.add_argument("--check", action="store_true")
mode.add_argument("--output")
args = parser.parse_args()
REPO, TOOLS, OUT = args.repo, args.tools, args.out_dir
P = PROFILE[args.profile]


def git(*a, ok=(0,), raw=False):
    r = subprocess.run(["git", "--no-replace-objects", "-C", REPO, "-c", "core.quotePath=false", *a],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode not in ok:
        sys.exit(f"git {a[0]} failed with exit {r.returncode}: {r.stderr.decode('utf-8', 'replace')[:300]}")
    return r.stdout if raw else r.stdout.decode("utf-8", "replace")


def rev(name):
    return git("rev-parse", "--verify", "--end-of-options", f"{name}^{{commit}}").strip()


BASE, UP, FORK, MERGE, TIP = (rev(x) for x in (args.base, args.upstream, args.fork, args.merge, args.tip))
STONE = rev(args.stone) if args.stone else None
PASSES = os.path.join(OUT, "passes")
os.makedirs(PASSES, exist_ok=True)

# ---------------------------------------------------------------- step 1: the plan's tools, unchanged


STAMP = "".join(f"{k} {v}\n" for k, v in (("base", BASE), ("upstream", UP), ("fork", FORK), ("merge", MERGE), ("tip", TIP),
                                           ("stone", STONE or "-")))
STAMP_PATH = os.path.join(PASSES, "inputs.txt")
if args.reuse_passes:
    if not os.path.exists(STAMP_PATH) or open(STAMP_PATH, encoding="utf-8").read() != STAMP:
        sys.exit(f"--reuse-passes: {PASSES} has no inputs.txt, or it was made for other revisions")
else:
    with open(STAMP_PATH, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(STAMP)


def run_tool(name, tool_args, log):
    if args.reuse_passes and os.path.exists(os.path.join(PASSES, log)):
        return
    r = subprocess.run([sys.executable, "-I", "-B", os.path.join(TOOLS, name), *tool_args], stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, env={**os.environ, "PYTHONIOENCODING": "utf-8"})
    with open(os.path.join(PASSES, log), "wb") as fh:
        fh.write(r.stdout)
    if r.returncode != 0:
        sys.exit(f"{name} failed with exit {r.returncode}: see {os.path.join(PASSES, log)}")


def prefix(name):
    return os.path.join(PASSES, name).replace("\\", "/")


status_path = args.status_before
if not status_path and args.reuse_passes and os.path.exists(os.path.join(PASSES, "status-before.txt")):
    status_path = os.path.join(PASSES, "status-before.txt")
if not status_path:
    # the merge's unmerged paths, as `git status --porcelain=v1` lists them before resolution
    parents = git("rev-list", "--parents", "-n", "1", MERGE).split()[1:]
    if len(parents) != 2:
        sys.exit(f"--merge {MERGE[:9]} has {len(parents)} parents; give --status-before")
    r = subprocess.run(["git", "--no-replace-objects", "-C", REPO, "-c", "core.quotePath=false", "-c", "merge.conflictStyle=merge",
                        "merge-tree", "--write-tree", "-z", "--no-messages", parents[0], parents[1]], stdout=subprocess.PIPE)
    stages = collections.defaultdict(set)
    for item in r.stdout.split(b"\0")[1:]:
        if not item:
            break
        head, path = item.split(b"\t", 1)
        stages[path.decode("utf-8")].add(int(head.split()[2]))
    code = {(1, 2, 3): "UU", (2, 3): "AA", (1, 2): "UD", (1, 3): "DU", (1,): "DD", (2,): "AU", (3,): "UA"}
    status_path = os.path.join(PASSES, "status-before.txt")
    with open(status_path, "w", encoding="utf-8", newline="\n") as fh:
        for path in sorted(stages, key=lambda p: p.encode("utf-8")):
            fh.write(f"{code[tuple(sorted(stages[path]))]} {path}\n")
stone_args = [STONE] if STONE else []
run_tool("dropped_upstream.py", [REPO, BASE, UP, TIP, prefix("drop"), *stone_args], "drop.txt")
run_tool("kept_deletions.py", [REPO, BASE, UP, TIP, prefix("kept"), STONE or "-", prefix("drop") + "-commits.tsv"], "kept.txt")
if not args.skip_clean:
    run_tool("clean_hunks2.py", [REPO, MERGE, status_path, FORK, prefix("clean2"), *stone_args], "clean2.txt")

# ---------------------------------------------------------------- shared helpers
ns = {}
exec(open(os.path.join(TOOLS, "classify_owner.py"), encoding="utf-8").read().split("rows = [l.rstrip")[0], ns)
owner_class = lambda path: ns["cls"](path).split()[0]
# dropped_upstream.py's path kinds, copied
EMPTY = ("macos/", "dist/macos/", "dist/linux/", "flatpak/", "snap/", "po/", "src/apprt/gtk",
         "src/apprt/embedded.zig", "include/ghostty.h", "src/main_c.zig", "src/config/CApi.zig",
         "src/renderer/metal/", "src/renderer/Metal.zig", "src/renderer/Dmabuf.zig",
         "src/renderer/DisplayLink.zig", "src/font/face/coretext", "src/font/shaper/coretext",
         "src/font/discovery/coretext", "nix/", "pkg/gtk4-layer-shell/", "example/swift-vt-xcframework/",
         "test/esctest/", ".github/")
CODE = re.compile(r"\.(zig|c|cc|cpp|h|hpp|zon|ps1|lua|bash|sh|nu|fish|elv|zsh)$|/ghostty-integration$")
PLATFORM = ("src/apprt/gtk", "macos/", "src/apprt/embedded.zig", "include/ghostty.h")


def path_kind(path):
    if path.startswith(EMPTY) or "LibsystemOverride" in path or "coretext" in path.lower():
        return "excluded"
    if not (path.startswith(("src/", "pkg/", "include/")) or path in ("build.zig", "build.zig.zon")):
        return "noncode"
    return "code" if CODE.search(path) else "noncode"


def minus_ranges(a, b):
    """{path: [(start, count)]}: the lines of `a` that `b` lacks, read from the hunk headers of
    `git diff -U0 --no-renames a b` exactly as tools\\dropped_upstream.py reads them (its `--- ` test included, so
    that the two cannot count differently)."""
    out, path = collections.defaultdict(list), None
    for line in git("diff", "-U0", "--no-renames", "--no-color", a, b, "--", ".").splitlines():
        if line.startswith("--- "):
            path = line[6:] if line.startswith("--- a/") else None
        elif line.startswith("@@") and path:
            m = re.match(r"@@ -(\d+)(?:,(\d+))? ", line)
            start, n = int(m.group(1)), int(m.group(2) or "1")
            if n:
                out[path].append((start, n))
    return out


def plus_lines(a, b, path):
    """[(line number in b, text)] of the lines `git diff -U0 --no-renames a b -- path` adds, in order. A line whose
    text begins "++" is numbered and left out, as tools\\kept_deletions.py leaves it out."""
    out, number, body = [], None, False
    for line in git("diff", "-U0", "--no-renames", a, b, "--", path).splitlines():
        m = re.match(r"@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@", line)
        if m:
            number, body = int(m.group(1)), True
        elif body and line.startswith("+"):
            if not line.startswith("+++"):
                out.append((number, line[1:]))
            number += 1
    return out


file_cache = {}


def file_lines(revision, path):
    key = (revision, path)
    if key not in file_cache:
        r = subprocess.run(["git", "--no-replace-objects", "-C", REPO, "cat-file", "blob", f"{revision}:{path}"],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        file_cache[key] = r.stdout.decode("utf-8", "replace").split("\n")
    return file_cache[key]


def text_at(revision, path, line):
    lines = file_lines(revision, path)
    return lines[line - 1].rstrip("\r") if 0 < line <= len(lines) else ""


def blame_lines(revision, path, spans):
    """{line: commit} for the (start, count) spans of path at revision."""
    spans = [(s, n) for s, n in spans if n > 0]
    if not spans:
        return {}
    rng = []
    if len(spans) <= 60:
        for s, n in spans:
            rng += ["-L", f"{s},+{n}"]
    text = git("blame", "--porcelain", *rng, revision, "--", path, ok=(0, 128))
    return {int(m.group(2)): m.group(1) for m in re.finditer(r"^([0-9a-f]{40}) \d+ (\d+)", text, re.M)}


def runs(numbered):
    """Group [(line, key, text)] sorted by line into runs of consecutive lines with one key."""
    out = []
    for line, key, text in numbered:
        if out and out[-1][1] == key and out[-1][0][-1] + 1 == line:
            out[-1][0].append(line)
            out[-1][2].append(text)
        else:
            out.append(([line], key, [text]))
    return out


seen_ids = collections.Counter()


def make_id(pfx, kind, path, content):
    digest = hashlib.sha256("\0".join((kind, path, *content)).encode("utf-8", "replace")).hexdigest()[:16]
    seen_ids[(pfx, digest)] += 1
    n = seen_ids[(pfx, digest)]
    return f"{pfx}-{digest}" + (f".{n}" if n > 1 else "")


def short(text, n=90):
    text = re.sub(r"\s+", " ", text).strip()
    return text[:n]


rows = []


def add(pfx, kind, path, rng, fork_commits, upstream, ancestor, reason, content, granularity="hunk",
        disposition=PENDING, method="pending"):
    rows.append({"id": make_id(pfx, kind, path, content), "kind": kind, "class": owner_class(path), "granularity": granularity,
                 "path": path, "range": rng, "fork_commits": fork_commits or "-", "upstream": upstream or "-",
                 "ancestor": ancestor, "disposition": disposition, "reason": reason, "evidence": "-", "method": method})


in_base = set(git("rev-list", BASE).split())
in_upstream = set(git("rev-list", UP).split())
tree_up = set(git("ls-tree", "-r", "--name-only", "-z", UP).split("\0")) - {""}
tree_tip = set(git("ls-tree", "-r", "--name-only", "-z", TIP).split("\0")) - {""}
tree_fork = set(git("ls-tree", "-r", "--name-only", "-z", FORK).split("\0")) - {""}

# ---------------------------------------------------------------- upstream-dropped (T1) and platform-parallel (TP)
t1_commit_lines = collections.Counter()
platform_commits = collections.defaultdict(lambda: [0, set()])
code_commits = set()
up_tip = minus_ranges(UP, TIP)
for path in sorted(up_tip):
    hunks = up_tip[path]
    kind = path_kind(path)
    blamed = blame_lines(UP, path, hunks)
    for start, count in hunks:
        numbered = []
        for line in range(start, start + count):
            commit = blamed.get(line)
            if commit and commit not in in_base:
                numbered.append((line, commit, text_at(UP, path, line)))
        for line_run, commit, texts in runs(numbered):
            if kind == "code":
                t1_commit_lines[commit] += len(line_run)
                code_commits.add(commit)
            elif path.startswith(PLATFORM):
                platform_commits[commit][0] += len(line_run)
                platform_commits[commit][1].add(path)
            if kind != "excluded":
                add("T1", "upstream-dropped", path, f"{P['upstream_range']}:{line_run[0]}-{line_run[-1]}", "", commit[:12], "yes",
                    f"{len(line_run)} {P['upstream_range']} line(s) at: {short(texts[0])}", texts)
platform_only = {c: v for c, v in platform_commits.items() if c not in code_commits}
for commit, (n, files) in sorted(platform_only.items(), key=lambda kv: (-kv[1][0], kv[0])):
    subject = git("show", "-s", "--format=%h %s", commit).strip()
    add("TP", "platform-parallel", sorted(files)[0], "commit", "", commit[:12], "yes",
        f"{subject}: {n} dropped line(s) in {len(files)} file(s) of a removed runtime", [commit], granularity="commit")
    rows[-1]["id"] = f"TP-{commit[:12]}"

# ---------------------------------------------------------------- upstream-deletion-reverse (U2): kept_deletions.py's rule
KEPT_EMPTY = ("macos/", "dist/", "flatpak/", "snap/", "po/", "src/apprt/gtk", "src/apprt/embedded.zig",
              "include/ghostty.h", "src/main_c.zig", "src/config/CApi.zig", "src/renderer/metal/",
              "src/renderer/Metal.zig", "src/renderer/Dmabuf.zig", "src/renderer/DisplayLink.zig",
              "nix/", "pkg/gtk4-layer-shell/", "example/swift-vt-xcframework/", "test/esctest/", ".github/")
KEPT_CODE = re.compile(r"\.(zig|c|cc|cpp|h|hpp|zon)$")


def norm(line):
    s = line.strip()
    if len(s) < 12 or s.startswith("//") or re.fullmatch(r"[{}();,\s]*", s):
        return None
    return s


def kept_code_path(p):
    return (p.startswith(("src/", "pkg/", "include/")) or p == "build.zig") and KEPT_CODE.search(p) \
        and not p.startswith(KEPT_EMPTY) and "coretext" not in p.lower()


def show(revision, path):
    r = subprocess.run(["git", "--no-replace-objects", "-C", REPO, "show", f"{revision}:{path}"], stdout=subprocess.PIPE,
                       stderr=subprocess.DEVNULL)
    return r.stdout.decode("utf-8", "replace")


def counter(text):
    return collections.Counter(n for n in map(norm, text.splitlines()) if n)


def reverse_pass(old, new, result, eligible, want_commit):
    """Lines `new` removed from `old` that `result` still holds, as [(path, [(line in result, deleting commit, text)])].
    kept_deletions.py's occurrence rule; old..new is searched for the deleting commit when want_commit."""
    out = []
    names = [p for p in git("diff", "--name-only", "--no-renames", new, result).splitlines() if eligible(p)]
    for path in names:
        old_txt, new_txt, res_txt = show(old, path), show(new, path), show(result, path)
        if not old_txt or not new_txt or not res_txt:
            continue
        old_c, new_c, res_c = counter(old_txt), counter(new_txt), counter(res_txt)
        budget = {n: min(old_c[n] - new_c[n], res_c[n] - new_c[n]) for n in res_c if old_c[n] > new_c[n] and res_c[n] > new_c[n]}
        kept = []
        for number, text in plus_lines(new, result, path):
            n = norm(text)
            if n and budget.get(n, 0) > 0:
                budget[n] -= 1
                kept.append((number, n, text))
        if not kept:
            continue
        deleted_by = {}
        if want_commit:
            commit = None
            for line in git("log", "-p", "--no-merges", "--format=@@C %H", f"{old}..{new}", "--", path).splitlines():
                if line.startswith("@@C "):
                    commit = line[4:].strip()
                elif commit and line.startswith("-") and not line.startswith("---"):
                    n = norm(line[1:])
                    if n:
                        deleted_by.setdefault(n, commit)
        out.append((path, [(line, deleted_by.get(n, ""), text) for line, n, text in kept]))
    return out


u2_commit_lines = collections.Counter()
for path, kept in reverse_pass(BASE, UP, TIP, kept_code_path, True):
    for line_run, commit, texts in runs([(line, commit, text) for line, commit, text in kept if commit]):
        u2_commit_lines[commit] += len(line_run)
        add("U2", "upstream-deletion-reverse", path, f"tip:{line_run[0]}-{line_run[-1]}", "", commit[:12], "yes",
            f"{len(line_run)} line(s) upstream deleted are still at: {short(texts[0])}", texts)

# ---------------------------------------------------------------- clean-hunk (C): clean_hunks2.py's rows
clean_rows = 0
if not args.skip_clean:
    by_file = collections.defaultdict(list)
    for line in open(prefix("clean2") + "-hunks.tsv", encoding="utf-8"):
        cells = line.rstrip("\n").split("\t")
        if len(cells) >= 14:
            by_file[cells[0]].append(cells)
            clean_rows += 1
    for path in sorted(by_file):
        blamed = blame_lines(MERGE, path, [(int(c[3]), max(int(c[4]), 1)) for c in by_file[path]])
        for c in by_file[path]:
            start, plus, minus, lock, fn, cont, test, side, gov, tier, first = int(c[3]), int(c[4]), int(c[5]), c[6], c[7], c[8], c[9], c[10], c[11], c[12], c[13]
            authors = collections.Counter(blamed.get(n) for n in range(start, start + plus)) if plus else collections.Counter()
            authors.pop(None, None)
            upstream = authors.most_common(1)[0][0][:12] if authors else ""
            where = (f"{cont}." if cont else "") + fn
            reason = f"{where}: tier {tier}" + (", LOCK" if lock else "") + f"; +{plus}/-{minus}; {gov} governing entries; {short(first, 70)}"
            add("C", "clean-hunk", path, f"{MERGE[:9]}:{start}", "", upstream, "yes" if upstream else "-", reason,
                [where, first, str(plus), str(minus)],
                disposition="tier L" if tier == "L" else PENDING, method="tool" if tier == "L" else "pending")

# ---------------------------------------------------------------- fork-delta and fork-deletion-reverse (D), 3.3
# Every path the fork-side parent and the tip both hold, fork-added files included: a resolution that adapts a
# fork-only file (the Win32 runtime, a harness) drops fork lines there too. (1A's reviewed ledger has 89 of its 419
# fork-delta rows in files upstream does not have.)
shared = tree_tip & tree_fork
fork_tip = minus_ranges(FORK, TIP)
fork_origins = set(git("rev-list", FORK, "--not", UP).split())
for path in sorted(p for p in fork_tip if p in shared):
    hunks = fork_tip[path]
    blamed = blame_lines(FORK, path, hunks)
    for start, count in hunks:
        numbered = [(line, "fork", text_at(FORK, path, line)) for line in range(start, start + count)
                    if blamed.get(line) in fork_origins]
        for line_run, _, texts in runs(numbered):
            authors = sorted({blamed[n][:12] for n in line_run})
            add("D", "fork-delta", path, f"fork:{line_run[0]},{len(line_run)}", ",".join(authors), "", "-",
                f"{len(line_run)} fork line(s) the tip lacks at: {short(texts[0])}", texts)
for path, kept in reverse_pass(BASE, FORK, TIP, lambda p: p in shared, False):
    for line_run, _, texts in runs([(line, "fork", text) for line, _, text in kept]):
        add("D", "fork-deletion-reverse", path, f"tip:{line_run[0]},{len(line_run)}", "", "", "-",
            f"{len(line_run)} line(s) the fork deleted are back at: {short(texts[0])}", texts)

# ---------------------------------------------------------------- the rows must add up to the tools' own lists
problems = []


def tool_commits(name, count_col=1):
    out = {}
    for line in open(prefix(name) + "-commits.tsv", encoding="utf-8"):
        cells = line.rstrip("\n").split("\t")
        if cells and cells[0]:
            out[cells[0]] = int(cells[count_col])
    return out


drop_tool = tool_commits("drop")
mine = {c[:12]: n for c, n in t1_commit_lines.items()}
if mine != drop_tool:
    diff = sorted(set(mine.items()) ^ set(drop_tool.items()))[:4]
    problems.append(f"dropped-line pass: {len(mine)} commits here, {len(drop_tool)} in drop-commits.tsv; first differences {diff}")
kept_tool = tool_commits("kept")
mine = {c[:12]: n for c, n in u2_commit_lines.items()}
if mine != kept_tool:
    diff = sorted(set(mine.items()) ^ set(kept_tool.items()))[:4]
    problems.append(f"reverse pass: {len(mine)} commits here, {len(kept_tool)} in kept-commits.tsv; first differences {diff}")
plat_tool = {line.split("\t")[0] for line in open(prefix("drop") + "-platform.tsv", encoding="utf-8") if line.strip()}
if {c[:12] for c in platform_only} != plat_tool:
    problems.append(f"platform-parallel: {len(platform_only)} commits here, {len(plat_tool)} in drop-platform.tsv")
if not args.skip_clean:
    # the tool's own count, from what it printed, against the rows written here from its hunks file
    said = re.search(r"^clean hunks: (\d+)", open(os.path.join(PASSES, "clean2.txt"), encoding="utf-8", errors="replace").read(), re.M)
    written = sum(1 for r in rows if r["kind"] == "clean-hunk")
    if not said or int(said.group(1)) != written:
        problems.append(f"clean hunks: {written} rows here, clean_hunks2.py printed {said.group(1) if said else 'no count'}")
if problems:
    for p in problems:
        print("TOOLS-DISAGREE " + p)
    sys.exit(2)

# ---------------------------------------------------------------- evidence from the residual ledger, and prior decisions
if args.residual and os.path.exists(args.residual):
    spans = collections.defaultdict(list)  # path -> [(column, start, end, id)]
    header = None
    for line in open(args.residual, encoding="utf-8"):
        if line.startswith("#") or not line.strip():
            continue
        cells = line.rstrip("\n").split("\t")
        if header is None:
            header = cells
            continue
        r = dict(zip(header, cells))
        for column, label in ((next((h for h in header if h.endswith("_range") and h != "tip_range"), ""), P["upstream_range"]),
                              ("tip_range", "tip")):
            m = re.fullmatch(r"(\d+),(\d+)", r.get(column, ""))
            if m:
                spans[r["path"]].append((label, int(m.group(1)), int(m.group(1)) + max(int(m.group(2)), 1) - 1, r["id"]))
    for r in rows:
        m = re.fullmatch(r"(\w+):(\d+)[-,](\d+)", r["range"])
        if not m or r["kind"] in ("clean-hunk", "platform-parallel", "fork-delta"):
            continue
        label, a = m.group(1), int(m.group(2))
        hits = [i for lab, s, e, i in spans.get(r["path"], ()) if lab == label and s <= a <= e]
        if hits:
            r["evidence"] = hits[0]
carried = 0
if args.prior and os.path.exists(args.prior):
    prior, header = {}, None
    for line in open(args.prior, encoding="utf-8"):
        if line.startswith("#") or not line.strip():
            continue
        cells = line.rstrip("\n").split("\t")
        if header is None:
            header = ["ancestor" if h.startswith("ancestor") else h for h in cells]
            continue
        prior[cells[0]] = dict(zip(header, cells))
    for r in rows:
        old = prior.get(r["id"])
        if old and all(old.get(k) == r[k] for k in ("kind", "path", "fork_commits", "upstream")):
            # counted as carried only when the reviewed ledger says something the tool would not write itself
            carried += any(old.get(k) != r[k] for k in ("disposition", "reason", "evidence", "method"))
            for k in ("disposition", "reason", "evidence", "method"):
                r[k] = old[k]
    # rows a reviewer added by hand (a recorded decision, a ran-test removal) carry as they are
    generated = {r["id"] for r in rows}
    for ident, old in prior.items():
        if ident not in generated and old.get("granularity") in ("decision", "test"):
            rows.append({k: old.get(k, "-") for k in FIELDS})

order = {"fork-delta": 0, "fork-deletion-reverse": 1, "clean-hunk": 2, "upstream-dropped": 3, "upstream-deletion-reverse": 4,
         "platform-parallel": 5}
rows.sort(key=lambda r: (order.get(r["kind"], 9), r["path"], r["range"], r["id"]))
counts = collections.Counter(r["kind"] for r in rows)
head = [
    f"# Phase {P['name']} dropped-delta and dropped-line ledger, PLAN 2.2.7, 2.2.8 and 3.3. Generated by tools\\gen_dropped_delta.py.",
    f"# Merged revision {UP}; merge base {BASE}; classified tip {TIP}; fork-side parent {FORK}; merge commit {MERGE}.",
    "# Rows: " + ", ".join(f"{k} {counts[k]}" for k in sorted(counts, key=lambda k: order.get(k, 9))) + ".",
    "# id: stable key (a hash of the kind, the path and the lines' text). kind: fork-delta (fork lines the tip lacks),",
    "# fork-deletion-reverse (lines the fork deleted that are back), clean-hunk (2.2.8), upstream-dropped (2.2.7: upstream",
    "# lines the tip lacks, by the commit that last wrote them), upstream-deletion-reverse (the reverse pass), platform-parallel",
    "# (an upstream commit whose dropped lines are all in a removed runtime), and the rows a reviewer adds by hand:",
    "# a recorded decision (granularity decision) and a ran-test removal (granularity test).",
    f"# range: fork:<start>,<count> in the fork-side parent; tip:... in the tip; {P['upstream_range']}:<a>-<b> in the merged revision;",
    "# <merge>:<line> for a clean hunk. fork_commits/upstream: the commits that wrote the lines.",
    f"# {P['ancestor']}: whether the upstream witness is an ancestor of the merged revision (2.2.6).",
    "# disposition: review required until reviewed; then mapped (the fork's equivalent keeps it, named in the reason), kept,",
    "# adapted, refused (with a reason), superseded by upstream (only under 2.2.6, naming the commit), fork behaviour removed;",
    "# tier L for a listed clean hunk. method: tool, manual, reused, or pending.",
]
fields = [P["ancestor"] if f == "ancestor" else f for f in FIELDS]
content = "\n".join(head) + "\n" + "\t".join(fields) + "\n" + "".join(
    "\t".join(str(r[f]).replace("\t", " ").replace("\n", " ") for f in FIELDS) + "\n" for r in rows)
if args.check:
    existing = open(args.prior, encoding="utf-8").read() if args.prior and os.path.exists(args.prior) else None
    if existing != content:
        print("the dropped-delta ledger differs from the regenerated inventory")
        sys.exit(3)
else:
    with open(args.output, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(content)
pending = sum(1 for r in rows if r["disposition"] == PENDING or r["method"] == "pending")
print(f"{len(rows)} rows: " + ", ".join(f"{k} {counts[k]}" for k in sorted(counts, key=lambda k: order.get(k, 9)))
      + f"; {carried} carried from the reviewed ledger; {pending} require review")
print(f"review sets (the plan's tools): dropped-line commits {len(drop_tool)}, reverse-pass commits {len(kept_tool)}, "
      f"platform-parallel commits {len(plat_tool)}" + ("" if args.skip_clean else f", clean hunks {clean_rows}"))
sys.exit(1 if pending else 0)
