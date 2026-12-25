r"""r40 (round 39's Sol M1): which of the self-test's two jobs a pull request's changed files select. 1A.5 installs it as
ci/selftest_jobs.py; CI's first self-test step runs it on the list `git diff --name-only --no-renames <base>...<head>`
writes (with --no-renames a rename lists its old path and its new one, so a file moved out of a trigger still selects).
Changes to the self-test's workflow and to ci/ select both modes. Changes confined to the reviewed table and its
sidecars, the allow-list, the thread entries or the thread anchors select appending only, because that mode checks the
live table. Files under ci/ that neither mode reads (UNREAD), and test.yml, select "quick": Test's quick controls run
and neither long job does. Test runs the quick controls for every line but "none". Prints one line, "full appending",
"appending", "quick" or "none", and exits 0; exits 2 (BAD-SETUP) when it cannot read the list.
Usage: python -I selftest_jobs.py <changed-paths file>"""
import sys

APPENDING_ONLY = ("ci/lock-inventory-threads.tsv", "ci/lock-inventory-allow.txt", "ci/thread-entries.tsv",
                  "ci/thread-anchors.tsv")
SIDECAR_PREFIX = "ci/lock-inventory-threads."   # the table's sidecars: ci/lock-inventory-threads.callers.tsv
WORKFLOWS = (".github/workflows/thread-gate-selftest.yml",)
TEST_WORKFLOW = ".github/workflows/test.yml"   # it runs the quick controls; no long job reads it
# Files neither long mode reads: controls.py runs its INSTALL bundle against the frozen ci/fixture/, and the appending
# mode adds the live files APPENDING_ONLY names. Test's `checks` job runs the live residue gate, the lints, the role
# points and the soak judge's tests on every change. A new file under ci/ is not here, so it selects both modes until
# someone checks; control 899 fails when a name here is in the bundle or is one the appending mode reads.
UNREAD = frozenset("ci/" + n for n in (
    "README.md", "residue-allow.tsv",
    # the migration lints, their data and their tests
    "run_lints.py", "test_lints.py", "audit_lints.py", "lint_common.py", "lint_compiler_control.py",
    "lint_proxy_control.py", "zig017_lint.py", "win32_ident_lint.py", "zig_bindings.py", "zig_context.py",
    "zig_spans.py", "zig017-lint-baseline.txt", "win32-removed-identifiers.txt", "upstream-paths.txt",
    # the thread role points and the soak judge Test runs (the self-test installs soak_judge4.py)
    "thread_role_points.py", "test_thread_role_points.py", "soak_judge.py", "test_soak_judge.py"))


def full_reads(path):
    """True when the full run reads the path (and so the appending mode, which runs every full-mode tool, too)."""
    return path in WORKFLOWS or (path.startswith("ci/") and path not in UNREAD and not appending_only(path))


def appending_only(path):
    return path in APPENDING_ONLY or (path.startswith(SIDECAR_PREFIX) and "/" not in path[3:])


def appending_reads(path):
    return full_reads(path) or appending_only(path)


def main(argv):
    if len(argv) != 2:
        print("BAD-SETUP: usage: selftest_jobs.py <changed-paths file>")
        return 2
    try:
        with open(argv[1], encoding="utf-8") as fh:
            paths = [l_.strip() for l_ in fh if l_.strip()]
    except (OSError, UnicodeDecodeError) as e:
        print(f"BAD-SETUP: cannot read the changed-paths list ({type(e).__name__})")
        return 2
    full = any(full_reads(p) for p in paths)
    appending = any(appending_reads(p) for p in paths)
    quick = any(p in UNREAD or p == TEST_WORKFLOW for p in paths)
    print(" ".join(j for j, on in (("full", full), ("appending", appending)) if on) or ("quick" if quick else "none"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
