#!/usr/bin/env python3
"""Publish this repository through the GitHub REST API.

Why not `git push`: on networks where `github.com:443` is unreachable but
`api.github.com` works, a normal push cannot connect. The Git Data API lets us
create blobs, a tree, a commit and a ref over HTTPS to api.github.com only.

Usage:
    python scripts/publish.py --token <PAT> [--repo openp2p-ios]
        [--visibility public|private] [--owner <user-or-org>]
        [--message "commit message"] [--trigger] [--watch]

Requires nothing beyond the Python standard library and a `git` binary (used to
list tracked files; no network access to github.com).
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures
import io
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

API = "https://api.github.com"
REPO_ROOT = Path(__file__).resolve().parent.parent


# ---------------------------------------------------------------- HTTP helpers


def request(method: str, path: str, token: str, payload=None, *, raw=False,
            accept="application/vnd.github+json", retries: int = 5):
    """One API call with backoff for GitHub's secondary rate limit."""
    url = path if path.startswith("http") else API + path
    data = None
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": accept,
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "openp2p-ios-publisher",
    }
    if payload is not None:
        data = json.dumps(payload).encode()
        headers["Content-Type"] = "application/json"

    attempt = 0
    while True:
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                body = resp.read()
                if raw:
                    return body
                if not body:
                    return None
                return json.loads(body)
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode(errors="replace")[:600]
            retryable = exc.code in (403, 429) and "rate limit" in detail.lower()
            if retryable and attempt < retries:
                wait = int(exc.headers.get("Retry-After") or 0) or min(60, 4 * (2 ** attempt))
                attempt += 1
                print(f"  rate limited, retrying in {wait}s (attempt {attempt}/{retries})")
                time.sleep(wait)
                continue
            raise RuntimeError(f"{method} {url} -> {exc.code}: {detail}") from exc


def request_optional(method: str, path: str, token: str):
    """Return None on 404, and on the 409 an empty repository answers with."""
    try:
        return request(method, path, token)
    except RuntimeError as exc:
        message = str(exc)
        if " -> 404:" in message:
            return None
        if " -> 409:" in message and "empty" in message.lower():
            return None
        raise


# ---------------------------------------------------------------- repo helpers


def whoami(token: str) -> dict:
    user = request("GET", "/user", token)
    scopes = ""
    return {"login": user["login"], "name": user.get("name") or user["login"]}


def ensure_repo(token: str, owner: str, repo: str, visibility: str, description: str) -> dict:
    existing = request_optional("GET", f"/repos/{owner}/{repo}", token)
    if existing:
        print(f"repo exists: {existing['full_name']} ({'private' if existing['private'] else 'public'})")
        return existing

    payload = {
        "name": repo,
        "description": description,
        "private": visibility == "private",
        "has_issues": True,
        "has_wiki": False,
        "auto_init": False,
    }
    me = whoami(token)
    if owner == me["login"]:
        created = request("POST", "/user/repos", token, payload)
    else:
        created = request("POST", f"/orgs/{owner}/repos", token, payload)
    print(f"created repo: {created['full_name']} ({visibility})")
    return created


# ---------------------------------------------------------------- git plumbing


EXEC_MODE = "100755"
FILE_MODE = "100644"


def tracked_files() -> list[Path]:
    """All tracked files, in git order."""
    return [path for path, _ in tracked_files_with_modes()]


def tracked_files_with_modes() -> list[tuple[Path, str]]:
    """(path, git mode) pairs.

    The mode matters: pushing everything as 100644 strips the executable bit
    from shell scripts, and CI then fails with "Permission denied".
    """
    try:
        out = subprocess.run(["git", "ls-files", "-s", "-z"], cwd=REPO_ROOT,
                             capture_output=True, check=True).stdout
        pairs: list[tuple[Path, str]] = []
        for entry in out.split(b"\0"):
            if not entry:
                continue
            meta, _, raw_path = entry.partition(b"\t")
            parts = meta.split()
            if len(parts) < 2:
                continue
            mode = parts[0].decode()
            path = raw_path.decode()
            pairs.append((REPO_ROOT / path, mode if mode.startswith("100") else FILE_MODE))
        if pairs:
            return pairs
    except (subprocess.CalledProcessError, FileNotFoundError):
        pass
    # Fallback: walk the tree, skipping the directories we never publish.
    skip = {".git", "build", "DerivedData", "Frameworks", ".tools", "__pycache__"}
    files = []
    for path in REPO_ROOT.rglob("*"):
        if not path.is_file():
            continue
        if any(part in skip for part in path.parts):
            continue
        files.append(path)
    return files


