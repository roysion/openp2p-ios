# 项目重规划 v2 —— 调研、结论与技术路线

> 背景：iOS 26.5.1，只有一份 Ad Hoc 描述文件（单一 App ID），无越狱/巨魔。
> 上一轮已验证：单 profile 无法签 Packet Tunnel 扩展（Xcode 实测拒绝，Apple DTS 同结论）。
> 本文基于 GitHub 同类项目调研，重新规划整个项目。

## 1. 调研：同类项目（数据取自 GitHub API，2026-12）

| 项目 | Stars | 语言 | 许可 | 核心架构 | iOS 端 | iOS 分发方式 |
|---|---|---|---|---|---|---|
| [tailscale/tailscale](https://github.com/tailscale/tailscale) | 40.7k | Go | BSD-3 | 控制面 + WireGuard 数据面 | 官方 App（NE） | **App Store** |
| [netbirdio/netbird](https://github.com/netbirdio/netbird) | 31.7k | Go | GPL-3 | WireGuard mesh + SSO | [ios-client](https://github.com/netbirdio/ios-client)：Go→xcframework + **Network Extension** | App Store |
| [zerotier/ZeroTierOne](https://github.com/zerotier/ZeroTierOne) | 17.3k | C++ | BSL | L2 虚拟以太网 | 官方 App（NE） | **App Store** |
| [EasyTier/EasyTier](https://github.com/EasyTier/EasyTier) | 15.5k | Rust | LGPL-3 | 去中心化 P2P mesh（与 openp2p 最像） | [EasyTier-iOS](https://github.com/EasyTier/EasyTier-iOS)：SwiftUI + **NE** | **App Store**（中国大陆区无）+ **TrollStore nightly** |
| [openp2p-cn/openp2p](https://github.com/openp2p-cn/openp2p) | 2.0k | Go | MIT | P2P + SDWAN + P2PApp | 无官方客户端（本项目补位） | — |
| [WireGuard/wireguard-apple](https://github.com/WireGuard/wireguard-apple) | 1.4k | Swift | MIT | WireGuard | appex + NE | App Store |
| [DefinedNet/mobile_nebula](https://github.com/DefinedNet/mobile_nebula) | 185 | Dart | — | Nebula mesh | Flutter + gomobile + **NE** | App Store |
| [igorls/meshguard](https://github.com/igorls/meshguard) | 23 | Zig | MIT | 无控制面 WireGuard mesh | 无 | — |
| [mud-band/mud.band-client](https://github.com/mud-band/mud.band-client) | 0 | C | BSD-2 | mesh VPN | 有 | App Store |

### 三个可直接对照的实现

**EasyTier-iOS**（与我们的目标最接近）
- SwiftUI + `NetworkExtensionManager.swift` + `EasyTier.entitlements`
- 分发：App Store（大陆区不上架）+ **每次 push 产出免凭证的 TrollStore nightly IPA**，README 明写"app and its extensions are ad-hoc signed with their required Network Extension and App Group entitlements"
- 说明：连官方项目也承认 **app 与 extension 各自带 entitlement 分开签名**

**netbirdio/ios-client**
- Go 核心编译成 xcframework（gomobile）+ Network Extension 里跑 Go
- 与我们的架构**完全一致**（我们已做到同等程度）

**Pango Unified VPN SDK 文档**（第三方厂商的接入文档）
> "Application and Network Extension, **both have to have its respective Provision Profiles** generated from the Developer Portal."

## 2. 结论：iOS 侧只有三条路

| # | 方案 | 能否系统级 VPN | 需要几个 App ID / 描述文件 | 门槛 | 结论 |
|---|---|---|---|---|---|
| 1 | **App Store / TestFlight** | ✅ | 2（自己的账号，可无限生成） | $99/年 + 审核 | **所有同类项目的做法** |
| 2 | **TrollStore**（ad-hoc 带 entitlements，无需 profile） | ✅ | 0 | iOS ≤ 17.0 | 你的 26.5.1 不可用 |
| 3 | **无 NE**（App 内转发 / 系统 IKEv2） | ❌（转发） / 部分（IKEv2 需网关） | 1 | 无 | 只能是降级形态 |

**一份描述文件 + iOS 26.5.1 + 系统级 P2P 组网 = 不存在。** 这不是我们没做好，而是 iOS 的二进制授权模型：NE 必须跑在 appex 里，appex 必须有与其 Bundle ID 对应的 profile。

## 3. 三条技术路线（择一）

### 路线 A：自研客户端 + 自己的开发者账号（推荐）

```
P0  用现有代码跑通（已有 80%）
    - Go 核心 + gomobile + SwiftUI + NE 扩展：已实现并通过 CI
    - 双 profile 签名流水线：已实现（ios-signed.yml）
P1  迁移到你自己的 Team
    - $99 账号 → 建 2 个 App ID（app 与 app.tunnel）
    - 可选：ASC API Key 让 CI 自动建 ID 与 profile，彻底免手工
    - TestFlight 内测（无需审核，设备数 10000）
P2  上架（可选）
    - App Store 审核要点：VPN 类需说明用途、隐私清单、不使用私有 API
成本：$99/年；收益：一次性解决签名，永不再依赖签名商
```

### 路线 B：换生态，iOS 直接用现成 App（最快可用）

```
把 mesh 换成 EasyTier / NetBird / Tailscale / ZeroTier 之一
  - EasyTier：概念最接近 openp2p（去中心化 P2P，无中心服务器）
  - 桌面/服务器侧迁移成本：装一个客户端 + 一份配置
  - iOS 侧：直接 App Store 安装，零签名、系统级 VPN、后台常驻
代价：放弃 openp2p 的 P2PApp 端口转发模型（用虚拟 IP 直连替代）
```

### 路线 C：本项目降级为"配套管理端"（保留自研、绕开 NE）

```
App 只做控制面：节点/转发规则/日志/诊断/速率，不做隧道
  - 一份描述文件即可签，iOS 26 可用
  - 隧道由以下之一提供：系统 IKEv2（需网关，已评估过）、或路线 B 的 App
定位：openp2p 的"遥控器"，而不是"终端"
```

### 对比

| 维度 | A 自研+自有账号 | B 换生态 | C 管理端 |
|---|---|---|---|
| iPhone 上有系统级 VPN | ✅ P2P 直连 | ✅ 官方 App | ❌ |
| 后台常驻 | ✅ | ✅ | — |
| 一次性成本 | $99/年 | 0 | 0 |
| 工程投入 | 已完成 ~80% | 低（迁移配置） | 低（砍掉 NE） |
| 长期可维护 | ✅ | 受上游路线影响 | ✅ |
| 是否保留 openp2p | ✅ | ❌ | ✅ |

## 4. 推荐：A + C 并行

1. **立即（本周）**：C 落地——把现有 App 的 NE 依赖摘掉，只保留"仅转发 + 状态/日志/诊断"，一份描述文件即可装上，先解决"手机上能看能管"的问题。
2. **并行**：买 $99 账号（个人开发者即可）。拿到后按 P1 迁移，NE 分支重新启用，即恢复完整 P2P 组网。
3. **如果只想尽快用起来**：走 B，装 EasyTier iOS，桌面侧迁到 EasyTier；openp2p 项目转为参考实现。

## 5. 若走 A：新架构（沿用已验证的部分）

```
openp2p-ios/
├── gosrc/                     # Go 核心（openp2p fork，MIT）
│   ├── core/                  #   P2P / SDWAN / P2PApp / NAT46
│   └── iosapi/                #   C ABI 桥（gobind）
├── ios/
│   ├── OpenP2P/               # 主 App：SwiftUI
│   │   ├── App/               #   AppModel / TunnelController / ForwardCore / IKEv2
│   │   ├── Views/             #   Dashboard / Apps / Logs / Settings
│   │   └── Shared/            #   Models / AppGroup / Keychain / L10n
│   └── OpenP2P/Tunnel/        # NE 扩展：PacketTunnelProvider + GoBridge
├── scripts/                   # 构建/签名/校验工具（已有 8 个）
└── .github/workflows/
    ├── ios.yml                #   未签名构建（push/PR）
    └── ios-signed.yml         #   签名：双 profile 作业 + 单 profile 作业
```

**关键工程决策（已验证可行，保留）**
- 核心用 Go + gomobile 编 xcframework，NE 与 App 共用同一份核心
- App ↔ 扩展用 App Group 文件 + provider message 双通道
- 单 profile 模式：`CODE_SIGNING_ALLOWED=NO` archive → 删 PlugIns → `render-entitlements.py` → `codesign` → `check-entitlements.py` 回读校验
- 双 profile 模式：Xcode 签名 + `ExportOptions.plist` 按 Bundle ID 逐条映射

**P1 迁移到自有账号时要做的（清单）**
- [ ] 新建 2 个 App ID：`<你的前缀>.openp2p` 与 `<你的前缀>.openp2p.tunnel`
- [ ] 两者都开 App Groups + Network Extensions(packet-tunnel-provider) + Personal VPN
- [ ] 生成 2 份 Ad Hoc/Development profile（或改用 ASC API Key 自动生成）
- [ ] 替换仓库 secrets：证书、p12 密码、两份 profile、Team ID
- [ ] `strip_extension` 设为空（走双 profile 作业）
- [ ] TestFlight 上 10 台内测设备验证：连接、断线重连、后台常驻、转发

## 6. 风险与对策

| 风险 | 影响 | 对策 |
|---|---|---|
| App Store 审核（VPN 类） | 上架延迟 | 先走 TestFlight，不需要审核；上架材料准备隐私清单与用途说明 |
| openp2p 上游停更（最后 push 2026-09） | 协议变更/无人维护 | 核心已 fork 在仓库内，可独立演进；必要时切 EasyTier 作为数据面 |
| iOS 高版本收紧 NE 权限 | 需要重新申请 | packet-tunnel-provider 目前无审批，付费账号自助开启 |
| 描述文件 UDID 绑定 | 换机即失效 | 用自有账号 + Ad Hoc 全设备，或 TestFlight 免 UDID |

## 7. 下一步（三条，等你选）

1. **走 C 先落地**：我摘掉 NE 依赖，出"管理端 + 仅转发"版本（一份 profile 可签，iOS 26 可用）
2. **走 A 长期解**：你注册 $99 账号 → 我按 P1 清单迁移并出 TestFlight 包
3. **走 B 立刻可用**：我写一份 openp2p → EasyTier 的迁移指南（含配置对照表），手机端直接装 App Store 版本
