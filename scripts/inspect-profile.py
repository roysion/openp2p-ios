#!/usr/bin/env python3
"""Inspect an Apple provisioning profile without needing a Mac.

A .mobileprovision is a CMS (PKCS#7) envelope with a plain plist inside, so the
XML can be sliced out and parsed with plistlib. Prints everything that decides
whether a Network Extension build can be signed: team, App ID (wildcard or not),
the entitlement set, device count and expiry. Private keys are never touched.
"""
from __future__ import annotations

import plistlib
import re
import sys
from pathlib import Path


def extract_plist(data: bytes) -> bytes:
    start = data.find(b"<?xml")
    end = data.rfind(b"</plist>")
    if start < 0 or end < 0:
        raise SystemExit("no plist inside the profile (truncated or not CMS-wrapped)")
    return data[start : end + len(b"</plist>")]


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: inspect-profile.py <path.mobileprovision> [more...]")
        return 2

    targets: list[Path] = []
    for raw in sys.argv[1:]:
        candidate = Path(raw)
        if candidate.is_dir():
            targets.extend(sorted(candidate.rglob("*.mobileprovision")))
        else:
            targets.append(candidate)

    for path in targets:
        print("=" * 78)
        print(f"file: {path}")
        if not path.is_file():
            print("  MISSING")
            continue
        data = path.read_bytes()
        print(f"size: {len(data)} bytes")
        try:
            info = plistlib.loads(extract_plist(data))
        except Exception as exc:                      # noqa: BLE001
            print(f"  parse failed: {exc}")
            continue

        ent = info.get("Entitlements", {}) or {}
        devices = info.get("ProvisionedDevices") or []
        is_wildcard = "com.apple.developer.networking.networkextension" not in ent

        print(f"  name             : {info.get('Name')}")
        print(f"  app id (bundle)  : {ent.get('application-identifier')}")
        print(f"  team identifier  : {ent.get('com.apple.developer.team-identifier') or info.get('TeamIdentifier')}")
        print(f"  created          : {info.get('CreationDate')}")
        print(f"  expires          : {info.get('ExpirationDate')}")
        print(f"  platforms        : {info.get('Platform')}")
        print(f"  provisions all   : {info.get('ProvisionsAllDevices', False)}")
        print(f"  get-task-allow   : {ent.get('get-task-allow', False)}")
        print(f"  devices          : {len(devices)}")
        if devices:
            for dev in devices[:8]:
                print(f"     - {dev}")
            if len(devices) > 8:
                print(f"     ... {len(devices) - 8} more")

        print("  -- entitlements --")
        for key in sorted(ent):
            value = ent[key]
            if key.startswith("keychain-access-groups") or key == "application-identifier":
                # long lists add noise
                if isinstance(value, list) and len(value) > 3:
                    value = value[:3] + ["..."]
            print(f"     {key} = {value}")

        ne = ent.get("com.apple.developer.networking.networkextension")
        groups = ent.get("com.apple.security.application-groups")
        print("  -- verdict --")
        print(f"     NetworkExtension entitlement : {'YES ' + str(ne) if ne else 'NO'}")
        print(f"     App Groups                   : {groups if groups else 'NO'}")
        if is_wildcard and not ne:
            kind = "wildcard or entitlement-less profile"
        elif info.get("ProvisionsAllDevices"):
            kind = "enterprise (in-house)"
        elif devices and ent.get("get-task-allow"):
            kind = "development"
        elif devices:
            kind = "ad-hoc"
        else:
            kind = "app store / distribution"
        print(f"     profile kind                 : {kind}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
