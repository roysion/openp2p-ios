# 架构与协议细节

本文记录 iOS 端真正改了什么、为什么这么改，以及和上游 openp2p 的关系。
所有补丁都在 `gosrc/`，协议层一行未动。

## 1. 上游机制速查（读源码后的结论）

| 主题 | 结论 | 位置 |
| --- | --- | --- |
| 控制通道 | `wss://api.openp2p.cn:27183/api/v1/login?node=&token=&version=&ipv4=&ipv6=&nattype=&sharebandwidth=`，备用端口 465 | `core/p2pnetwork.go` |
| 报文头 | `uint32 DataLen + uint16 MainType + uint16 SubType`，小端，JSON body（`MsgP2P` 的 data 类消息是裸字节） | `core/protocol.go` |
| 节点 ID | `crc64(ISO, nodeName)` | `core/protocol.go:NodeNameToID` |
| NAT 探测 | TCP/UDP 探测端口 27180/27181；`PublicIPPort = nodeID%8192+1025` | `core/protocol.go`, `core/nat.go` |
| 隧道 | 先握手建立 underlay（QUIC/KCP/TCP），再套 AES-16 + 16B padding；心跳 10s | `core/p2ptunnel.go` |
| 中转授权 | relay 节点用 TOTP（hmac-sha256，按服务端时间校正）校验一次性 token | `core/handlepush.go:handleConnectReq` |
| P2PApp | 本地 `listen(SrcPort)` → `MsgOverlayConnectReq{DstIP,DstPort,Protocol}` → 对端连目标服务 → 双向中继 | `core/p2papp.go:listenTCP` |
| SDWAN | 服务端下发 `SDWANInfo{Gateway,Mtu,Nodes[{name,ip,resource}]}`；本机起 tun，按 `internalRoute` 把 IP 包投给对应节点；`resource` 表示该节点能到的内网网段 | `core/sdwan.go` |
| 配置下发 | 控制台的编辑通过 `MsgPushEditApp` / `MsgPushEditNode` / `MsgPushSwitchApp` 推到客户端，本地写 `config.json` | `core/handlepush.go` |

## 2. iOS 为什么不能直接用 macOS 的 tun 实现

上游 `core/optun_darwin.go` 用 `wireguard-go` 的 `tun.CreateTUN("utun")` 再 `exec ifconfig/route`。
iOS 网络扩展里：

- 没有 utun 设备可以自己创建 —— 接口由系统创建，只给扩展一个 `NEPacketTunnelFlow`；
- 不能 `exec` 任何二进制（沙盒直接拒绝）；
- 不能用 `route`/`ifconfig` 改系统路由 —— 只能通过 `NEPacketTunnelNetworkSettings` 声明。

所以 iOS 的数据面是"通道式"的，和 Android VpnService 的桥接方式同构。

## 3. 补丁清单

### 3.1 `core/optun_darwin.go`

```go
//go:build darwin && !ios
```

iOS 下 `GOOS=ios` 隐含 `darwin` 构建标记，不加这条约束，macOS 的实现会被编进 iOS，
`exec.Command` 与 `CreateTUN` 都会失败。

### 3.2 `core/optun_ios.go`（新增）

- 常量与 Android 保持一致：`PIHeaderSize=0`、`ReadTunBuffSize=2048`、`ReadTunBuffNum=16`
- 三个 channel：`IOSReadTun`（扩展 → 核心）、`IOSWriteTun`（核心 → 扩展）、`IOSStopTun`（关闭信号）
- `Read/Write` 用 `select` 阻塞，隧道停止时立刻返回错误，避免扩展退出时卡住
- `IOSSSDWANConfig` 复用 `AndroidSDWANConfig` 通道，超时可返回，扩展能干净退出
- `setTunAddr/addRoute/delRoute/delRoutesByGateway` 全部 no-op：iOS 的地址与路由由
  `NEPacketTunnelNetworkSettings` 承担

### 3.3 `core/ios_support.go`（新增）

宿主桥，全部 JSON in / JSON out，避免 gomobile 需要中间结构体：

