"""Clean upstream hunks in EVERY conflicted file, tiered by the r8 rule (V1, V4 Low).

Usage: python -I clean_hunks2.py <repo> <merge-commit> <status-before.txt> <fork-rev> <out-prefix> [<stone-rev>]

Same detection as tools/clean_hunks.py: conflict regions are the new-side ranges of
`git show --remerge-diff -U0 <merge> -- <file>`; upstream hunks are those of
`git diff -U0 <merge>^1 <merge> -- <file>`; a hunk touching no region (1-line tolerance) is clean.
Covers every content-conflicted file (UU/AA). Set R1 = class 1 or 2 (tools/classify_owner.py) or on
the exception list (§2.3); R2 = every other conflicted file.

Tiers (r8):
  A  the hunk takes, releases or yields a mutex, or states a held-mutex precondition (any file);
  S  every other hunk in an R1 file: read individually against its governing entries;
  G  a non-lock hunk in an R2 file that a log entry governs (below), or whose scope is uncertain
     (top level or a test) in a file that any entry governs;
  L  the remaining R2 hunks: listed, covered by the corpus, the ran-test floor and the replay tests.
Governing entries (Self-Correction Log "- YYYY-MM-DD" bullets at <fork-rev>) for a hunk: entries
naming the file (basename or path), a type the file declares (`const Name = struct|union|enum|opaque`,
and the file stem when it is a type file such as Screen.zig), the qualified `Container.fn`, or the
bare function name in an entry that also names the file, its container or a declared type. No
common-name filter. A doc comment (`///`) at the head of a hunk is credited to the declaration
that follows it.
Writes <out-prefix>-hunks.tsv: file, class, set, start, +lines, -lines, lock, fn, container, test,
side, governing count, tier, first changed line.
"""
import collections
import os
import re
import subprocess
import sys

repo, merge, status_path, fork, out = sys.argv[1:6]
stone = sys.argv[6] if len(sys.argv) > 6 else None


def git(*a):
    return subprocess.run(["git", "-C", repo, *a], capture_output=True).stdout.decode("utf-8", "replace")


here = os.path.dirname(os.path.abspath(__file__))
ns = {}
exec(open(os.path.join(here, "classify_owner.py"), encoding="utf-8").read().split("rows = [l.rstrip")[0], ns)
cls = ns["cls"]

EXCEPTIONS = re.compile(r"^(src/terminal/Screen\.zig|src/terminal/formatter\.zig|src/renderer/d3d11/RenderPass\.zig|"
                        r"src/font/|src/terminal/kitty/graphics_[a-z_]+\.zig|src/terminal/search/(terminal|Thread|pattern|query_search)\.zig|"
                        r"src/apprt/win32_program_status\.zig|src/cli/new_tab\.zig|pkg/wuffs/src/zlib\.zig|src/crash/sentry\.zig|"
                        r"\.github/workflows/test\.yml|src/termio/(Exec|stream_handler)\.zig|src/Surface\.zig)")
LOCK = re.compile(r"\.(lock|unlock|tryLock|lockUncancelable|lockShared|unlockShared)\(|lockDemand|unlockDemand|yieldToDemand")
HELD = re.compile(r"(?i)(mutex|lock)\s+(must\s+be|is|be)\s+held|with\s+the\s+[\w\s]*?(mutex|lock)\s+held|"
                  r"(caller|callers)\s+(must\s+)?(hold|own)|requires?\s+the\s+[\w\s]*?(mutex|lock)|"
                  r"must\s+(not\s+)?be\s+called\s+with|holding\s+the\s+[\w\s]*?(mutex|lock)|(mutex|lock)\s+held")
DECL = re.compile(r"^(\s*)(?:pub\s+)?(?:inline\s+|export\s+)?(?:fn\s+(\w+)\(|(?:const|var)\s+(\w+)\s*[:=])")
TYPE = re.compile(r"^\s*(?:pub\s+)?const\s+([A-Z]\w*)\s*=\s*(?:extern\s+|packed\s+)?(?:struct|union|enum|opaque)\b")


