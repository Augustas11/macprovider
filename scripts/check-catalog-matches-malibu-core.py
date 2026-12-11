#!/usr/bin/env python3
"""Fail unless this repo's catalog copy is byte-identical to malibu-core.

MalibuAI/malibu-core is the single owner of the signed autotune catalog: it
cuts, signs, renews and ships every catalog release. The CLI release here
still bakes a copy of that catalog (phase3-binary/catalog/autotune and
phase3-binary/dist/static), so this check ties the copy to one malibu-core
commit:

  phase3-binary/catalog/malibu-core-source.txt   one 40-hex malibu-core sha

The check fetches exactly that commit (a shallow fetch by sha) and compares,
recursively and byte for byte:

  phase3-binary/catalog/autotune  <->  catalog/autotune
  phase3-binary/dist/static       <->  catalog/static

Before the fetch it proves the sha is on malibu-core main through the GitHub
compare API (compare/main...<sha> must report "behind" or "identical", with the
sha as the merge base), so a commit from an unmerged branch cannot be pinned.

It fails closed on a missing or malformed sha, a sha not on main, any API error
or unexpected answer, a fetch failure, any byte or executable-bit difference, a
symlink on either side, and any file present on one side only, except the
paths listed in EXCLUDED below.

To update the copy, copy both trees from a malibu-core commit on main and
write that commit's sha into malibu-core-source.txt in the same PR.

The source repository defaults to https://github.com/MalibuAI/malibu-core;
MALIBU_CORE_REPO_URL (or --repo-url) overrides it. The API base defaults to
https://api.github.com/repos/MalibuAI/malibu-core; MALIBU_CORE_API_URL (or
--api-url) overrides it, and a file:// base reads
<base>/compare/main...<sha>.json instead. The hermetic test uses both to stay
offline. GITHUB_TOKEN, when set, is sent as a Bearer token, and only to
https://api.github.com/; redirects are refused, so it is never forwarded.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import stat
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_REPO_URL = "https://github.com/MalibuAI/malibu-core"
DEFAULT_API_URL = "https://api.github.com/repos/MalibuAI/malibu-core"
GITHUB_API_ORIGIN = "https://api.github.com/"
ON_MAIN_STATUSES = {"behind", "identical"}
SOURCE_FILE = "phase3-binary/catalog/malibu-core-source.txt"
SHA_RE = re.compile(r"[0-9a-f]{40}")

# (path in this repo, path in malibu-core)
PAIRS = (
    ("phase3-binary/catalog/autotune", "catalog/autotune"),
    ("phase3-binary/dist/static", "catalog/static"),
)

# Paths allowed on one side only, relative to the pair's malibu-core path
# ("core") or this repo's path ("apple"). A trailing slash covers a directory.
# Every entry needs a reason; keep this list as short as possible.
EXCLUDED = {
    ("catalog/autotune", "core"): {
        # Pinned Package.resolved copies malibu-core binds into its own release
        # tooling. The CLI never reads them and the release here does not bake
        # them.
        "bound-release-package-resolved/",
    },
}


class CheckError(Exception):
    pass


def read_sha(root: pathlib.Path) -> str:
    path = root / SOURCE_FILE
    try:
        text = path.read_text(encoding="ascii")
    except (OSError, UnicodeDecodeError) as exc:
        raise CheckError(f"cannot read {SOURCE_FILE}: {exc}") from exc
    if text.endswith("\n"):
        text = text[:-1]
    if not SHA_RE.fullmatch(text):
        raise CheckError(f"{SOURCE_FILE} must hold exactly one 40-hex lowercase malibu-core commit sha")
    return text


class _RefuseRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise CheckError(f"GitHub API answered with a redirect ({code}); refusing to follow it")


def _compare_payload(api_url: str, sha: str) -> bytes:
    base = api_url.rstrip("/")
    scheme = urllib.parse.urlsplit(base).scheme
    if scheme == "file":
        path = urllib.request.url2pathname(urllib.parse.urlsplit(f"{base}/compare/main...{sha}.json").path)
        try:
            return pathlib.Path(path).read_bytes()
        except OSError as exc:
            raise CheckError(f"cannot read the compare answer for {sha}: {exc}") from exc
    if scheme != "https":
        raise CheckError(f"API base must be https:// or file://, not {api_url!r}")
    url = f"{base}/compare/main...{sha}"
    request = urllib.request.Request(url, headers={
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "check-catalog-matches-malibu-core",
    })
    token = os.environ.get("GITHUB_TOKEN", "")
    if token and url.startswith(GITHUB_API_ORIGIN):
        # Unredirected: urllib never copies it to a redirect target (and
        # redirects are refused below anyway).
        request.add_unredirected_header("Authorization", f"Bearer {token}")
    opener = urllib.request.build_opener(_RefuseRedirects)
    try:
        with opener.open(request, timeout=30) as response:
            if response.status != 200:
                raise CheckError(f"GitHub compare API answered HTTP {response.status}")
            return response.read()
    except urllib.error.HTTPError as exc:
        raise CheckError(f"GitHub compare API answered HTTP {exc.code} for {sha}") from exc
    except (urllib.error.URLError, OSError) as exc:
        raise CheckError(f"GitHub compare API request failed: {exc}") from exc


def require_on_main(api_url: str, sha: str) -> str:
    """Prove sha is on malibu-core main; return the compare status."""
    raw = _compare_payload(api_url, sha)
    try:
        answer = json.loads(raw)
    except (ValueError, UnicodeDecodeError) as exc:
        raise CheckError(f"compare answer for {sha} is not JSON") from exc
    if not isinstance(answer, dict):
        raise CheckError(f"compare answer for {sha} is not a JSON object")
    status = answer.get("status")
    if status not in ON_MAIN_STATUSES:
        raise CheckError(f"malibu-core {sha} is not on main (compare main...{sha} status {status!r}, "
                         f"want one of {sorted(ON_MAIN_STATUSES)})")
    merge_base = answer.get("merge_base_commit")
    if not isinstance(merge_base, dict) or merge_base.get("sha") != sha:
        raise CheckError(f"compare main...{sha} does not name {sha} as the merge base")
    return status


def git(*args: str, cwd: pathlib.Path) -> subprocess.CompletedProcess:
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0", GIT_CONFIG_NOSYSTEM="1")
    return subprocess.run(["git", *args], cwd=cwd, env=env, capture_output=True)


def fetch_core_trees(repo_url: str, sha: str, work: pathlib.Path) -> pathlib.Path:
    repo = work / "repo"
    repo.mkdir()
    for args in (("init", "-q"), ("fetch", "-q", "--no-tags", "--depth", "1", repo_url, sha)):
        result = git(*args, cwd=repo)
        if result.returncode != 0:
            detail = result.stderr.decode("utf-8", "replace").strip()
            raise CheckError(f"git {args[0]} of malibu-core {sha} failed: {detail}")
    got = git("rev-parse", "--verify", "FETCH_HEAD^{commit}", cwd=repo)
    if got.returncode != 0 or got.stdout.decode().strip() != sha:
        raise CheckError(f"fetched commit is not {sha}")
    archive = work / "core.tar"
    core_paths = [core for _, core in PAIRS]
    result = git("archive", "--format=tar", "-o", str(archive), sha, *core_paths, cwd=repo)
    if result.returncode != 0:
        detail = result.stderr.decode("utf-8", "replace").strip()
        raise CheckError(f"malibu-core {sha} does not hold {' and '.join(core_paths)}: {detail}")
    out = work / "core"
    out.mkdir()
    with tarfile.open(archive) as tar:
        for member in tar.getmembers():
            name = pathlib.PurePosixPath(member.name)
            if name.is_absolute() or ".." in name.parts:
                raise CheckError(f"unsafe path in malibu-core archive: {member.name}")
        if hasattr(tarfile, "data_filter"):
            tar.extractall(out, filter="tar")
        else:
            tar.extractall(out)
    return out


def list_tree(base: pathlib.Path, side: str) -> dict[str, pathlib.Path]:
    """Map relative posix path -> file, refusing anything but regular files."""
    if not base.is_dir() or base.is_symlink():
        raise CheckError(f"{side} tree {base.name} is missing or not a directory")
    files: dict[str, pathlib.Path] = {}
    for dirpath, dirnames, filenames in os.walk(base):
        for name in dirnames + filenames:
            path = pathlib.Path(dirpath) / name
            mode = path.lstat().st_mode
            rel = path.relative_to(base).as_posix()
            if stat.S_ISLNK(mode):
                raise CheckError(f"{side}: symlink not allowed in the catalog: {rel}")
            if name in filenames:
                if not stat.S_ISREG(mode):
                    raise CheckError(f"{side}: not a regular file: {rel}")
                files[rel] = path
    return files


def excluded(rel: str, entries: set[str]) -> bool:
    return any(rel == e or (e.endswith("/") and rel.startswith(e)) for e in entries)


def compare(root: pathlib.Path, core_root: pathlib.Path) -> list[str]:
    problems: list[str] = []
    for apple_rel, core_rel in PAIRS:
        apple = list_tree(root / apple_rel, "malibu-apple")
        core = list_tree(core_root / core_rel, "malibu-core")
        core_only_ok = EXCLUDED.get((core_rel, "core"), set())
        apple_only_ok = EXCLUDED.get((core_rel, "apple"), set())
        for rel in sorted(set(core) - set(apple)):
            if not excluded(rel, core_only_ok):
                problems.append(f"only in malibu-core {core_rel}: {rel}")
        for rel in sorted(set(apple) - set(core)):
            if not excluded(rel, apple_only_ok):
                problems.append(f"only in {apple_rel}: {rel}")
        for rel in sorted(set(apple) & set(core)):
            a, c = apple[rel], core[rel]
            if a.read_bytes() != c.read_bytes():
                problems.append(f"differs: {apple_rel}/{rel} vs malibu-core {core_rel}/{rel}")
            elif bool(a.stat().st_mode & 0o111) != bool(c.stat().st_mode & 0o111):
                problems.append(f"executable bit differs: {apple_rel}/{rel}")
    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=pathlib.Path, default=ROOT, help="repository root to check")
    parser.add_argument("--repo-url", default=os.environ.get("MALIBU_CORE_REPO_URL") or DEFAULT_REPO_URL)
    parser.add_argument("--api-url", default=os.environ.get("MALIBU_CORE_API_URL") or DEFAULT_API_URL)
    args = parser.parse_args(argv)
    root = args.root.resolve()
    try:
        sha = read_sha(root)
        status = require_on_main(args.api_url, sha)
        with tempfile.TemporaryDirectory(prefix="malibu-core-catalog.") as tmp:
            core_root = fetch_core_trees(args.repo_url, sha, pathlib.Path(tmp))
            problems = compare(root, core_root)
    except CheckError as exc:
        print(f"check-catalog-matches-malibu-core: FAIL: {exc}", file=sys.stderr)
        return 1
    if problems:
        for line in problems:
            print(f"check-catalog-matches-malibu-core: {line}", file=sys.stderr)
        print(
            f"check-catalog-matches-malibu-core: FAIL: the catalog copy does not match malibu-core {sha}; "
            "catalog changes land in MalibuAI/malibu-core first, then copy both trees and the sha here",
            file=sys.stderr,
        )
        return 1
    print(f"check-catalog-matches-malibu-core: OK: catalog copy matches malibu-core {sha} "
          f"(on main: compare status {status})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