| 函数 | 说明 |
| --- | --- |
| `IOSRun` | `RunAsModule` + 在线维持协程（对应 Android 服务的 `while (network.connect())` 循环） |
| `IOSStop` | 关闭 tun 通道 + `GNetwork.close(false)` |
| `IOSState` | `{running, online, error}` |
| `IOSStatusJSON` | 节点 / 用户 / NAT / 公网 IP / SDWAN 名称网关 MTU / 成员（含 self 标记） |
| `IOSAppsJSON` | 每条转发的 `linkMode`、`relayMode`、`relayNode`、`active`、`error`、连接与重试时间 |
| `IOSAddApp` / `IOSDeleteApp` / `IOSSetAppEnabled` | 直接操作 `gConf`（会写 `config.json`），并触发 `runAll` 立刻生效 |
| `IOSSetNodeName` / `IOSSetShareBandwidth` / `IOSSetServerHost` | 改本地配置并落盘 |
| `IOSLogTail` | 读 `log/openp2p.log` 尾部 |
| `IOSMTU` | 隧道 MTU（默认 1420，取 SDWAN 下发值） |

安全默认值：`IOSAddApp` 在 `Whitelist` 为空时填 `127.0.0.1`，即只监听回环。

### 3.4 `core/common.go`

新增 `isIOS()`（`runtime.GOOS == "ios"`）与 `isMobile()`。后者替换了原先散落的
`!isAndroid()` 判断：在移动沙盒里 `os.Exit(9)` 只会让系统重启扩展，属于错误的自愈手段；
移动端改为"记录并等待重连"。

### 3.5 `core/sdwan.go`

```go
if isAndroid() || isIOS() { AndroidSDWANConfig <- ... }
```

SDWAN 配置变化时把 JSON 推给宿主（Android VpnService / iOS packet tunnel），
宿主据此重建接口与路由。

### 3.6 `core/util_darwin.go`

`getOsName()` 在 iOS 下直接返回 `"iOS"`：`sw_vers` 不存在，且 `exec` 在扩展里不可用。

### 3.7 `core/bandwidth.go` + `core/overlay.go`（新增计数器）
速率显示必须来自真实字节数，不能让 UI 估算：

| 计数器 | 打点位置 | 语义 |
| --- | --- | --- |
| `tunRxBytes` | `optun_ios.go` 的 `Read`（tun → core） | App 上行 |
| `tunTxBytes` | `optun_ios.go` 的 `Write`（core → tun） | App 下行 |
| `fwdRxBytes` | `overlay.go` 的 `overlayConn.run` 读出数据后 | 端口转发上行 |
| `fwdTxBytes` | `overlay.go` 的 `overlayConn.Write` 写成功后 | 端口转发下行 |

`Bandwidth()` 一起返回 `uptimeMs`（进程内单调时钟），宿主用两次采样的差分算速率，
不依赖手机自己的时钟。`IOSRun` 启动时 `ResetBandwidth()`，避免切换配置后显示上一轮流量。

### 3.8 `iosapi/`（新增，gomobile 绑定层）

只暴露三个函数，减少生成的 Objective-C 选择器数量：

```go
func Call(request string) string     // {"op":"...","args":{...}} → {"ok":bool,"result":...,"error":...}
func ReadPacket(timeoutMs int) []byte
func WritePacket(data []byte) bool
```

`Call` 内部有 `recover()`，核心 panic 会被转换成一条错误回复，不会静默杀死扩展。
**gobind 生成的是什么（已实测确认）**：包级导出函数生成的是**顶层 C 函数**，不是 ObjC 类方法：

```objc
FOUNDATION_EXPORT NSString* _Nonnull IosapiCall(NSString* _Nullable request);
FOUNDATION_EXPORT NSData*   _Nullable IosapiReadPacket(long timeoutMs);
FOUNDATION_EXPORT BOOL      IosapiWritePacket(NSData* _Nullable data);
```

所以 Swift 侧写 `IosapiCall(...)` / `IosapiReadPacket(...)` / `IosapiWritePacket(...)`。
（最初按 `Iosapi.call(...)` 写，编译不过；本地执行
`gobind -lang=go,objc -outdir out ./iosapi` 生成头文件后纠正。）

绑定前提与坑：

- 被绑定的 module（`gosrc/go.mod`）必须有 `golang.org/x/mobile`，否则 gobind 报
  `unable to import bind: no Go package in golang.org/x/mobile/bind`。
