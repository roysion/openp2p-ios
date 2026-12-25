#!/usr/bin/env python3
"""Diagnose a signed (or unsigned) iOS .ipa for a Network Extension build.

Usage:  python scripts/inspect-ipa.py path/to/app.ipa [--verbose]

Checks, in the order that matters for "cert has Network Extensions but the
tunnel still will not start":

 1. bundle identifiers: app, extension, and whether the extension id is prefixed
    by the app id (required by iOS)
 2. TunnelBundleIdentifier in Info.plist vs the extension's real bundle id —
    the app looks the extension up by that string, so a signer that rewrites
    bundle ids but not the plist leaves the tunnel pointing at nothing
 3. embedded.mobileprovision in app and extension, and per-profile:
    application-identifier, packet-tunnel-provider, app groups, expiry, devices
 4. App Group entitlement compatibility: every group the binary declares must be
    listed in that binary's profile
 5. code signature presence (unsigned builds legitimately have none)
"""
from __future__ import annotations

import plistlib
import sys
import zipfile
from pathlib import Path

NE_KEY = "com.apple.developer.networking.networkextension"
GROUPS_KEY = "com.apple.security.application-groups"


def load_profile(data: bytes) -> dict | None:
    start, end = data.find(b"<?xml"), data.rfind(b"</plist>")
    if start < 0 or end < 0:
        return None
    try:
        return plistlib.loads(data[start : end + len(b"</plist>")])
    except Exception:                                  # noqa: BLE001
        return None


def profile_bundle_id(application_identifier: str | None) -> str:
    """Strip the team prefix from a profile's application-identifier.

    A profile lists `application-identifier` as `<TEAMID>.<bundle id>` (and a
    wildcard profile as `<TEAMID>.*`), while CFBundleIdentifier is the bare
    bundle id, so comparing them raw reports a mismatch on every correct build.
    """
    if not application_identifier:
        return ""
    _, _, rest = application_identifier.partition(".")
    return rest or application_identifier


def read_plist(zf: zipfile.ZipFile, name: str) -> dict:
    return plistlib.loads(zf.read(name))


