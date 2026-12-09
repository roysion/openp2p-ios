#!/usr/bin/env python3
"""Print the entitlements actually embedded in a signed Mach-O binary.

Why: on iOS the IKEv2 client only works when the signature carries
`com.apple.developer.networking.vpn.api = allow-vpn`. Most Windows signing tools
silently drop entitlements they do not recognise, and the only symptom on device
is a VPN configuration that comes up and disappears. This reads the code
signature straight out of the Mach-O, so you can check before installing.

Usage:
    python check-entitlements.py Payload/OpenP2P.app/OpenP2P
    python check-entitlements.py <signed app>.ipa        # unzip is done for you

Exit code 0 when entitlements were found, 1 when the binary is unsigned or the
blob cannot be parsed, and 2 when the file is missing.
"""
from __future__ import annotations

import io
import plistlib
import struct
import sys
import zipfile
from pathlib import Path

CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_ENTITLEMENTS = 0xFADE7171
CSSLOT_ENTITLEMENTS = 5

LC_CODE_SIGNATURE = 0x1D
MH_MAGIC = 0xFEEDFACE
MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF


def _slice_macho(data: bytes) -> bytes:
    """Return the first architecture slice of a Mach-O (fat or thin)."""
    if len(data) < 8:
        raise SystemExit("not a Mach-O: file too short")
    magic_be = struct.unpack(">I", data[:4])[0]
    if magic_be in (FAT_MAGIC, FAT_MAGIC_64):
        count = struct.unpack(">I", data[4:8])[0]
        entry = 20 if magic_be == FAT_MAGIC else 32
        base = 8
        offset, size = struct.unpack(">II", data[base + 8: base + 16])
        if size == 0 or offset + size > len(data):
            raise SystemExit("fat binary slice is out of range")
        print(f"fat binary: {count} arch(s), reading the first slice "
              f"({size} bytes at {offset})")
        return data[offset: offset + size]
    return data


def _code_signature_offset(binary: bytes) -> int:
    magic_le = struct.unpack("<I", binary[:4])[0]
    magic_be = struct.unpack(">I", binary[:4])[0]
    if magic_le in (MH_MAGIC, MH_MAGIC_64):
        endian, wide = "<", magic_le == MH_MAGIC_64
    elif magic_be in (MH_MAGIC, MH_MAGIC_64):
        endian, wide = ">", magic_be == MH_MAGIC_64
    else:
        raise SystemExit(f"not a Mach-O (magic 0x{magic_le:08x})")

    header = 32 if wide else 28
    ncmds = struct.unpack(endian + "I", binary[16:20])[0]
    cursor = header
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack(endian + "II", binary[cursor: cursor + 8])
        if cmd == LC_CODE_SIGNATURE:
            dataoff, datasize = struct.unpack(endian + "II", binary[cursor + 8: cursor + 16])
            print(f"LC_CODE_SIGNATURE at {dataoff} ({datasize} bytes)")
            return dataoff
        if cmdsize == 0:
            break
        cursor += cmdsize
    raise SystemExit("no LC_CODE_SIGNATURE — the binary is not signed")


def _entitlements_blob(codesig: bytes) -> bytes | None:
    magic, _length, count = struct.unpack(">III", codesig[:12])
    if magic != CSMAGIC_EMBEDDED_SIGNATURE:
        raise SystemExit(f"unexpected code signature magic 0x{magic:08x}")
    for index in range(count):
        base = 12 + index * 8
        slot, offset = struct.unpack(">II", codesig[base: base + 8])
        if slot != CSSLOT_ENTITLEMENTS:
            continue
        blob_magic, blob_length = struct.unpack(">II", codesig[offset: offset + 8])
        if blob_magic != CSMAGIC_ENTITLEMENTS:
            raise SystemExit(f"slot 5 is not an entitlements blob (0x{blob_magic:08x})")
        return codesig[offset + 8: offset + blob_length]
    return None


def check(path: Path) -> int:
    if path.suffix.lower() == ".ipa":
        with zipfile.ZipFile(path) as archive:
            names = [n for n in archive.namelist() if n.startswith("Payload/") and not n.endswith("/")]

            # The executable is Payload/<Name>.app/<Name>; matching that shape
            # avoids picking up resources such as AppIcon60x60@2x.png, which is
            # what the first version of this script did.
            app_bin = None
            for name in names:
                parts = name.split("/")
                if len(parts) == 3 and parts[2] == parts[1].removesuffix(".app"):
                    app_bin = name
                    break
            if app_bin is None:
                # Fall back to the first entry that actually looks like a Mach-O.
                for name in names:
                    head = archive.read(name)[:4]
                    if head in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe",
                                b"\xfe\xed\xfa\xcf", b"\xfe\xed\xfa\xce"):
                        app_bin = name
                        break
            if app_bin is None:
                print("no Mach-O executable found inside the ipa", file=sys.stderr)
                return 1
            print(f"binary in ipa: {app_bin}")
            data = archive.read(app_bin)
    else:
        data = path.read_bytes()

    binary = _slice_macho(data)
    offset = _code_signature_offset(binary)
    blob = _entitlements_blob(binary[offset:])
    if blob is None:
        print("the signature carries NO entitlements block")
        return 1

    entitlements = plistlib.loads(blob)
    print("\n--- entitlements ---")
    print(plistlib.dumps(entitlements).decode())

    vpn = entitlements.get("com.apple.developer.networking.vpn.api")
    groups = entitlements.get("com.apple.security.application-groups") or []
    app_id = entitlements.get("application-identifier", "")
    print("--- verdict ---")
    if vpn and "allow-vpn" in vpn:
        print("  allow-vpn            : PRESENT  (IKEv2 can work)")
    else:
        print("  allow-vpn            : MISSING  -> iOS will reject the IKEv2 "
              "config and the tunnel will flash and disappear")
    print(f"  application-identifier: {app_id or 'MISSING'}")
    print(f"  app groups           : {groups if groups else 'none'}")
    return 0


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    path = Path(sys.argv[1])
    if not path.exists():
        print(f"no such file: {path}", file=sys.stderr)
        return 2
    try:
        return check(path)
    except SystemExit as exc:      # the helpers raise SystemExit with a message
        print(str(exc), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
