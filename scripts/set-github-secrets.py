#!/usr/bin/env python3
"""Upload repository Actions secrets from local files.

GitHub requires every secret value to be sealed with the repository public key
(libsodium `crypto_box_seal`), which is why this is not a plain curl call.

Usage:
    python scripts/set-github-secrets.py --repo owner/name --token <PAT> \
        --secret BUILD_CERTIFICATE_BASE64=path/to/cert.b64 \
        --secret P12_PASSWORD=path/to/password.txt \
        --list

Values are read from files (never from argv) and are not printed. `--list`
shows the secret names already configured and when they were updated.

Requires: pip install pynacl
"""
from __future__ import annotations

import argparse
import base64
import json
import pathlib
import sys
import urllib.error
import urllib.request

API = "https://api.github.com"


def api(method: str, path: str, token: str, payload=None):
    url = path if path.startswith("http") else API + path
    data = None
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "openp2p-ios-secrets",
    }
    if payload is not None:
        data = json.dumps(payload).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            body = resp.read()
            return json.loads(body) if body else None
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode(errors="replace")[:400]
        raise SystemExit(f"{method} {url} -> {exc.code}: {detail}") from exc


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", required=True, help="owner/name")
    parser.add_argument("--token", required=True)
    parser.add_argument("--secret", action="append", default=[],
                        metavar="NAME=PATH", help="secret name and the file holding its value")
    parser.add_argument("--list", action="store_true", help="list configured secrets and exit")
    args = parser.parse_args()

    if args.list:
        data = api("GET", f"/repos/{args.repo}/actions/secrets", args.token)
        secrets = data.get("secrets", []) if data else []
        if not secrets:
            print("no secrets configured")
        for item in secrets:
            print(f"{item['name']:<36} updated {item['updated_at']}")
        return 0

    if not args.secret:
        print("nothing to do: pass --secret NAME=PATH or --list", file=sys.stderr)
        return 2

    from nacl import public      # imported late so --list works without pynacl

    key_info = api("GET", f"/repos/{args.repo}/actions/secrets/public-key", args.token)
    repo_key = public.PublicKey(base64.b64decode(key_info["key"]))
    sealed_box = public.SealedBox(repo_key)

    for spec in args.secret:
        name, _, raw_path = spec.partition("=")
        if not name or not raw_path:
            raise SystemExit(f"bad --secret spec: {spec}")
        path = pathlib.Path(raw_path)
        if not path.is_file():
            raise SystemExit(f"missing file for {name}: {path}")

        value = path.read_bytes()
        # Trim a single trailing newline: base64 blobs and passwords are written
        # with one, and a stray newline breaks both.
        if value.endswith(b"\r\n"):
            value = value[:-2]
        elif value.endswith(b"\n"):
            value = value[:-1]

        encrypted = base64.b64encode(sealed_box.encrypt(value)).decode()
        api("PUT", f"/repos/{args.repo}/actions/secrets/{name}", args.token,
            {"encrypted_value": encrypted, "key_id": key_info["key_id"]})
        print(f"set {name:<36} ({len(value)} bytes)")

    print("done. secrets are write-only: GitHub never returns their values.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
