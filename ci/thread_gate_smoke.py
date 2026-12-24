"""Exercise the installed and scratch self-test layouts under the fast Test gate."""
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys
from unittest.mock import Mock, patch


def check_overlay(work):
    """A dangling link is listed by walk but fails the tracked path's existence check."""
    import zig_sources

    # Model the directory entry without requiring Windows symlink privileges.
    with patch.object(zig_sources, "_revision", return_value={"worker.zig": "tracked"}), \
            patch("os.walk", return_value=[(work, [], ["worker.zig"])]):
        texts = zig_sources.read_sources(work, "HEAD", work, match_tracked=True)
        assert texts["worker.zig"] == "tracked"


def check_inventory_failure(ci, work):
    """Consumers must distinguish a completed empty inventory from a failed run."""
    env = {k: v for k, v in os.environ.items() if not k.upper().startswith("GIT_")}

    def run(*args, check=True):
        return subprocess.run(args, env=env, capture_output=True, check=check)

    repo = work / "empty"
    run("git", "init", "-q", repo)
    tree = run("git", "-C", repo, "write-tree").stdout.decode().strip()
    rev = "rev"  # Also the first column of the inventory header.
    run("git", "-C", repo, "update-ref", "refs/tags/" + rev, tree)
    prefix, table = work / "inv", work / "table.tsv"
    side = work / "table.callers.tsv"
    table.write_bytes(b"# empty\n")
    inv = (sys.executable, "-I", ci / "lock_inventory20.py")
    gate = (sys.executable, "-I", ci / "thread_gate15.py")
    args = (repo, rev, "fork", table, prefix)
    chains, anchors = work / "chains.tsv", work / "anchors.tsv"
    anchors.write_bytes(b"")
    bind = (sys.executable, "-I", ci / "bindcheck41.py", repo, prefix, "--astdump", work / "unused")
    missing = run(*bind, check=False)
    assert missing.returncode == 1 and b"No inventory result" in missing.stderr
    commands = ((*gate, "approve", *args), (*gate, "chains", *args, chains, anchors),
                (*gate, "sites", repo, rev, prefix), bind)
    check = (*gate, "check", repo, rev, "fork", table, "-", prefix, "-", anchors)
    run(*inv, repo, prefix, table, rev)
    for cmd in (*commands, check):
        run(*cmd)  # All five accept a completed inventory with zero sites.
    assert side.is_file() and chains.is_file()
    # A failure before source loading must also invalidate the result.
    failed = run(*inv, repo, prefix, work / "missing.tsv", rev, check=False)
    assert failed.returncode and b"UNREADABLE-SOURCE" in (work / "inv-summary.tsv").read_bytes()
    run(*inv, repo, prefix, table, rev)
    for path in (table, side, chains):
        path.write_bytes(b"# unchanged")
    (work / "inv-sites.tsv").write_bytes(b"old\n")
    failed = run(*inv, work / "absent", prefix, table, rev, check=False)
    assert failed.returncode == 2 and not (work / "inv-sites.tsv").read_bytes()
    assert not (work / "inv-tokens.tsv").read_bytes()

    def assert_incomplete():
        for cmd in commands:
            refused = run(*cmd, check=False)
            assert refused.returncode == 1 and b"No inventory result" in refused.stderr
        refused = run(*check, check=False)
        assert refused.returncode == 1 and b"RESULT FAIL" in refused.stdout
        assert table.read_bytes() == side.read_bytes() == chains.read_bytes() == b"# unchanged"

    assert_incomplete()
    summary = work / "inv-summary.tsv"
    real_open = open

    def fail_write(path, mode="r", *rest, **kw):
        # The staged summary must be created exclusively, so it fails only in "x" mode.
        hit = mode == ("x" if target == ".tmp" else "w") and str(path).endswith(target)
        if hit and target == "-carriers.tsv":
            raise fault  # An inventory with no sites writes nothing to the last data file.
        f = real_open(path, mode, *rest, **kw)
        if hit:
            f.write("rev\t0\t0\t0")
            f.write = Mock(side_effect=fault)
        return f

    # Stop partway through a data file, at the last one, and partway through the
    # staged summary, each after a healthy run.
    for target in ("-tokens.tsv", "-carriers.tsv", ".tmp"):
        fault = OSError(f"injected write failure in {target}")
        run(*inv, repo, prefix, table, rev)
        with patch.dict(os.environ, env, clear=True), patch.object(sys, "path", sys.path[:]), \
                patch.object(sys, "argv", list(map(str, (inv[-1], repo, prefix, table, rev)))), \
                patch("builtins.open", fail_write):
            try:
                runpy.run_path(str(inv[-1]))
            except (OSError, SystemExit) as exc:
                # An untriggered fault must not let sys.exit(0) end the smoke test early.
                assert exc is fault
            else:
                sys.exit("expected an inventory write failure")
        assert b"UNREADABLE-SOURCE" in summary.read_bytes()
        assert not list(work.glob(".summary-*.tmp"))
        assert_incomplete()

    # Reject a torn summary left by a previous version, including a bad later row.
    run(*inv, repo, prefix, table, rev)
    with summary.open("ab") as f:
        f.write(b"other\t0\t0\t0")
    assert_incomplete()

    import zig_sources
    for sep in "\t\r\n":
        with patch.object(zig_sources, "_revision", return_value={f"src/a{sep}b.zig": ""}), patch("builtins.print"):
            try:
                zig_sources.read_sources(work, "HEAD")
            except SystemExit as err:
                assert err.code == 2
            else:
                sys.exit("accepted an ambiguous TSV path")


