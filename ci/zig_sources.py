"""Read the Zig sources used by the thread checks, in tree order."""
import io
import os
import subprocess
import sys


def _revision(repo, rev, skip):
    # Use object IDs from one tree listing. Re-resolving rev once per file
    # took hundreds of Git processes and could mix two revisions of a branch.
    def git(*args, data=None):
        return subprocess.run(["git", "-C", repo, *args], input=data, capture_output=True, check=True).stdout

    files = {}
    for entry in git("ls-tree", "-rz", rev, "--", "src").split(b"\0"):
        if not entry.endswith(b".zig"):
            continue
        meta, path = entry.split(b"\t", 1)
        name = path.decode("utf-8")
        if not skip or not skip.search(name):
            files[name] = meta.split()[2]

    # The payload may contain arbitrary bytes, including newlines. Check
    # the object and framing before handing any source to a checker.
    batch = io.BytesIO(git("cat-file", "--batch", data=b"".join(oid + b"\n" for oid in files.values())))
    texts = {}
    for name, oid in files.items():
        header = batch.readline().split()
        if len(header) != 3 or header[:2] != [oid, b"blob"]:
            raise ValueError("expected a Git blob")
        texts[name] = batch.read(int(header[2])).decode("utf-8", "replace")
        if batch.read(1) != b"\n":
            raise ValueError("truncated Git blob")
    return texts


def read_sources(repo, rev, overlay=None, skip=None, *, match_tracked=False):
    """Read src at rev (None for a working tree), then apply all overlay files."""
    def read_dir(base, root, tracked=()):
        # The inventory and gate look up tracked names through the filesystem
        # (e.g. worker.ZIG can replace worker.zig on Windows). The role checker
        # only applies the exact names returned by the walk.
        paths = {}
        for name in tracked:
            path = os.path.join(base, name)
            if os.path.exists(path):
                paths[name] = path
        for directory, _, names in os.walk(root):
            for name in names:
                if name.endswith(".zig"):
                    path = os.path.join(directory, name)
                    relative = os.path.relpath(path, base).replace("\\", "/")
                    # Tracked paths were resolved above. A dangling link
                    # listed by walk must not displace the Git blob.
                    if relative not in tracked:
                        paths[relative] = path
        for name, path in paths.items():
            with open(path, encoding="utf-8") as f:
                texts[name] = f.read()

    try:
        if rev is None:
            texts = {}
            read_dir(repo, os.path.join(repo, "src"))
        else:
            texts = _revision(repo, rev, skip)
        if overlay:
            read_dir(overlay, overlay, texts if match_tracked else ())
    except (OSError, subprocess.CalledProcessError, ValueError) as err:
        print(f"ERROR reading Zig sources ({type(err).__name__})")
        sys.exit(2)
    # The inventory writes these paths verbatim in tab-separated rows.
    if any("\t" in p or "\r" in p or "\n" in p for p in texts):
        print("ERROR Zig source path contains a tab or line break")
        sys.exit(2)
    return texts
