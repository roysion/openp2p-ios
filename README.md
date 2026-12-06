# OpenP2P for iOS

[![ios](https://github.com/roysion/openp2p-ios/actions/workflows/ios.yml/badge.svg)](https://github.com/roysion/openp2p-ios/actions/workflows/ios.yml)

把 iPhone / iPad 作为一台节点接入 [openp2p](https://github.com/openp2p-cn/openp2p) 私有 P2P 网络的
iOS 客户端。功能对齐桌面端与 Android 端：**SDWAN 组网（VPN 模式）**、**P2PApp 端口转发**、
**节点与应用管理**、**状态与日志诊断**。

[English summary ↓](#english)

> 这是 openp2p 的**非官方** iOS 前端。核心网络逻辑复用上游 Go 实现（MIT），
> iOS 端新增的是 Network Extension 数据面、分流路由、以及 SwiftUI 界面。

---

## 1. 它做了什么

| 能力 | 说明 |
| --- | --- |
| SDWAN 组网 | 设备拿到 SDWAN 虚拟 IP，可直接访问其它节点的虚拟 IP，以及节点声明的内网网段（如 `192.168.24.0/22`） |
| 分流式 VPN | 只把虚拟网段 + 各节点 resource 路由进隧道，其余流量继续走 Wi-Fi/蜂窝，不拖慢日常上网 |
| 隧道内 IPv6 | 每个网络分配一个 ULA `/64`（由网关 CIDR 推导），本机地址由虚拟 IPv4 映射而来，如 `fd1a:2b3c:4d5e::a02:305`；只把该 `/64` 导入隧道，v6 不外泄，并可选开启**无状态 v6↔v4 转换**让 ULA 地址真正可用 |
| P2PApp 端口转发 | 在 iOS 本地监听 `127.0.0.1:<端口>`，把对端节点的 SSH / RDP / HTTP / VNC 映射到手机上，任何 App（浏览器、SSH 客户端）都能直连 |
| 应用管理 | 增删改转发规则、启停、编辑目标地址、白名单、强制中转 |
| 状态显示 | 虚拟 IP / 隧道内 IPv6、网关、MTU、NAT 类型、同网段成员、每条转发的链路类型（直连 / 打洞 / 中转）与状态 |
| 实时速率 | 上下行速率 + 最近 2 分钟曲线 + 会话累计流量；字节计数在 Go 核心侧，不靠 UI 估算 |
| 安全 | Token 只存在钥匙串；可开 Face ID / Touch ID 封存，连接前与查看 Token 时都要验证 |
| 两种运行模式 | **VPN 模式**（核心跑在 Network Extension 里，组网 + 转发，需要两份描述文件）/ **仅转发模式**（核心跑在 App 内，只需一份描述文件，无 SDWAN） |
| 自动连接 | 按需启动（on-demand）：任意 Wi-Fi 自动连、指定 Wi-Fi 名单自动连、或蜂窝网下自动断开 |
| 多配置 | 多个 token / 多套节点名，一键切换（例如公司网络与家里网络） |
| 诊断 | 客户端日志按级别着色、可分享导出；一键查看核心版本、NAT 类型、公网 IP |

与官方客户端的差异只有一个：iOS 上所有网络扩展逻辑跑在 `NEPacketTunnelProvider` 里，
而不是独立进程；协议、鉴权、打洞、转发行为完全一致。

## 2. 界面

- 深色玻璃卡片风格，状态胶囊（绿=在线，黄=中转，灰=离线）
- 首页一屏给出：连接开关、虚拟 IP、NAT 类型、网关/MTU、成员列表、转发概览
- 应用页原生滑动操作（启用/停用、删除），点按进入编辑
- 日志页等宽字体 + 级别着色 + 一键分享
- 中英双语（设置里切换）

图标与界面配色由 `scripts/make_icon.py` 统一生成，可复现。

## 3. 架构

```
┌─────────────────────────── iPhone ───────────────────────────┐
│  OpenP2P.app (SwiftUI)                                       │
│    ├─ AppModel / ProfileStore / TunnelController             │
│    └─ NETunnelProviderManager ──start──▶ ┌──────────────────┐ │
│                                          │ OpenP2PTunnel    │ │
│  App Group: profiles.json / status.json  │ (Network Ext.)   │ │
│  <profileID>/config.json  ◀──共享目录──▶ │  PacketTunnel    │ │
│  <profileID>/log/openp2p.log             │  Provider        │ │
│                                          │   ├─ GoBridge    │ │
│                                          │   ├─ Go core     │ │
│                                          │   │  (gomobile)  │ │
│                                          │   └─ packetFlow  │ │
│                                          └──────────────────┘ │
└──────────────────────────────────────────────────────────────┘
```

数据面：

```
App 的流量 → 系统 utun(分流路由) → NEPacketTunnelFlow.readPackets
           → Iosapi.writePacket → Go core → openp2p 隧道(UDP/TCP/QUIC)
                                           → 对端节点

反向：对端 → Go core → Iosapi.readPacket → packetFlow.writePackets → 系统
```

关键实现点（都在 `gosrc/core` 里，上游代码只加了文件、没改协议）：

| 文件 | 作用 |
| --- | --- |
| `core/optun_ios.go` | `go:build ios`，用两个 channel 代替 utun 设备读写；`setTunAddr/addRoute` 变 no-op（路由由扩展交给系统） |
| `core/ios_support.go` | iOS 宿主桥：`IOSRun/IOSStop/IOSStatusJSON/IOSAppsJSON/IOSAddApp/...`，JSON in/out |
| `core/optun_darwin.go` | 加了 `darwin && !ios` 约束，避免 macOS 的 `ifconfig` 逻辑编进 iOS |
| `core/sdwan.go` | SDWAN 配置推送改为 `isAndroid() \|\| isIOS()` |
| `core/common.go` | 新增 `isIOS()` / `isMobile()` |
| `iosapi/` | gomobile 绑定层，只暴露 3 个函数：`Call` / `ReadPacket` / `WritePacket` |

`iosapi` 刻意收窄成 3 个选择器：gomobile 生成的 Objective-C 名字在 iOS 编译前无法被
Swift 校验，接口越少越不容易漂移。`ios/OpenP2P/Tunnel/GoBridge.swift` 是唯一适配点。

## 4. 构建

### 4.1 用 GitHub Actions（无需 Mac，已实测出包）

推送到 `main` 或手动 `workflow_dispatch` 即可。**当前 CI 已验证通过**：run
[47624445981](https://github.com/roysion/openp2p-ios/actions/runs/47624445981) 产出
`OpenP2P-unsigned.ipa`（4.14 MB），内含 `Payload/OpenP2P.app` 与
`PlugIns/OpenP2PTunnel.appex`（8.52 MB，静态链入 Go 核心：`go1.20.14`、`openp2p/core`、`iosapi`）。

`runs-on: macos-15`（Xcode 16.4），流程：

1. 安装 Go 1.20.14 + gomobile（固定版本）+ xcodegen
2. `gomobile bind -target=ios` 生成 `OpenP2PGo.xcframework`
3. `xcodegen generate` → `xcodebuild`（模拟器 + 真机未签名归档）
4. 产物：`OpenP2P-unsigned.ipa`、`OpenP2P.xcarchive`、`OpenP2PGo.xcframework`

> **踩过的坑（都已修）**：
> - `macos-14` 镜像已退役 —— 任务会「一秒被取消、`runner_name` 为空」，换 `macos-15` 才能拿到机器。
> - 通过 Git Data API 推送时若把所有 blob 都写成 `100644`，shell 脚本会丢掉可执行位，
>   CI 报 `./scripts/build-go.sh: Permission denied`。
> - `gomobile init` 会去装 `gobind@latest`，而 2026 年的 gobind 要求 Go ≥1.26；本项目锁 Go 1.20，
>   所以脚本跳过 `gomobile init`，改用固定 commit 预装 gobind。
> - gobind 需要被绑定的 module 里有 `golang.org/x/mobile`，否则报
>   `unable to import bind: no Go package in golang.org/x/mobile/bind`。
> - `Text.foregroundStyle` 返回 `Text` 是 iOS 17 才有的（`prompt:` 参数用不了），要用 `foregroundColor`。

未签名 ipa 需要用你自己的证书重签后才能装（AltStore / Sideloadly / Apple Configurator）。

**签名安装（可选）**：签名任务在单独的 `ios-signed.yml`（手动触发），Secrets 需要
`BUILD_CERTIFICATE_BASE64`、`P12_PASSWORD`、`KEYCHAIN_PASSWORD`、`PROVISIONING_PROFILE_BASE64`、`TEAM_ID`，
产出可直接安装的 `OpenP2P-signed.ipa`。之所以单独一个 workflow：GitHub 不允许在 job 级 `if` 里引用 `secrets`。

### 4.2 本机 macOS 构建

```bash
# 依赖：Xcode 15+、Go 1.20.x、xcodegen
brew install xcodegen
./scripts/build-go.sh release      # 生成 ios/Frameworks/OpenP2PGo.xcframework
./scripts/build-ios.sh             # 生成未签名 ipa
./scripts/build-ios.sh simulator   # 只在模拟器里跑界面
```

### 4.3 Go 核心自检（任意平台，含 Windows）

```powershell
./scripts/go-check.ps1      # Windows
./scripts/go-check.sh       # macOS / Linux
```

会分别以 `windows` / `darwin` / `ios` 三种目标编译核心并跑 `go vet`，确认 iOS 补丁没有破坏其它平台。

### 4.4 推送与 CI（网络受限时也能用）

`github.com:443` 被墙、但 `api.github.com` 可用的环境里，`git push` 连不上。用 Git Data API 推送：

```bash
python scripts/publish.py --token <PAT> --repo openp2p-ios --visibility public --trigger --watch
```

它会建仓库（已存在则复用）、把工作区所有受 git 跟踪的文件按 blob→tree→commit→ref 推上去，
可选触发 `ios` workflow 并在失败时打印编译错误行。

> 网络提示（中国大陆）：`gosrc/go.mod` 依赖较多，建议设置
> `GOPROXY=https://goproxy.cn,direct`、`GOSUMDB=sum.golang.google.cn`。

## 5. 用自己的证书签名

签名相关的四个值全部走 [ios/Config/Signing.xcconfig](ios/Config/Signing.xcconfig)，
CI 用命令行覆盖，**不需要改代码**：

| 变量 | 含义 |
| --- | --- |
| `TEAM_ID` | 描述文件里的 Team ID |
| `APP_BUNDLE_ID` | 宿主 App 的 Bundle ID，必须**等于**描述文件的 App ID |
| `EXT_BUNDLE_ID` | 隧道扩展的 Bundle ID，通常是 `<APP_BUNDLE_ID>.tunnel`，**需要单独一份描述文件** |
| `APP_GROUP_ID` | 必须是描述文件里列出的 App Group 之一 |

`ios-signed` workflow 的 secrets：`BUILD_CERTIFICATE_BASE64`、`P12_PASSWORD`、
`KEYCHAIN_PASSWORD`、`PROVISIONING_PROFILE_BASE64`、`TUNNEL_PROVISIONING_PROFILE_BASE64`、`TEAM_ID`；
Bundle ID / App Group 可用 workflow 输入或仓库 Variables（`APP_BUNDLE_ID`、`EXT_BUNDLE_ID`、`APP_GROUP_ID`）指定。

**为什么必须两份描述文件**（[完整说明，可直接转给商家](docs/WHY-TWO-PROFILES.md)）：iOS 的 VPN 必须由独立的 appex（`NEPacketTunnelProvider`）承载，
appex 的 Bundle ID 必须以宿主 App 的 ID 为前缀，而**一个 ad-hoc / 显式 App ID 的描述文件只匹配一个
Bundle ID**。只签宿主 App 的结果是安装后在启动隧道时报 `Failed to start the tunnel`。
向证书卖家索取时可以直接说：

> 再开一个描述文件，Bundle ID 为 `<你的 App ID>.tunnel`，绑定同一台设备，并同样勾选 Network Extensions 的 `packet-tunnel-provider` 与同一 App Group。

拿到后先本地核对（不需要 Mac）：

```bash
python scripts/inspect-profile.py ~/Downloads/xxx.mobileprovision
# 关注三项：application-identifier、com.apple.developer.networking.networkextension、com.apple.security.application-groups
```

## 6. 安装与使用

1. **必须有 Apple 开发者账号（付费）+ 真机**。Network Extension（`packet-tunnel-provider`）
   权限在免费 Apple ID 下不可用，模拟器也不支持隧道扩展。
2. 在 Xcode 里把 `DEVELOPMENT_TEAM` 改成你的 Team（或 `xcodebuild DEVELOPMENT_TEAM=XXXX`），
   两个 target 的 Bundle ID 改成你自己的（`cn.openp2p.ios` / `cn.openp2p.ios.tunnel`），
   App Group 同步改成 `group.<你的前缀>.openp2p`（改三处：两个 entitlements + `AppGroup.swift`）。
3. 打开 App → 粘贴 [console.openp2p.cn](https://console.openp2p.cn) 「我的」页面里的 Token →
   填节点名（≥8 字符，账号内唯一）→ 保存。
4. 点「开启连接」，系统会弹一次 VPN 配置授权，允许即可。
5. **组网**：到控制台的「网络」里把本设备加入一个 SDWAN 网络，首页就会出现虚拟 IP 与成员列表，
   之后可以直接 `http://10.2.3.x` 访问同网段设备，或访问节点声明的内网网段。
6. **端口转发**：在「应用」页新建规则，例如对端 `Office-PC` 的 `3389` 映射到本机 `23389`，
   然后在 iPhone 的远程桌面 App 里连 `127.0.0.1:23389`。

## 7. 已知限制（如实说明）

- **必须付费开发者账号**：Network Extension 权限无法用免费账号签名，这不是代码能绕过的事。
- **未签名 ipa 不能直接装**：需要重签；签名后 entitlements 必须包含
  `packet-tunnel-provider` 与 App Group。
- **IPv6 需要开启转换**：openp2p 的 `SDWANInfo` 只有 IPv4 字段，隧道内的 IPv6 是我们自己分配的 ULA
  `/64`（网关 CIDR 推导 + 虚拟 IPv4 映射）。只有打开「IPv6 → IPv4 转换」后，App 用 ULA 地址才真能
  访问对端；关掉时 v6 报文在隧道里被丢弃（不会泄漏到物理网卡）。转换是**无状态**的：接口标识就是
  对端虚拟 IPv4，因此不需要会话表。已知不支持：ICMPv6（v6 下 ping 不通）、分片报文、非 TCP/UDP。
- **扩展内存有限**：iOS 给 Network Extension 约 50MB 预算，大流量长连接建议按需开启隧道。
- **Token 存储**：Keychain（`kSecClassGenericPassword`，本机专用）。开启「Face ID 保护」后
  条目带 `.biometryCurrentSet` ACL，换脸/换指纹即失效；隧道扩展不从钥匙串读取，而是从
  `NETunnelProviderProtocol.providerConfiguration` 拿到 token —— 这份配置由 App 在生物识别
  通过之后才写入。
- **P2PApp 监听地址**：iOS 扩展里监听 `0.0.0.0` 没有意义（外部设备访问不到手机回环），
  所以默认只绑 `127.0.0.1`，即"本机自用"模式；局域网其它设备访问请走 SDWAN 虚拟 IP。
- **控制台改动延迟**：控制台对 P2PApp 的增删改通过 push 下发，客户端下一次上报周期内生效。
- **仅转发模式的取舍**：核心跑在 App 进程里，因此不需要 Network Extension，用一份只有单个 App ID 的
  描述文件就能签（包内不含 `PlugIns`）。代价是没有 SDWAN（拿不到虚拟 IP、访问不了对端内网网段），
  且 iOS 挂起 App 时转发会断。切换模式后需要重新连接。

## 8. 目录

```
gosrc/                    openp2p 核心 fork（含 iOS 补丁）+ iosapi 绑定层
ios/
  project.yml             XcodeGen 工程定义（两个 target）
  OpenP2P/App/            SwiftUI 界面（L10n / Theme / AppModel / Views）
  OpenP2P/Tunnel/         NEPacketTunnelProvider、GoBridge、路由计算
  OpenP2P/Shared/         两端共享的模型、App Group 存储、命令队列
  OpenP2P/Resources/      Asset Catalog（图标由脚本生成）
scripts/                  build-go.sh / build-ios.sh / go-check.* / make_icon.py
.github/workflows/ios.yml CI：Go 自检 → gomobile → xcodebuild → ipa
docs/ARCHITECTURE.md      协议与数据流细节
```

## 9. 许可与致谢

- 本仓库代码：MIT（见 `LICENSE`）。
- `gosrc/` 派生自 [openp2p-cn/openp2p](https://github.com/openp2p-cn/openp2p)（MIT），
  保留原作者版权声明；iOS 相关改动见 `docs/ARCHITECTURE.md` 的补丁清单。
- 图标与配色为原创，脚本可复现。

---

## English

An **unofficial** iOS client that joins an [openp2p](https://github.com/openp2p-cn/openp2p)
private P2P network as a real node. The Go core is reused unchanged; the iOS work is the
`NEPacketTunnelProvider` data path, split-tunnel routing and a SwiftUI UI.

- **SDWAN**: the device gets a virtual IP and reaches peers plus their advertised LAN subnets.
- **Split tunnel**: only the virtual subnet and peer resources are routed into the tunnel.
- **P2PApp**: local `127.0.0.1:<port>` listeners forward to a peer's service.
- **Management**: add/edit/enable/delete forwards, whitelist, force-relay.
- **Diagnostics**: link mode per forward (direct / punch / relay), NAT type, shareable logs.
- **Profiles**: multiple tokens, switch in one tap.

Build with GitHub Actions (`macos-14`, no Mac required) or locally via
`scripts/build-go.sh` + `scripts/build-ios.sh`. Installing the VPN extension requires a **paid
Apple Developer account** — the Network Extension entitlement is not available to free Apple IDs,
and the simulator cannot run packet tunnels. Known limitations are listed in section 7.