def make_blob(token: str, owner: str, repo: str, path: Path, mode: str = FILE_MODE) -> dict:
    content = path.read_bytes()
    payload = {
        "content": base64.b64encode(content).decode(),
        "encoding": "base64",
    }
    sha = request("POST", f"/repos/{owner}/{repo}/git/blobs", token, payload)["sha"]
    relative = path.relative_to(REPO_ROOT).as_posix()
    return {"path": relative, "mode": mode, "type": "blob", "sha": sha}


def mode_map() -> dict[str, str]:
    return {path.relative_to(REPO_ROOT).as_posix(): mode
            for path, mode in tracked_files_with_modes()}


def executable_paths() -> list[str]:
    return [relative for relative, mode in mode_map().items() if mode == EXEC_MODE]


def remote_head(token: str, owner: str, repo: str, branch: str) -> str | None:
    ref = request_optional("GET", f"/repos/{owner}/{repo}/git/ref/heads/{branch}", token)
    return ref["object"]["sha"] if ref else None


def bootstrap_empty_repo(token: str, owner: str, repo: str, branch: str) -> None:
    """A brand-new repository has no commits, and the Git Data API answers 409
    "Git Repository is empty" for blob creation. Seed one commit through the
    Contents API first; the tree we push next simply drops the seed file."""
    payload = {
        "message": "chore: initialise repository",
        "content": base64.b64encode(b"bootstrap\n").decode(),
    }
    try:
        request("PUT", f"/repos/{owner}/{repo}/contents/.bootstrap", token,
                dict(payload, branch=branch))
        print(f"bootstrapped empty repository on {branch}")
    except RuntimeError as exc:
        if " -> 422:" in str(exc) or " -> 409:" in str(exc):
            # Branch name not known to the repo yet: let GitHub pick the default.
            request("PUT", f"/repos/{owner}/{repo}/contents/.bootstrap", token, payload)
            print("bootstrapped empty repository on the default branch")
        else:
            raise


def local_has_commit(sha: str) -> bool:
    try:
        subprocess.run(["git", "cat-file", "-e", f"{sha}^{{commit}}"], cwd=REPO_ROOT,
                       capture_output=True, check=True)
        return True
    except (subprocess.CalledProcessError, FileNotFoundError):
        return False


def marker_path() -> Path:
    return REPO_ROOT / ".git" / "openp2p-last-published"


def read_marker() -> str | None:
    path = marker_path()
    if not path.is_file():
        return None
    value = path.read_text(encoding="utf-8").strip()
    return value if value and local_has_commit(value) else None


def write_marker(sha: str) -> None:
    try:
        marker_path().write_text(sha, encoding="utf-8")
    except OSError:
        pass


def local_head() -> str:
    return subprocess.run(["git", "rev-parse", "HEAD"], cwd=REPO_ROOT,
                          capture_output=True, check=True, text=True).stdout.strip()


def changed_paths(since: str) -> tuple[list[str], list[str]]:
    """(paths to upload, paths to delete) between `since` and HEAD."""
    out = subprocess.run(["git", "diff", "--name-status", since, "HEAD"], cwd=REPO_ROOT,
                         capture_output=True, check=True, text=True).stdout
    upload: list[str] = []
    delete: list[str] = []
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        status, paths = parts[0], parts[1:]
        if status.startswith(("R", "C")) and len(paths) == 2:
            delete.append(paths[0])
            upload.append(paths[1])
        elif status == "D":
            delete.append(paths[0])
        else:
            upload.append(paths[-1])
    return upload, delete