- **不要跑 `gomobile init`**：它会 `go install gobind@latest`，而当前 latest 要求 Go ≥1.26；
  本项目锁 Go 1.20，脚本改为预装固定 commit 的 gomobile/gobind 并跳过 init。
- `gomobile bind` 只需要 `gobind` 在 PATH 上，不需要 init 的任何产物。

## 4. Swift 侧

### 4.1 主 App

- `AppModel` 是唯一状态源：配置、隧道状态、状态快照、转发列表、日志
- 每 2 秒读扩展写的 `status/<profileID>.json`（`Vision`：不做轮询 RPC）
- 转发的新增/删除/启停走 `NETunnelProviderSession.sendProviderMessage`；
  隧道未启动时写入 `commands/<profileID>.json` 队列，下次启动由扩展回放（写进 Go 的 `config.json` 就持久化了）
- 多配置隔离：每个 profile 一个目录 `<profileID>/`，里面是核心自己的 `config.json` 与日志

### 4.2 隧道扩展

- `startTunnel`：解析 `providerConfiguration["config"]` → 启动核心 → 回放命令队列 →
  等待首个 SDWAN 推送（最长 6 秒）→ 建接口 → 启动双向泵 → 回复系统
- 若账号没有 SDWAN 成员关系：建一个"无路由"接口（`10.255.255.2/30`，默认路由排除），
  这样扩展活着、回环端口转发照常工作，SDWAN 配置一旦到达就重建接口
- `configQueue` 上有一个阻塞循环等 SDWAN 推送变化，变了就重建接口（地址/路由/MTU 变化时才重建，
  用 `signature` 去重）
- 包泵：`readPackets` 递归读取 → `Iosapi.writePacket`；反向在专用队列里
  `Iosapi.readPacket(400ms)` → `writePackets`，`autoreleasepool` 包住每一轮以压住内存峰值

### 4.3 路由计算（`TunnelNetworking`）

输入：SDWAN JSON + 本机节点名 + 当前物理网段（getifaddrs）。

1. 解析 `Gateway`（如 `10.2.3.254/24`）得到虚拟网段与掩码
2. 在 `Nodes` 里找 `name == 本机节点名` 拿到自己的虚拟 IP
3. `includedRoutes` = 虚拟网段 + 各节点 `resource` 网段（跳过与本地物理网段重叠的，避免黑洞）
4. `excludedRoutes` = 本机所在物理网段（防止控制服务器流量被绕进隧道）
5. DNS 用 `223.5.5.5` / `119.29.29.29`（与 Android 端一致）

## 4.4 凭据与生物识别

```
填写/更换 token
   └─ TokenVault.save(token, requireBiometrics:)   → 钥匙串条目
                                                        ├─ 关闭：AfterFirstUnlockThisDeviceOnly
                                                        └─ 开启：SecAccessControl(.biometryCurrentSet)

点击连接
   ├─ biometricsRequired ? LAContext.evaluatePolicy → 得到已认证 ctx
   ├─ TokenVault.load(context: ctx)                 → token（不再二次弹窗）
   └─ NETunnelProviderProtocol.providerConfiguration["config"] = TunnelConfig(token)
            └─ 系统保存 VPN 配置 → 扩展启动时读取
```

设计取舍：

- **扩展不读钥匙串**。扩展进程没有 UI，任何需要用户交互的钥匙串条目光它读不到；把 token 放进
  `providerConfiguration` 是对的做法 —— 系统会把它和自己的 VPN 配置一起保护，且 App 只有在
  生物识别通过后才会写入。
- **`profiles.json` 永远不会出现 token**：`Profile.encode(to:)` 只写 `hasToken` 布尔，
  历史版本留下的 token 在 `ProfileStore.migrateLegacyTokens` 里迁进钥匙串后从文件抹掉。
- **切换开关不是装饰**：`AppModel.setBiometricRequirement` 会先认证、读出 token，再按新保护方式
  重新写回条目，所以 ACL 真的变了。
- `TokenVault.hasToken` 用 `kSecUseAuthenticationUIFail` 做存在性检查，避免弹窗刷屏。

## 4.5 IPv6 寻址（ULA）

openp2p 的 `SDWANInfo.Nodes[].IP` 是 IPv4，协议里没有 v6 地址字段。因此 iOS 侧的 IPv6 分两层：

