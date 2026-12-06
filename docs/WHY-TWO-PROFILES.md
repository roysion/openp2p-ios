# 为什么 VPN 应用需要「两份描述文件」

给卖签名证书的商家看的一页说明。中文在前，English below.

---

## 一句话

**VPN 应用不是一个 App，是「主 App + 扩展包」两个可执行文件，两个 Bundle ID，因此需要两份
provisioning profile。** 一份 profile 只能覆盖一个显式 App ID，这是 iOS 的签名规则，与证书等级无关。

## 结构长这样

```
OpenP2P.app                       ← Bundle ID: app.example.main
│   Info.plist                    ← 主 App，需要 profile A
│
└── PlugIns/
    └── OpenP2PTunnel.appex       ← Bundle ID: app.example.main.tunnel
        Info.plist                ← NSExtensionPointIdentifier =
                                     com.apple.networkextension.packet-tunnel
                                   ← 扩展包，需要 profile B
```

iOS 在安装时会逐个校验嵌套的二进制：

1. 扩展的 Bundle ID **必须以主 App 的 Bundle ID 为前缀**（`xxx` 与 `xxx.tunnel`）；
2. 每个二进制的 `embedded.mobileprovision` 中的 `application-identifier`
   **必须等于它自己的 Bundle ID**；
3. VPN 扩展的那份 profile 还必须包含 `com.apple.developer.networking.networkextension`
   里的 `packet-tunnel-provider`。

## 只有一份 profile 会发生什么

用主 App 的 profile 去签扩展包时，第 2 条就过不去，典型报错：

```
error: "OpenP2PTunnel" requires a provisioning profile with the App Groups
and Network Extensions features. Select a provisioning profile in the
Signing & Capabilities editor. (in target 'OpenP2PTunnel')
```

装到手机上则表现为「能安装、一开 VPN 就失败」：

```
NEVPNErrorDomain error 1
```

`nesessionmanager` 的日志会提到扩展缺少 entitlement 或 profile 不匹配。

## 正确的商家交付物

同一个 Team（证书不变），**两份描述文件**：

| # | Bundle ID | 需要勾选的能力 |
| --- | --- | --- |
| 1 | `app.example.main`（主 App） | Network Extensions（Packet Tunnel）+ App Groups + Personal VPN |
| 2 | `app.example.main.tunnel`（扩展包） | 同上（**必须也是这两项**） |

两份都要绑定同一台设备的 UDID，类型都是 Ad Hoc（`get-task-allow = false`）。

## 可以直接发给商家的话术

**中文**

> 我要签的是一个带 VPN 扩展的 iOS 应用，结构是「主 App + Plugins 里的 .appex 扩展」，
> 两个可执行文件有两个 Bundle ID。iOS 要求每个 Bundle ID 各自一份描述文件，所以需要两份：
>
> 1. 主 App：`<主 App 的 Bundle ID>`（含 Network Extensions 的 Packet Tunnel、App Groups）
> 2. 扩展包：`<主 App 的 Bundle ID>.tunnel`（同样含 Packet Tunnel、App Groups，Team 与设备同上）
>
> 只给一份的话，扩展包签不了，装上会报 `NEVPNErrorDomain error 1`。
> 如果你们的证书套餐只能覆盖一个 Bundle ID，请告诉我是否可以用通配 App ID（`app.example.*`）
> 且该通配能带 Network Extensions；如果不行，那这个应用用你们的证书签不了。

**English**

> I'm signing an iOS app that ships a VPN extension: a host app plus a
> `PlugIns/*.appex` bundle, i.e. **two executables with two bundle identifiers**.
> iOS requires a separate provisioning profile per App ID, so I need two profiles
> on the same team and device:
>
> 1. host app: `<host bundle id>` — with Network Extensions (Packet Tunnel) + App Groups
> 2. extension: `<host bundle id>.tunnel` — same capabilities, same team, same UDID
>
> With a single profile the extension cannot be signed and the app fails at
> runtime with `NEVPNErrorDomain error 1`.

## 实证：Xcode 自己的报错（不是我们的说法）

把一个只覆盖主 App 的 profile 同时指给扩展，xcodebuild 在归档阶段直接拒绝：

```
error: Provisioning profile "AI1WO5CNMZFCZCU6UB8T3P7S" has app ID
"app.meerkat3848.sunstone3531", which does not match the bundle ID
"app.meerkat3848.sunstone3531.tunnel".
(in target 'OpenP2PTunnel' from project 'OpenP2P')
```

同一份配置换成 `.tunnel` 的 profile 后，整条流水线一次通过
（见 [README §5](../README.md) 的签名说明）。Apple DTS 的回答也是同一个意思：

> An app extension has a different bundle ID than its containing app, and hence a
> different App ID. **Each unique App ID needs a profile to authorise it to run.**
> — Quinn “The Eskimo!”, Apple Developer Technical Support
> （[Forums thread 750309](https://developer.apple.com/forums/thread/750309)）

## 附：p12 也有兼容陷阱

部分卖家发来的 `.p12` 用较新的 PKCS#12 参数（PBES2 + AES-256、MAC salt 16 字节）。
Windows 的签名工具能读，但 **macOS 的 `security import` 会报**
`SecKeychainItemImport: Unable to decode the provided data`。

解决办法是重导出一份兼容格式（3DES / SHA1）：

```powershell
certutil -user -f -p <密码> -importPFX My <原文件>.p12
$tp = (Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.Subject -like '*<TeamID>*' })[0].Thumbprint
certutil -user -f -p <密码> -exportPFX -privatekey $tp <新文件>.p12
certutil -user -delstore My $tp      # 用完从用户库里删掉
```

CI 里已经验证：转换后 `security import` 成功、`find-identity` 能列出
`iPhone Distribution: … (TEAMID)`，签名冒烟测试通过。

## 常见误解（可以逐条回）

| 商家的说法 | 实际情况 |
| --- | --- |
| 「我们的证书带网络扩展权限，肯定能签 VPN」 | 权限（entitlement）和覆盖范围（App ID）是两件事。带 NE 权限的 profile 只覆盖一个 Bundle ID，扩展包仍缺 profile |
| 「一份描述文件能签整个 ipa」 | 只能签**一个** bundle。签名工具会自动跳过或错误地重签嵌套的 appex，于是运行时失败 |
| 「用通配 App ID 就行」 | 通配 App ID 一般不能启用 Network Extensions；而且通配 profile 里的 `application-identifier` 是 `team.*`，部分系统组件（含 NE）会拒绝 |
| 「把扩展合并进主 App 就行」 | iOS 的 VPN 必须由 appex 承载，无法合并 |
| 「报错是你的工程配置问题」 | 上文的 Xcode 报错原文就是「该 target 缺描述文件」，属于描述文件覆盖范围不足 |

## 30 秒自检（拿到描述文件后先验，不用 Mac）

```bash
python scripts/inspect-profile.py your.mobileprovision
```

必须同时满足：

- `app id (bundle)` 等于**这个二进制自己的** Bundle ID
- `NetworkExtension entitlement` 列表里有 `packet-tunnel-provider`
- `App Groups` 里包含工程使用的那个 group
- `devices` 里包含目标设备 UDID
- `profile kind` 是 `ad-hoc`（或 development，取决于安装方式）

两分钟后就能知道这份文件能不能用，不必先构建、不必装到手机上试。