def push_incremental(token: str, owner: str, repo: str, branch: str, head_sha: str, message: str) -> str | None:
    """Rebuild only the changed part of the tree on top of the remote head.

    The remote head commit is usually not present locally (it was created through
    this API), so the diff base comes from a marker file recording the last local
    commit we published. That keeps request counts tiny on a flaky link without
    requiring a fetch from github.com.
    """
    base = read_marker()
    if not base:
        return None
    upload, delete = changed_paths(base)
    if not upload and not delete:
        print("nothing to publish: working tree matches the last published state")
        return head_sha

    print(f"incremental publish: {len(upload)} changed, {len(delete)} deleted")
    head_commit = request("GET", f"/repos/{owner}/{repo}/git/commits/{head_sha}", token)

    modes = mode_map()
    # Executable files are always re-attached: an earlier full push created them
    # with mode 100644, which makes CI fail with "Permission denied".
    todo = list(dict.fromkeys(upload + executable_paths()))
    entries = []
    for relative in todo:
        path = REPO_ROOT / relative
        if not path.is_file():
            continue
        entries.append(make_blob(token, owner, repo, path, modes.get(relative, FILE_MODE)))
    for relative in delete:
        entries.append({"path": relative, "mode": FILE_MODE, "type": "blob", "sha": None})

    tree = request("POST", f"/repos/{owner}/{repo}/git/trees", token,
                   {"base_tree": head_commit["tree"]["sha"], "tree": entries})
    commit = request("POST", f"/repos/{owner}/{repo}/git/commits", token,
                     {"message": message, "tree": tree["sha"], "parents": [head_sha]})
    request("PATCH", f"/repos/{owner}/{repo}/git/refs/heads/{branch}", token,
            {"sha": commit["sha"], "force": False})
    write_marker(local_head())
    print(f"pushed {len(entries)} tree entries as {commit['sha'][:8]}")
    return commit["sha"]


def push_tree(token: str, owner: str, repo: str, branch: str, message: str) -> str:
    files = tracked_files()
    if not files:
        raise SystemExit("no files to publish")

    parent = remote_head(token, owner, repo, branch)
    if parent is None:
        bootstrap_empty_repo(token, owner, repo, branch)
        parent = remote_head(token, owner, repo, branch)

    # Prefer the incremental path: fewer requests survives a flaky link and
    # avoids GitHub's secondary rate limit.
    if parent:
        try:
            result = push_incremental(token, owner, repo, branch, parent, message)
            if result:
                return result
        except RuntimeError as exc:
            print(f"incremental publish failed ({exc}); falling back to a full tree")

    print(f"uploading {len(files)} blobs …")
    entries = []
    pairs = tracked_files_with_modes()
    # GitHub's secondary rate limit bites around ~10 writes/second; two workers
    # plus the small delay keeps a large tree well under it.
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        futures = []
        for item, mode in pairs:
            futures.append(pool.submit(make_blob, token, owner, repo, item, mode))
            time.sleep(0.08)
        for index, future in enumerate(concurrent.futures.as_completed(futures), 1):
            entries.append(future.result())
            if index % 20 == 0 or index == len(files):
                print(f"  {index}/{len(files)}")

    entries.sort(key=lambda e: e["path"])
    tree = request("POST", f"/repos/{owner}/{repo}/git/trees", token, {"tree": entries})

    if parent:
        parent_commit = request("GET", f"/repos/{owner}/{repo}/git/commits/{parent}", token)
        if parent_commit["tree"]["sha"] == tree["sha"]:
            print(f"nothing to publish: remote {branch} already matches the working copy")
            return parent

    commit_payload = {
        "message": message,
        "tree": tree["sha"],
        "parents": [parent] if parent else [],
    }
    commit = request("POST", f"/repos/{owner}/{repo}/git/commits", token, commit_payload)

    if parent:
        request("PATCH", f"/repos/{owner}/{repo}/git/refs/heads/{branch}", token,
                {"sha": commit["sha"], "force": False})
    else:
        request("POST", f"/repos/{owner}/{repo}/git/refs", token,
                {"ref": f"refs/heads/{branch}", "sha": commit["sha"]})

    print(f"pushed {len(entries)} files as {commit['sha'][:8]} to {branch}")
    write_marker(local_head())
    return commit["sha"]


