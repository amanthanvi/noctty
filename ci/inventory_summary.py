"""Read the counts and failure diagnostics published by the lock inventory."""

COUNTS = ("acquisitions", "relocks", "handoff_internal", "live", "never", "multi", "unclassified",
          "carriers", "unreviewed", "inline_flagged", "test_sites", "same_name")
SUMMARY_HEADER = "rev\t" + "\t".join(COUNTS) + "\n"


def read_summary(prefix):
    """Accept results only if the entire summary is complete, even for multiple revisions."""
    result, failures = {}, []
    try:
        with open(prefix + "-summary.tsv", encoding="utf-8") as rows:
            if rows.readline() != SUMMARY_HEADER:  # A ref itself can be named "rev".
                return {}, []
            for line in rows:
                if line.startswith(("# UNREADABLE-", "# QUOTED-TOKEN-COLLISION", "# TOOL-ERROR")):
                    failures.append(line[2:].rstrip("\n"))
                    continue
                rev, *fields = line.rstrip("\n").split("\t")
                if not line.endswith("\n") or not rev or rev in result or len(fields) != len(COUNTS):
                    return {}, []
                if not all(f.isascii() and f.isdecimal() for f in fields):
                    return {}, []
                result[rev] = dict(zip(COUNTS, map(int, fields)))
    except (OSError, ValueError):
        return {}, []
    return ({}, failures) if failures else (result, [])
