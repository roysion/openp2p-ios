#!/usr/bin/env python3
"""Render the app's entitlements template into a concrete plist.

The template (ios/OpenP2P/OpenP2P.entitlements) uses xcconfig-style variables so
Xcode can fill them in. A manual `codesign` cannot, so they are substituted here.
This is what guarantees com.apple.developer.networking.vpn.api (allow-vpn) makes
it into the signature: nothing is inferred from the profile, the template is used
verbatim.
"""
from __future__ import annotations

import argparse
import plistlib
from pathlib import Path


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--template", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--app-id", required=True, help="e.g. app.example.main")
    parser.add_argument("--group", required=True, help="e.g. group.example")
    parser.add_argument("--team", required=True, help="e.g. ABCDE12345")
    args = parser.parse_args()

    with open(args.template, "rb") as handle:
        data = plistlib.load(handle)

    def render(value):
        if isinstance(value, str):
            return (value
                    .replace("$(APP_GROUP_ID)", args.group)
                    .replace("$(APP_BUNDLE_ID)", args.app_id)
                    .replace("$(TEAM_ID)", args.team))
        if isinstance(value, list):
            return [render(item) for item in value]
        if isinstance(value, dict):
            return {key: render(item) for key, item in value.items()}
        return value

    rendered = render(data)
    # These two are not in the template but codesign expects them and iOS checks
    # them at launch; the profile supplies the same values.
    rendered.setdefault("application-identifier", f"{args.team}.{args.app_id}")
    rendered.setdefault("com.apple.developer.team-identifier", args.team)
    rendered.setdefault("keychain-access-groups", [f"{args.team}.*"])

    with open(args.out, "wb") as handle:
        plistlib.dump(rendered, handle)

    print(f"rendered {args.out}")
    for key in ("application-identifier",
                "com.apple.developer.networking.vpn.api",
                "com.apple.security.application-groups"):
        print(f"  {key} = {rendered.get(key)}")
    # The hard requirement is the packet tunnel provider, which the profile must
    # also authorise. allow-vpn (com.apple.developer.networking.vpn.api) is
    # optional: it is only needed for the IKEv2/system-VPN mode, and a profile
    # that does not carry it makes codesign reject the archive if it is asked
    # for. Warn instead of failing so both kinds of profile can be signed.
    ne = rendered.get("com.apple.developer.networking.networkextension") or []
    if "packet-tunnel-provider" not in ne:
        print("ERROR: packet-tunnel-provider missing from the template", flush=True)
        return 1
    if "allow-vpn" not in (rendered.get("com.apple.developer.networking.vpn.api") or []):
        print("  note: allow-vpn not requested (IKEv2 mode unavailable, "
              "packet tunnel unaffected)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
