#!/usr/bin/env python3
"""Render a shareable card explaining why a VPN app needs two profiles.

Chinese signing vendors are usually contacted over WeChat, where a picture gets
read and a GitHub link does not. This draws the whole argument — structure,
rule, request, error — into one PNG.

Usage: python scripts/make-vendor-card.py [out.png]
"""
from __future__ import annotations

import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

W, H = 1240, 1840
BG = (16, 18, 26)
CARD = (30, 34, 48)
ACCENT = (107, 153, 255)
TEAL = (92, 217, 191)
WARN = (250, 191, 80)
TEXT = (238, 242, 255)
MUTED = (154, 163, 190)

FONT_CANDIDATES = [
    r"C:\Windows\Fonts\msyh.ttc",      # Microsoft YaHei
    r"C:\Windows\Fonts\msyhl.ttc",
    r"C:\Windows\Fonts\simhei.ttf",
    "/System/Library/Fonts/PingFang.ttc",
    "/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc",
]


def font(size: int, bold: bool = False) -> ImageFont.FreeTypeFont:
    for path in ([r"C:\Windows\Fonts\msyhbd.ttc"] if bold else []) + FONT_CANDIDATES:
        if Path(path).is_file():
            try:
                return ImageFont.truetype(path, size)
            except OSError:
                continue
    return ImageFont.load_default()


def wrap(draw: ImageDraw.ImageDraw, text: str, f: ImageFont.FreeTypeFont, width: int) -> list[str]:
    lines: list[str] = []
    for paragraph in text.split("\n"):
        if not paragraph:
            lines.append("")
            continue
        line = ""
        for ch in paragraph:
            trial = line + ch
            if draw.textlength(trial, font=f) > width and line:
                lines.append(line)
                line = ch
            else:
                line = trial
        lines.append(line)
    return lines


def main() -> int:
    args = [a for a in sys.argv[1:]]
    app_id = "app.example.main"
    if "--app-id" in args:
        index = args.index("--app-id")
        if index + 1 < len(args):
            app_id = args[index + 1]
            del args[index : index + 2]
    out = Path(args[0] if args else "docs/why-two-profiles.png")
    out.parent.mkdir(parents=True, exist_ok=True)

    img = Image.new("RGB", (W, H), BG)
    d = ImageDraw.Draw(img)

    # header band
    d.rectangle([0, 0, W, 8], fill=ACCENT)
    d.text((70, 62), "为什么 VPN 应用要两份描述文件", font=font(52, bold=True), fill=TEXT)
    d.text((72, 138), "一份 profile 只能覆盖一个 Bundle ID，而 VPN 应用有两个可执行文件",
           font=font(28), fill=MUTED)

    # structure card
    card = [70, 210, W - 70, 610]
    d.rounded_rectangle(card, 24, fill=CARD)
    d.text((110, 240), "① 应用结构", font=font(30, bold=True), fill=ACCENT)

    d.rounded_rectangle([110, 300, 660, 380], 14, fill=(38, 44, 62), outline=ACCENT, width=2)
    d.text((134, 316), "OpenP2P.app", font=font(30, bold=True), fill=TEXT)
    d.text((134, 352), f"主 App   →  {app_id}", font=font(22), fill=MUTED)

    d.line([385, 380, 385, 440], fill=MUTED, width=3)
    d.polygon([(385, 452), (373, 434), (397, 434)], fill=MUTED)

    d.rounded_rectangle([150, 452, 620, 532], 14, fill=(38, 44, 62), outline=TEAL, width=2)
    d.text((174, 468), "PlugIns/OpenP2PTunnel.appex", font=font(26, bold=True), fill=TEXT)
    d.text((174, 504), f"VPN 扩展  →  {app_id}.tunnel", font=font(21), fill=MUTED)

    d.text((700, 320), "packet-tunnel", font=font(24, bold=True), fill=TEAL)
    d.text((700, 356), "provider 只能在", font=font(24), fill=MUTED)
    d.text((700, 388), "扩展里运行", font=font(24), fill=MUTED)
    d.text((700, 452), "两个二进制", font=font(24), fill=TEXT)
    d.text((700, 488), "= 两份 profile", font=font(26, bold=True), fill=WARN)

    # rules card
    card2 = [70, 640, W - 70, 1010]
    d.rounded_rectangle(card2, 24, fill=CARD)
    d.text((110, 668), "② iOS 安装时的三条校验", font=font(30, bold=True), fill=ACCENT)
    rules = [
        "扩展的 Bundle ID 必须以主 App 的 ID 为前缀：A 与 A.tunnel",
        "每个二进制的 embedded.mobileprovision 里，application-identifier 必须等于它自己的 Bundle ID",
        "VPN 扩展那份 profile 必须含 packet-tunnel-provider（App Groups 也一样要对得上）",
    ]
    y = 724
    for i, rule in enumerate(rules, 1):
        d.ellipse([112, y + 6, 144, y + 38], fill=ACCENT)
        d.text((121, y + 12), str(i), font=font(20, bold=True), fill=(10, 12, 20))
        for line in wrap(d, rule, font(26), 980):
            d.text((162, y + 4), line, font=font(26), fill=TEXT)
            y += 38
        y += 14

    # failure card
    card3 = [70, 1040, W - 70, 1330]
    d.rounded_rectangle(card3, 24, fill=(52, 34, 34))
    d.text((110, 1068), "③ 只有一份 profile 时的报错（原文）", font=font(30, bold=True), fill=(255, 150, 150))
    errs = [
        '"OpenP2PTunnel" requires a provisioning profile with the App Groups',
        'and Network Extensions features. (in target \'OpenP2PTunnel\')',
        "",
        "装到手机上：NEVPNErrorDomain error 1（一开 VPN 就失败）",
    ]
    y = 1122
    for line in errs:
        d.text((110, y), line, font=font(24), fill=(255, 190, 190))
        y += 40

    # request card
    card4 = [70, 1360, W - 70, 1700]
    d.rounded_rectangle(card4, 24, fill=(24, 44, 40))
    d.text((110, 1388), "④ 需要商家提供什么", font=font(30, bold=True), fill=TEAL)
    req = [
        "同一个 Team、同一台设备，两份描述文件：",
        f"  1) 主 App：{app_id}",
        f"  2) 扩展包：{app_id}.tunnel",
        "两份类型都是 Ad Hoc（get-task-allow = false）",
        "",
        "若套餐只能覆盖一个 Bundle ID：请确认能否提供带 Network Extensions 的",
        "通配 App ID；不行的话，这个应用无法用该证书签名。",
    ]
    y = 1442
    for line in req:
        d.text((110, y), line, font=font(24), fill=TEXT if line else MUTED)
        y += 38

    d.text((70, 1732), "完整说明与自检命令：github.com/roysion/openp2p-ios/blob/main/docs/WHY-TWO-PROFILES.md",
           font=font(22), fill=MUTED)

    img.save(out, format="PNG", optimize=True)
    print(f"wrote {out} ({out.stat().st_size/1024:.1f} KB, {W}x{H})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
