#!/usr/bin/env python3
"""Generate an iOS IKEv2 VPN configuration profile (.mobileconfig).

Apple's Configuration Profile Reference specifies these types for the
`com.apple.vpn.managed` payload with VPNType = IKEv2:

    AuthenticationMethod      String (required)  SharedSecret | Certificate | None
    SharedSecret              String             <- a STRING, not <data>
    RemoteAddress             String (required)
    RemoteIdentifier          String
    LocalIdentifier           String
    DeadPeerDetectionRate     String  None | Low | Medium | High
    NATKeepAliveInterval      Integer
    IPv4                      Dictionary (OverridePrimary is Integer 0/1)

Writing SharedSecret as <data> makes iOS reject the whole payload with
"无法安装 VPN 服务 / VPN service could not be installed", which is what the first
attempt produced.

Install: AirDrop the file, or transfer it to Files and tap it.
Then: Settings → General → VPN & Device Management → install.
"""
from __future__ import annotations

import plistlib
import sys
import uuid
from pathlib import Path

SERVER = "134.175.155.187"
REMOTE_ID = "openp2p-gw"
LOCAL_ID = "openp2p-client"
PSK = "acc24b61aa7ebab23480191c127ed5ef55c1"


def new_uuid() -> str:
    return str(uuid.uuid4()).upper()


def build(minimal: bool = False) -> dict:
    vpn = {
        "PayloadType": "com.apple.vpn.managed",
        "PayloadIdentifier": "cn.openp2p.ios.ikev2.vpn",
        "PayloadUUID": new_uuid(),
        "PayloadVersion": 1,
        "PayloadDisplayName": "OpenP2P IKEv2",
        "PayloadDescription": "通过 IKEv2 接入 openp2p 虚拟网络 10.2.3.0/24",
        "UserDefinedName": "OpenP2P",
        "VPNType": "IKEv2",
        "RemoteAddress": SERVER,
        "RemoteIdentifier": REMOTE_ID,
        "LocalIdentifier": LOCAL_ID,
        "AuthenticationMethod": "SharedSecret",
        # String per the Configuration Profile Reference — not <data>.
        "SharedSecret": PSK,
    }
    if not minimal:
        # Only documented keys, and only after the required ones are known good.
        vpn["DeadPeerDetectionRate"] = "Medium"
        vpn["NATKeepAliveInterval"] = 20
        # Split tunnel: the gateway offers only 10.2.3.0/24 as a traffic
        # selector, so iOS routes exactly that subnet and leaves the rest alone.
        vpn["IPv4"] = {"OverridePrimary": 0}

    return {
        "PayloadType": "Configuration",
        "PayloadIdentifier": "cn.openp2p.ios.ikev2",
        "PayloadUUID": new_uuid(),
        "PayloadVersion": 1,
        "PayloadDisplayName": "OpenP2P IKEv2 网关",
        "PayloadDescription": "OpenP2P 生成：IKEv2 接入 openp2p 虚拟网络 10.2.3.0/24",
        "PayloadOrganization": "OpenP2P",
        "PayloadRemovalDisallowed": False,
        "PayloadContent": [vpn],
    }


def main() -> int:
    args = [a for a in sys.argv[1:]]
    minimal = "--minimal" in args
    if minimal:
        args.remove("--minimal")
    out = Path(args[0] if args else "OpenP2P-IKEv2.mobileconfig")
    data = plistlib.dumps(build(minimal=minimal))
    print(f"variant: {'minimal (required keys only)' if minimal else 'full'}")
    out.write_bytes(data)
    print(f"written: {out} ({len(data)} bytes)")
    text = data.decode()
    for probe in ("<string>acc24b61", "<data>"):
        print(f"  {probe!r:32} {'present' if probe in text else 'absent'}")
    print(f"  server {SERVER} | remote id {REMOTE_ID} | local id {LOCAL_ID}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