# ---------------------------------------------------------------- CI helpers


def trigger_workflow(token: str, owner: str, repo: str, workflow: str, branch: str) -> None:
    request("POST", f"/repos/{owner}/{repo}/actions/workflows/{workflow}/dispatches",
            token, {"ref": branch})
    print(f"triggered workflow {workflow} on {branch}")


def latest_run(token: str, owner: str, repo: str, workflow: str, after: float) -> dict | None:
    runs = request("GET", f"/repos/{owner}/{repo}/actions/workflows/{workflow}/runs?per_page=5",
                   token)
    for run in runs.get("workflow_runs", []):
        created = time.mktime(time.strptime(run["created_at"], "%Y-%m-%dT%H:%M:%SZ"))
        if created >= after - 5:
            return run
    return None


def watch_run(token: str, owner: str, repo: str, run_id: int, timeout_s: int = 3600) -> dict:
    print(f"watching run {run_id} …")
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        run = request("GET", f"/repos/{owner}/{repo}/actions/runs/{run_id}", token)
        status, conclusion = run["status"], run["conclusion"]
        print(f"  status={status} conclusion={conclusion}")
        if status == "completed":
            return run
        time.sleep(20)
    raise SystemExit("timed out waiting for the run")


def dump_failure_logs(token: str, owner: str, repo: str, run_id: int, limit: int = 120) -> None:
    data = request("GET", f"/repos/{owner}/{repo}/actions/runs/{run_id}/logs", token, raw=True)
    archive = zipfile.ZipFile(io.BytesIO(data))
    for name in archive.namelist():
        if not name.endswith(".txt"):
            continue
        text = archive.read(name).decode(errors="replace")
        problems = [line for line in text.splitlines()
                    if "error:" in line or "FAILED" in line or "Error:" in line
                    or "error " in line.lower() and "xcodebuild" in text]
        if problems:
            print(f"\n--- {name} ---")
            for line in problems[:limit]:
                print(line)


# ---------------------------------------------------------------- entry point


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--token", default=os.environ.get("GITHUB_TOKEN", ""))
    parser.add_argument("--repo", default="openp2p-ios")
    parser.add_argument("--owner", default="")
    parser.add_argument("--visibility", default="public", choices=["public", "private"])
    parser.add_argument("--branch", default="main")
    parser.add_argument("--message", default="feat(ios): OpenP2P iOS client")
    parser.add_argument("--description",
                        default="OpenP2P iOS client: Network Extension data path, split-tunnel SDWAN, "
                                "port forwards, Keychain + biometrics, live throughput")
    parser.add_argument("--trigger", action="store_true", help="dispatch the ios workflow after pushing")
    parser.add_argument("--watch", action="store_true", help="wait for the run and dump failures")
    args = parser.parse_args()

    if not args.token:
        print("error: pass --token or set GITHUB_TOKEN", file=sys.stderr)
        return 2

    me = whoami(args.token)
    owner = args.owner or me["login"]
    print(f"authenticated as {me['login']}")

    repo_info = ensure_repo(args.token, owner, args.repo, args.visibility, args.description)
    full = repo_info["full_name"]
    owner, repo = full.split("/")
    branch = repo_info.get("default_branch") or args.branch

    push_tree(args.token, owner, repo, branch, args.message)

    if args.trigger or args.watch:
        started = time.time()
        trigger_workflow(args.token, owner, repo, "ios.yml", branch)
        if args.watch:
            run = None
            for _ in range(30):
                run = latest_run(args.token, owner, repo, "ios.yml", started)
                if run:
                    break
                time.sleep(5)
            if not run:
                print("could not find the dispatched run yet; check the Actions tab")
                return 0
            finished = watch_run(args.token, owner, repo, run["id"])
            print(f"\nresult: {finished['conclusion']}  {finished['html_url']}")
            if finished["conclusion"] != "success":
                dump_failure_logs(args.token, owner, repo, run["id"])
                return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