def scan(zf: zipfile.ZipFile) -> tuple[str, list[str]]:
    names = zf.namelist()
    apps = sorted({n.split("/")[1] for n in names
                   if n.startswith("Payload/") and n.count("/") >= 1
                   and n.split("/")[1].endswith(".app")})
    return (f"Payload/{apps[0]}" if apps else ""), names


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: inspect-ipa.py <app.ipa>")
        return 2
    path = Path(sys.argv[1])
    if not path.is_file():
        print(f"MISSING: {path}")
        return 2

    ok: list[str] = []
    warn: list[str] = []
    bad: list[str] = []

    with zipfile.ZipFile(path) as zf:
        app_dir, names = scan(zf)
        if not app_dir:
            print("no Payload/*.app inside — not an ipa")
            return 2
        print(f"ipa           : {path}  ({path.stat().st_size/1024/1024:.2f} MB)")
        print(f"app bundle    : {app_dir}")

        app_info = read_plist(zf, f"{app_dir}/Info.plist")
        app_id = app_info.get("CFBundleIdentifier", "")
        print(f"app id        : {app_id}")
        print(f"app version   : {app_info.get('CFBundleShortVersionString')} ({app_info.get('CFBundleVersion')})")
        print(f"min iOS       : {app_info.get('MinimumOSVersion')}")
        group_key = app_info.get("AppGroupIdentifier")
        tunnel_key = app_info.get("TunnelBundleIdentifier")
        print(f"AppGroupIdentifier    : {group_key}")
        print(f"TunnelBundleIdentifier: {tunnel_key}")

        # ---- extension ----
        # zip path layout: Payload/App.app/PlugIns/Ext.appex/<files>
        appexes = sorted({
            parts[3]
            for parts in (name.split("/") for name in names)
            if len(parts) > 3 and parts[3].endswith(".appex")
        })
        if not appexes:
            # A forward-only build legitimately ships without the extension.
            warn.append("没有 PlugIns/*.appex：仅转发模式（App 内跑核心，签名只需一份描述文件）；"
                        "VPN 模式会不可用")
        for appex in appexes:
            appex_dir = f"{app_dir}/PlugIns/{appex}"
            info = read_plist(zf, f"{appex_dir}/Info.plist")
            ext_id = info.get("CFBundleIdentifier", "")
            ext = info.get("NSExtension", {}) or {}
            print()
            print(f"extension     : {appex}")
            print(f"  bundle id   : {ext_id}")
            print(f"  point       : {ext.get('NSExtensionPointIdentifier')}")
            print(f"  principal   : {ext.get('NSExtensionPrincipalClass')}")
            print(f"  executable  : {info.get('CFBundleExecutable')}")

            if ext.get("NSExtensionPointIdentifier") != "com.apple.networkextension.packet-tunnel":
                bad.append("扩展的 NSExtensionPointIdentifier 不是 packet-tunnel")
            if not ext_id.startswith(app_id + "."):
                bad.append(f"扩展 Bundle ID ({ext_id}) 没有以 App 的 ID ({app_id}) 为前缀 —— iOS 会拒绝嵌套")
            if tunnel_key and tunnel_key != ext_id:
                bad.append(
                    "Info.plist 的 TunnelBundleIdentifier "
                    f"({tunnel_key}) 与实际扩展 ID ({ext_id}) 不一致 —— "
                    "签名工具改了 Bundle ID 但没改这个键，App 会去找一个不存在的扩展")
            principal = ext.get("NSExtensionPrincipalClass", "")
            module = principal.split(".")[0] if "." in principal else ""
            executable = info.get("CFBundleExecutable", "")
            if module and executable and module != executable:
                warn.append(
                    f"principal class 的模块名 ({module}) 与可执行文件名 ({executable}) 不同 —— "
                    "若签名工具重命名过扩展可执行文件，扩展会加载失败")

            # ---- embedded profile ----
            prof_path = f"{appex_dir}/embedded.mobileprovision"
            if prof_path in names:
                prof = load_profile(zf.read(prof_path))
                if prof is None:
                    bad.append("扩展里的 embedded.mobileprovision 无法解析")
                else:
                    ent = prof.get("Entitlements", {}) or {}
                    pid = ent.get("application-identifier")
                    ne = ent.get(NE_KEY)
                    groups = ent.get(GROUPS_KEY) or []
                    print(f"  profile     : {prof.get('Name')}  → {pid}")
                    print(f"  expires     : {prof.get('ExpirationDate')}")
                    print(f"  NE          : {ne}")
                    print(f"  groups      : {groups}")
                    if profile_bundle_id(pid) != ext_id:
                        bad.append(f"扩展的 profile App ID ({pid}) ≠ 扩展 Bundle ID ({ext_id})")
                    if not ne or "packet-tunnel-provider" not in ne:
                        bad.append("扩展的 profile 里没有 packet-tunnel-provider")
                    if info.get("CFBundleIdentifier") and groups and \
                            group_key and group_key not in groups:
                        bad.append(f"扩展声明使用 App Group {group_key}，但它的 profile 只允许 {groups}")
                    if ent.get("get-task-allow") and len(prof.get("ProvisionedDevices") or []) == 0:
                        warn.append("扩展 profile 既无设备列表又带 get-task-allow，类型可疑")
            else:
                bad.append("扩展里没有 embedded.mobileprovision —— 未签名或签名不完整")

            # ---- signature ----
            sig = f"{appex_dir}/_CodeSignature/CodeResources"
            if sig not in names:
                warn.append("扩展没有 _CodeSignature/CodeResources（未签名）")

        # ---- app profile ----
        prof_path = f"{app_dir}/embedded.mobileprovision"
        print()
        if prof_path in names:
            prof = load_profile(zf.read(prof_path))
            if prof:
                ent = prof.get("Entitlements", {}) or {}
                pid = ent.get("application-identifier")
                ne = ent.get(NE_KEY)
                groups = ent.get(GROUPS_KEY) or []
                print(f"app profile   : {prof.get('Name')}  → {pid}")
                print(f"  expires     : {prof.get('ExpirationDate')}")
                print(f"  NE          : {ne}")
                print(f"  groups      : {groups}")
                print(f"  devices     : {len(prof.get('ProvisionedDevices') or [])}")
                if profile_bundle_id(pid) != app_id:
                    bad.append(f"App 的 profile App ID ({pid}) ≠ App Bundle ID ({app_id})")
                if not ne or "packet-tunnel-provider" not in ne:
                    bad.append("App 的 profile 里没有 packet-tunnel-provider")
                if group_key and groups and group_key not in groups:
                    bad.append(f"App 声明使用 App Group {group_key}，但它的 profile 只允许 {groups}")
        else:
            print("app profile   : (none — unsigned)")
            warn.append("App 里没有 embedded.mobileprovision（未签名）")

    print()
    print("=" * 70)
    for item in ok:
        print(f"PASS  {item}")
    for item in warn:
        print(f"WARN  {item}")
    for item in bad:
        print(f"FAIL  {item}")
    if not bad:
        print("结构检查通过；若隧道仍启动失败，请取设备控制台日志：")
        print("  idevicesyslog | grep -iE 'nehelper|nesessionmanager|OpenP2PTunnel'")
    return 0 if not bad else 1


if __name__ == "__main__":
    sys.exit(main())
