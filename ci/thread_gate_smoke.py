"""Exercise the installed and scratch self-test layouts under the fast Test gate."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
from unittest.mock import patch


def check_overlay(work):
    """A dangling link is listed by walk but fails the tracked path's existence check."""
    import zig_sources

    # Model the directory entry without requiring Windows symlink privileges.
    with patch.object(zig_sources, "_revision", return_value={"worker.zig": "tracked"}), \
            patch("os.walk", return_value=[(work, [], ["worker.zig"])]):
        texts = zig_sources.read_sources(work, "HEAD", work, match_tracked=True)
        assert texts["worker.zig"] == "tracked"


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