1. **客户端侧寻址（已实现）**：`TunnelNetworking.ULA.addressing(network:virtualIPv4:)` 用
   FNV-1a 把网关 CIDR 哈希成 40 bit global ID，拼成 `fdxx:xxxx:xxxx::/64`；接口标识取虚拟 IPv4，
   于是 `10.2.3.5` → `fdxx:xxxx:xxxx::a02:305`。同一个设备永远得到同一个地址。
   `NEIPv6Settings` 只把该 `/64` 作为 `includedRoutes`，不设默认路由 —— 这样 v6 不会抢走
   正常上网流量，也不会因为只有 v4 的隧道而把 v6 黑洞掉。
2. **端到端 v6（未实现，属上游范围）**：需要 SDWAN 协议下发 v6 地址/路由，并且核心的
   `IPTree` 要支持 v6（现在是 `uint32`）。到时只需把 ULA 换成服务端地址，Swift 侧不用改。

## 4.6 IPv6 ↔ IPv4 转换（NAT46，默认关闭）

`gosrc/core/ios_nat46.go` 是一个**无状态**翻译器，只在 iOS 数据面启用：

| 方向 | 触发条件 | 动作 |
| --- | --- | --- |
| v6 → v4 | 报文目的地址落在隧道 ULA `/64` 内 | 目的 IPv4 直接取自接口标识（`fdxx:…:a02:305` → `10.2.3.5`），源地址换成自己的虚拟 IPv4，TTL=hop limit，DF 置位 |
| v4 → v6 | 报文目的地址 == 自己的虚拟 IPv4 | 源地址拼成 `ULA(对端 IPv4)`，目的地址拼成自己的 ULA，hop limit=TTL |

TCP/UDP 校验和用 RFC 1624 的增量更新（`HC' = ~(~HC + ~S + N)`，S/N 分别是旧/新伪首部
的 16 位反码和），不做整包重算——`ios_nat46_test.go` 里用「从头计算」的校验和逐位对比，
两个方向都验证过；另有 v6→v4→v6 的往返字节一致测试。

**为什么不需要会话表**：ULAh 的接口标识就是虚拟 IPv4，映射是纯函数；进程重启不会留下失效映射。

**刻意不支持**（直接丢包，避免半吊子实现）：ICMPv6、IPv4 分片（无状态无法重组）、非 TCP/UDP。

**开关链路**：设置页 → `Profile.ipv6Translation` → `TunnelConfig.ipv6Translation` →
扩展 `startTunnel` 里 `IosapiCall({"op":"setIPv6Translate"})` → `SetNAT46(prefix, localV4, true)`。
运行中切换走 `handleAppMessage` 的同名命令，不需要重连。

## 4.7 自动连接（on-demand）

纯 App 侧功能：`App/OnDemandConfig.swift` 生成 `NEOnDemandRule`，由
`TunnelController.installManager` 写入 `NETunnelProviderManager`。
四种模式：关闭 / 任意 Wi-Fi 自动连 / 指定 SSID 名单 / 蜂窝下自动断开（`Disconnect(cellular)` +
`Connect(any)`，按顺序求值）。SSID 名单为空时退化为「任意 Wi-Fi」，不会变成「永不连接」。

## 5. 内存与性能

- 扩展内存预算约 50MB。`ReadPacket` 每次返回一个包的副本，峰值取决于流量；
  400ms 的读超时让空闲时几乎不占 CPU。
- 转发泵每条消息一次 `Data` 拷贝，属于可接受开销；若将来要冲 100Mbps，
  可以改成 `ReadPacketInto(buf)` 复用缓冲（需要 gomobile 支持 `[]byte` in/out）。
- 核心侧 `ReadTunBuffNum=16` 是为了和 Android 行为一致；iOS 每次只取一个包，顺序更好。

## 6. 与上游同步

`gosrc/` 是快照 + 补丁。同步上游时：

```bash
git clone https://github.com/openp2p-cn/openp2p /tmp/upstream
rsync -a --delete /tmp/upstream/core/ gosrc/core/ --exclude optun_ios.go --exclude ios_support.go
# 然后重新套用 §3.1 / §3.4 / §3.5 / §3.6 的 5 处小改
./scripts/go-check.sh
```

补丁点很少，且都在文件顶部或单行判断上，冲突容易手工解决。
