#!/usr/bin/env python3
"""Content-addressed source mtime helper for SwiftPM CI build caches.

`actions/checkout` assigns the current wall-clock mtime to every checked-out
source file, which forces SwiftPM / swift-driver to recompile all local targets
even when a restored `.build` cache already has up-to-date object files.

Before saving `.build`, `record` writes a JSON manifest inside `.build/`
(`.build/.ci-source-mtimes.json`) alongside the compiled objects, mapping each
tracked file under `<package_dir>` to `[git_blob_sha, mtime_ns]`. Because the
manifest lives inside the `.build/` cache archive itself, any restored cache
(whether an exact key hit or a `restore-keys` fallback) is always paired with
its own co-saved manifest and can never pair stale objects with a mismatched
manifest. After restoring `.build`, `restore` compares each tracked file's
current `git_blob_sha` against that co-saved manifest and restores the recorded
`mtime_ns` ONLY when the content matches byte-for-byte (and the working-tree
file is clean). Any modified, added, or untracked file keeps its fresh checkout
mtime so SwiftPM recompiles it.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path


def git_tracked_blobs(repo_root: Path, package_rel: str) -> dict[str, str]:
    """Return {repo_relative_path: git_blob_sha} for tracked files under package_rel."""
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "ls-tree", "-r", "-z", "HEAD", "--", package_rel],
        check=True,
        capture_output=True,
    )
    blobs: dict[str, str] = {}
    for entry in proc.stdout.split(b"\0"):
        if not entry:
            continue
        meta, _, rel_bytes = entry.partition(b"\t")
        if not rel_bytes:
            continue
        parts = meta.decode("ascii", errors="replace").split()
        if len(parts) >= 3 and parts[1] == "blob":
            blobs[rel_bytes.decode("utf-8", errors="surrogateescape")] = parts[2]
    return blobs


def git_dirty_paths(repo_root: Path, package_rel: str) -> set[str]:
    """Return repo-relative paths under package_rel that differ from HEAD."""
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "status", "--porcelain", "-z", "--", package_rel],
        check=True,
        capture_output=True,
    )
    dirty: set[str] = set()
    entries = proc.stdout.split(b"\0")
    i = 0
    while i < len(entries):
        entry = entries[i]
        i += 1
        if len(entry) < 4:
            continue
        status = entry[:2]
        path = entry[3:].decode("utf-8", errors="surrogateescape")
        dirty.add(path)
        if status[:1] in (b"R", b"C") or status[1:2] in (b"R", b"C"):
            if i < len(entries):
                dirty.add(entries[i].decode("utf-8", errors="surrogateescape"))
                i += 1
    return dirty


def resolve_repo_root(package_dir: Path) -> tuple[Path, str]:
    proc = subprocess.run(
        ["git", "-C", str(package_dir), "rev-parse", "--show-toplevel"],
        check=True,
        capture_output=True,
        text=True,
    )
    repo_root = Path(proc.stdout.strip()).resolve()
    rel = package_dir.resolve().relative_to(repo_root).as_posix()
    return repo_root, rel


def record(package_dir: Path, manifest_path: Path) -> int:
    repo_root, package_rel = resolve_repo_root(package_dir)
    blobs = git_tracked_blobs(repo_root, package_rel)
    dirty = git_dirty_paths(repo_root, package_rel)
    entries: dict[str, list[object]] = {}
    for rel, blob_sha in blobs.items():
        if rel in dirty:
            continue
        full = repo_root / rel
        if not full.is_file() or full.is_symlink():
            continue
        st = full.stat()
        entries[rel] = [blob_sha, st.st_mtime_ns]
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = manifest_path.with_suffix(manifest_path.suffix + ".tmp")
    tmp.write_text(json.dumps({"version": 1, "files": entries}, sort_keys=True), encoding="utf-8")
    os.replace(tmp, manifest_path)
    print(f"ci-spm-mtime-cache: recorded {len(entries)} tracked file mtimes to {manifest_path}")
    return 0


def restore(package_dir: Path, manifest_path: Path) -> int:
    if not manifest_path.is_file():
        print(f"ci-spm-mtime-cache: no manifest at {manifest_path}, skipping restore")
        return 0
    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
        recorded = data.get("files", {}) if isinstance(data, dict) else {}
        if not isinstance(recorded, dict):
            raise ValueError("manifest files field is not a dict")
    except Exception as exc:
        print(f"ci-spm-mtime-cache: ignoring unreadable manifest ({exc})")
        return 0

    repo_root, package_rel = resolve_repo_root(package_dir)
    blobs = git_tracked_blobs(repo_root, package_rel)
    dirty = git_dirty_paths(repo_root, package_rel)
    restored = 0
    changed = 0
    for rel, blob_sha in blobs.items():
        if rel in dirty:
            changed += 1
            continue
        rec = recorded.get(rel)
        if not isinstance(rec, list) or len(rec) != 2 or rec[0] != blob_sha or not isinstance(rec[1], int):
            changed += 1
            continue
        full = repo_root / rel
        if not full.is_file() or full.is_symlink():
            continue
        os.utime(full, ns=(rec[1], rec[1]))
        restored += 1
    print(
        f"ci-spm-mtime-cache: restored {restored}/{len(blobs)} unchanged file mtimes "
        f"({changed} changed/new)"
    )
    return 0


def main(argv: list[str]) -> int:
    if len(argv) != 4 or argv[1] not in ("record", "restore"):
        print("usage: ci-spm-mtime-cache.py <record|restore> <package_dir> <manifest_path>", file=sys.stderr)
        return 2
    action = argv[1]
    package_dir = Path(argv[2])
    manifest_path = Path(argv[3])
    if action == "record":
        return record(package_dir, manifest_path)
    return restore(package_dir, manifest_path)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