def ranges(diff_text):
    out = []
    for l in diff_text.splitlines():
        m = re.match(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@", l)
        if m:
            out.append((int(m.group(1)), int(m.group(2) if m.group(2) is not None else "1")))
    return out


def hunks(diff_text):
    hs, cur = [], None
    for l in diff_text.splitlines():
        m = re.match(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@", l)
        if m:
            cur = {"start": int(m.group(1)), "n": int(m.group(2) if m.group(2) is not None else "1"), "add": [], "rem": []}
            hs.append(cur)
        elif cur is not None and l.startswith("+") and not l.startswith("+++"):
            cur["add"].append(l[1:])
        elif cur is not None and l.startswith("-") and not l.startswith("---"):
            cur["rem"].append(l[1:])
    return hs


entries = []
for f in git("ls-tree", "-r", "--name-only", fork, "--", "docs/agents/log").splitlines():
    if not f.endswith(".md"):
        continue
    cur = None
    for l in git("show", f"{fork}:{f}").splitlines():
        m = re.match(r"^- (20\d\d-\d\d-\d\d)", l)
        if m:
            cur = [f"{os.path.basename(f)} {m.group(1)}", l]
            entries.append(cur)
        elif cur is not None and (l.startswith("  ") or not l.strip()):
            cur.append(l)
        else:
            cur = None
entries = [(e[0], "\n".join(e[1:])) for e in entries]


def scope(lines, start, h):
    """(function, container, in_test). A leading doc comment is credited to the next declaration."""
    changed = [x for x in (h["add"] or h["rem"]) if x.strip()]
    if changed and changed[0].lstrip().startswith("///"):
        for i in range(max(start - 1, 0), min(len(lines), start + 80)):
            m = DECL.match(lines[i])
            if m and not lines[i].lstrip().startswith("///"):
                return (m.group(2) or m.group(3)), container(lines, i, len(m.group(1))), False
    for i in range(min(start, len(lines)) - 1, -1, -1):
        if re.match(r"^\s*test\s+\"", lines[i]):
            return "(test)", None, True
        m = re.match(r"^(\s*)(?:pub\s+)?(?:inline\s+|export\s+)?fn\s+(\w+)\(", lines[i])
        if m:
            return m.group(2), container(lines, i, len(m.group(1))), False
    return "(top level)", None, False


def container(lines, i, indent):
    for k in range(i - 1, -1, -1):
        m = re.match(r"^(\s*)(?:pub\s+)?const\s+([A-Z]\w*)\s*=\s*(?:extern\s+|packed\s+)?(?:struct|union|enum|opaque)\b", lines[k])
        if m and len(m.group(1)) < indent:
            return m.group(2)
    return None


after_stone = set(git("rev-list", f"{stone}..{merge}^2").split()) if stone else set()


def side_of(path, h):
    if not stone or not h["add"]:
        return ""
    txt = git("blame", "--porcelain", "-L", f"{h['start']},+{max(h['n'], 1)}", merge, "--", path)
    shas = {m.group(1) for m in re.finditer(r"^([0-9a-f]{40}) \d+ \d+", txt, re.M)}
    return "after" if any(s in after_stone for s in shas) else "before"


rows = []
tot = collections.Counter()
for line in open(status_path, encoding="utf-8"):
    st, f = line[:2], line[3:].strip().strip('"')
    if st not in ("UU", "AA"):
        continue
    c = cls(f).split()[0]
    sset = "R1" if (c in ("1", "2") or EXCEPTIONS.match(f)) else "R2"
    regions = ranges(git("show", "--remerge-diff", "--format=", "-U0", merge, "--", f))
    hs = hunks(git("diff", "-U0", "--no-renames", f"{merge}^1", merge, "--", f))
    lines = git("show", f"{merge}:{f}").splitlines()
    base = os.path.basename(f)
    stem = base.rsplit(".", 1)[0]
    types = {m.group(1) for l in lines for m in [TYPE.match(l)] if m}
    if stem[:1].isupper():
        types.add(stem)
    file_alts = [re.escape(base), re.escape(f)] + [r"\b" + re.escape(x) + r"\b" for x in types]
    file_pat = re.compile("|".join(file_alts))
    file_entries = [(n, b) for n, b in entries if file_pat.search(b)]
    for h in hs:
        s, n = h["start"], h["n"]
        if any(s <= rs + max(rn, 1) and s + max(n, 1) - 1 >= rs - 1 for rs, rn in regions):
            continue
        changed = h["add"] + h["rem"]
        is_lock = any(LOCK.search(x) or HELD.search(x) for x in changed)
        fn, cont, in_test = scope(lines, s, h)
        # scope-level governance: the qualified function, the bare function in an entry that names
        # the file or a declared type, or the enclosing declared type itself
        gov = set()
        if not fn.startswith("("):
            qpat = re.compile(re.escape(f"{cont or stem}.{fn}"))
            bare = re.compile(r"\b" + re.escape(fn) + r"\b")
            cpat = re.compile(r"\b" + re.escape(cont) + r"\b") if cont else None
            for n_, b in entries:
                if qpat.search(b) or (bare.search(b) and file_pat.search(b)) or (cpat and cpat.search(b)):
                    gov.add(n_)
        uncertain = fn.startswith("(")
        if is_lock:
            tier = "A"
        elif sset == "R1":
            tier = "S"
        elif gov or (uncertain and file_entries):
            tier = "G"
        else:
            tier = "L"
        # the reviewer reads against the file-level entries too
        gov |= {n_ for n_, _ in file_entries}
        sd = side_of(f, h)
        tot[(sset, tier, sd)] += 1
        first = next((x.strip() for x in changed if x.strip()), "")
        rows.append((f, c, sset, s, len(h["add"]), len(h["rem"]), "LOCK" if is_lock else "", fn, cont or "",
                     "test" if in_test else "", sd, len(gov), tier, first[:100]))

with open(out + "-hunks.tsv", "w", encoding="utf-8", newline="\n") as fh:
    for r in rows:
        fh.write("\t".join(str(x) for x in r) + "\n")


def count(pred):
    return sum(v for k, v in tot.items() if pred(*k))


print(f"clean hunks: {len(rows)} (R1 {count(lambda s, t, d: s == 'R1')}, R2 {count(lambda s, t, d: s == 'R2')})")
for label, sel in (("all", lambda d: True), ("after stone", lambda d: d == "after")) if stone else (("all", lambda d: True),):
    a = count(lambda s, t, d: t == "A" and sel(d))
    s_ = count(lambda s, t, d: t == "S" and sel(d))
    g = count(lambda s, t, d: t == "G" and sel(d))
    l_ = count(lambda s, t, d: t == "L" and sel(d))
    a2 = count(lambda s, t, d: t == "A" and s == "R2" and sel(d))
    print(f"  {label}: A {a} (R2 {a2}); S {s_}; G {g}; L {l_}; read one by one {a + s_ + g} of {a + s_ + g + l_}")
if stone:
    print(f"  pure removals (not split by blame): {count(lambda s, t, d: d == '')}")