def check_dump_reader(work):
    """Check both ways of reading a dump, including cleanup while unwinding on Windows."""
    import zigast

    path = work / "short-dump.txt"
    body = b"astdump 3 current 0.17.1\nF a\nP 0\nE\nF b\nR\nE\n"
    path.write_bytes(body)
    with zigast.ordered_dump(path, ["a", "b"]) as (_, files):
        assert next(files).parsed
    path.unlink()   # stopped before the second file

    path.write_bytes(body + b"F a\nR\nE\n")
    with zigast.ordered_dump(path, ["b", "absent", "a"]) as (_, files):
        b, missing, a = files
        assert b.unreadable and missing is None and a.unreadable

    class Interrupted(zigast.Dump):
        def update(self, records):
            next(records)
            raise InterruptedError

    # Interrupt the fallback while it builds its mapping. Try to unlink
    # before the traceback releases its reference to the suspended reader.
    with patch.object(zigast, "Dump", Interrupted):
        try:
            with zigast.ordered_dump(path, ["b", "a"]):
                sys.exit("expected an interruption while reading the dump")
        except InterruptedError:
            path.unlink()


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: python -I ci/thread_gate_smoke.py <fresh-work-directory>")
    ci = Path(__file__).resolve().parent
    work = Path(sys.argv[1]).resolve()
    tools, draft = work / "scratch/tools", work / "scratch/ci-draft"
    work.mkdir(parents=True)
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(ci))
    check_overlay(work)
    check_inventory_failure(ci, work)
    check_dump_reader(work)
    tools.mkdir(parents=True)
    draft.mkdir()
    for path in (*ci.glob("*.py"), ci / "astdump.zig"):
        shutil.copyfile(path, tools / path.name)
    shutil.copytree(ci / "fixture", draft / "fixture")
    for name in ("role-runs.tsv", "lock-inventory-threads.tsv"):
        shutil.copyfile(ci / name, draft / name)

    for label, layout in (("installed", ci), ("scratch", tools)):
        for mode, args in (
            ("layout", ["--check-layout"]),
            ("quick controls", ["--quick", str(ci.parent), str(work / label)]),
        ):
            print(f"{label} {mode}", flush=True)
            result = subprocess.run([sys.executable, "-I", str(layout / "controls.py"), *args],
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    encoding="utf-8", errors="replace")
            for line in result.stdout.splitlines():
                if re.fullmatch(r"RESULT (?:PASS|FAIL) \(\d+ failures\)", line) or re.fullmatch(
                        r"\d+ of \d+ as expected|\d+-[a-zA-Z0-9-]+: .*; (?:AS EXPECTED|UNEXPECTED)", line):
                    print(line, flush=True)
            if result.returncode:
                print(f"{label} {mode} failed with exit {result.returncode}", flush=True)
                return result.returncode
    return 0


if __name__ == "__main__":
    sys.exit(main())
