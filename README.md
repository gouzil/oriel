# Oriel

在同一局域网内，把另一台 Mac 上获准共享的**窗口**以原生窗口的形式显示在本机——不共享整个桌面，也看不到桌面上的其它内容。接收端可从菜单栏的窗口选择器同时打开多个已授权窗口；源机在连接期间逐窗授予或撤回观看与控制的许可。

![窗口选择器（Apps）](docs/images/oriel-apps.png) ![窗口选择器（Recent）](docs/images/oriel-recent.png)

*上图为原生窗口选择器的开发预览，使用的是内置示例数据（非双机串流实拍）。Apps 按来源 Mac 分组浏览可观看的窗口，每行显示窗口所属应用的图标；Recent 列出本次运行中最近选择过的窗口，方便再次打开。*

正式菜单一次连接一台来源 Mac。同一台 Mac 可同时打开多个已授权窗口。断开时，Apps 可在「选择来源 Mac」列表中搜索附近有连接权限的已配对来源；首次配对点「局域网设备」。切换来源前，在设备页点「结束连接」会关闭当前会话的投送窗口，随后再从 Apps 连接另一台 Mac。上图的两台来源用于演示分组。

## 快速开始

### 准备

- 两台 Mac 位于同一局域网，系统为 **macOS 14 或更高版本**；
- 配对、静态预览与窗口选择器都只要求 macOS 14；
- **连续画面**（实时视频）需要两端都使用支持作用域视频的版本并运行 **macOS 14.2 或更高版本**；较旧的应用或系统仍可配对和查看已授权的静态预览，但不会协商连续画面。

构建需要带 macOS SDK 的 Xcode Command Line Tools，以及 Rust 和 Cargo。脚本按本机架构生成 App，默认使用临时签名，也可用 `CODE_SIGN_IDENTITY` 指定签名身份。

```bash
PROFILE=release scripts/build-app.sh
open build/Oriel.app
```

### 第一次看见共享窗口

1. 在两台 Mac 上打开 Oriel。系统询问本地网络权限时两台都允许。
2. 菜单栏点 Oriel 图标 →「局域网设备」，在「附近的 Mac」找到对方并「请求配对」。两台 Mac 当面核对一致的三组配对码，接收机点「配对码一致」，源机点「批准接收设备」。
3. 在源机需要共享窗口时，点「打开屏幕录制设置」，由系统询问并提供屏幕录制权限；授权后需退出并重新打开 Oriel（面板里有「重新启动 Oriel」），源机面板才会列出可共享的窗口。仅作为接收机观看窗口时**不需要**屏幕录制权限。
4. 源机在面板中为想要共享的窗口打开「允许查看」开关。窗口下方的状态显示「只读」；控制权默认不授予。
5. 接收机再次点菜单栏 Oriel 图标，在 **Apps** 中点该窗口的一行。接收端**立即**打开一个原生窗口，窗口内状态行先显示「连接中…」，首帧解出后再按源窗口逻辑尺寸呈现并置于前台。工具条显示来源、控制状态、接收入队帧率和本次首帧入队耗时。点「局域网设备」展开「观看统计与设置」可查看测量详情，并在支持时为新窗口开启弱网纠错。窗口顶部工具条提供「自动 / 50%–200%」缩放菜单：自动按源窗口逻辑尺寸显示，手动缩放只改变接收端显示比例。

观看期间，源机面板会显示正在观看的窗口数、画面档位、停止共享按钮，以及本机编码侧的帧率、HEVC 载荷码率和编码回调时延 p50。停止共享或撤权后，对应接收窗关闭；多窗口时其余窗口继续独立传输。

窗口控制默认关闭；源机在「局域网设备」中明确批准某个窗口后，接收端可在投送窗口内点击、拖动、滚动、发送 `⌘F` 并拖动窗框同步源窗尺寸。自动缩放且接收窗口已聚焦时拖动窗框会同步源窗尺寸，源机拒绝改窗时恢复拖动前的尺寸与比例；手动缩放或未聚焦时拖动只缩放画面，不改源窗。接收窗口失去键盘焦点、源机撤销辅助功能、目标窗口最小化或身份验证失败时会自动降回只读并显示原因。源窗在后台或被遮挡时可定向点击，也可操作归属已核实且支持辅助功能动作的竖向滚动区。拖动和原生滚轮投递需要源窗聚焦及落点无遮挡。

## 功能

- **局域网发现与当面配对**：通过 Bonjour（`_oriel._udp.local.`）发现设备，双端当面核对由当次 TLS 1.3 会话导出的配对码后建立双向认证的加密直连。
- **按窗口授权**：源机只发送「许可 ∩ 当前可见窗口」的画面；可逐窗授予或撤回观看与控制，也可以随时撤销对设备的信任。
- **原生窗口选择器**：菜单栏 Apps / Recent 两种浏览方式、按来源 Mac 分组、应用图标与来源配色、搜索、最近窗口记录。
- **多窗口连续画面**：每个授权窗口使用独立 stream，源端独立采集/编码，接收端独立重组/解码并显示在各自原生窗口；ScreenCaptureKit → VideoToolbox HEVC → 32 字节帧头分片 → QUIC datagram 经同一加密连接送达。
- **弱网与并发配额**：可选单分片 XOR FEC 可在丢一个分片时恢复整帧；并发上限按内存分级，3 路起自动降档，编码器创建失败时明确拒开而不是静默黑屏。
- **窗口控制与重连**：控制事件带单调序号、授权版本和接收窗口焦点，源端逐次复核辅助功能、窗口身份和焦点；控制链路断开后按退避策略重连，旧连接帧和输入队列全部丢弃，首个新关键帧后才恢复画面。
- **静态预览**：在双方未协商连续画面时，可请求获准窗口的 JPEG 预览。
- **会话隔离基线**：源会话身份包含系统启动会话 UUID、源进程及其启动时间、系统窗口 ID；每次授权快照变更都会使旧预览失效，源机每 250 毫秒复核系统权限变化。

## 架构

```
apps/Oriel        SwiftUI 应用：菜单栏、设备与配对视图、窗口选择器、源机面板、接收端窗口
crates/oriel-core Rust 核心：QUIC（quinn）+ TLS 1.3 双向认证、TLV 可靠控制流、
                  QUIC datagram 视频收发，经 UniFFI 生成 Swift 绑定
docs/             任务进度与画质验收证据
scripts/          构建、配对回归、选择器预览、编码器基准
experiments/      Fixed 单窗口生命周期与焦点投递实验样机
```

- **控制通道**：一次双向认证的 QUIC 连接承载可靠的 TLV 控制流（握手、配对、授权快照、预览请求）。
- **视频通道**：编码帧带 32 字节帧头（stream、帧序号、分片序号、帧长、源端画面时间）切成 QUIC datagram 发送；可选追加一个 XOR parity datagram。接收端按 stream 独立保留最新一帧，未收齐或被新帧取代的旧帧直接丢弃并分别计数。
- **身份与信任**：两台 Mac 分别在钥匙串保存本机身份、对端 SHA-256 公钥指纹、授权方向和按设备划分的观看许可。配对后的每次连接都验证 TLS 私钥持有证明与已保存的指纹。

## 安全与隐私

- 配对码在每次会话中当场导出并当面核对；客户端会校验对端公钥指纹，设备换钥后需重新建立信任。
- 观看许可绑定系统启动会话、源进程及其启动时间、系统窗口 ID；仅在连接的当前会话内有效的控制许可需要逐窗批准。
- 详细授权边界见 [apps/Oriel/README.md](apps/Oriel/README.md) 的「授权边界」一节。

## 测试

Rust 核心单测与 Swift 独立检查不采集屏幕、不启动串流，可在本机直接运行：

```bash
cargo test --locked --manifest-path crates/oriel-core/Cargo.toml
scripts/build-app.sh --test
build/video-metrics-checks
build/video-quality-checks
build/source-scope-checks
build/viewer-scope-checks
build/access-checks --check-window-control-loopback
build/access-checks --check-window-control-unavailable
build/access-checks --check-reconnect-backoff
build/access-checks --check-dial-addresses
build/access-checks --check-source-inventory
build/access-checks --check-capture-geometry
build/access-checks --check-viewer-layout
build/access-checks --check-ax-window-match
build/access-checks --check-open-click
build/access-checks --check-covered-click  # 非激活测试面板，手工分发，无系统注入
build/access-checks --check-scoped-video-schema
build/access-checks --check-scoped-video-compatibility
build/access-checks --check-video-loopback
build/access-checks --check-video-start-retry
build/access-checks --check-video-stream-quota
```

涉及钥匙串或本地配对回归的检查在专用测试环境中单独运行：

```bash
build/access-checks --check-keychain
python3 scripts/check-pairing.py
python3 scripts/check-pairing.py --bonjour
```

- `build/decoder-checks`：接收端解码状态机回归（1080p 合成画面，需 HEVC 硬编码能力的 Mac）。
- `build/oriel-encoder-benchmark --encoder-slots`：扫描 1–16 路预创建编码器槽位（需先运行 `scripts/build-app.sh --benchmark-encoder`）；它不测持续 1080p 并发或端到端串流。
- `scripts/encoder-benchmark/`：可重复的 1080p HEVC 编码器基准。它测量的是**编码器本身**的吞吐与长稳，不是端到端串流或可见帧率；结果不能当作产品化性能承诺。方法与实测数据见 [docs/oriel-quality-validation.md](docs/oriel-quality-validation.md)。
- 画质实测矩阵（15 / 30 / 60 / 自动档、点选至首帧入队时延、双机截图）的验收步骤与「已实测 / 待实测」状态见上文的画质验收文档。

单机评审窗口选择器可运行 `scripts/preview-picker.sh`（使用内置示例数据的独立预览应用），并可离线导出本文开头的两张截图：

```bash
scripts/preview-picker.sh --build
scripts/preview-picker.sh --render build/picker-images
```

## 项目结构

```
apps/Oriel/             应用源码与测试（菜单栏、配对、选择器、观看、源机面板）
crates/oriel-core/      Rust 核心（QUIC/TLS、视频收发、UniFFI 绑定）
docs/                   oriel-tasks.md（任务与进度）、oriel-quality-validation.md（画质验收与证据）
experiments/fixed-window/   Fixed 单窗口生命周期与焦点投递实验
scripts/                构建、回归与基准脚本
```

## 状态与路线图

- ✅ 已合并：局域网发现、当面配对与授权（PR #1）；原生窗口选择器（PR #2）；Fixed 窗口生命周期与焦点验证（PR #3）；单窗口连续画面（PR #4）。
- ⏳ 单窗口画面已实现，**两台物理 Mac 的画质实测（60 / 30 / 15 / 自动档、点选至首帧入队时延）尚未进行（待实测）**。
- ⏳ 窗口控制与断线恢复（点击、拖动、滚动、`⌘F`、改窗和退避重连）已实现并通过合成/回环检查，**物理双机 Safari、TCC 与弱网验收仍待完成**。
- ⏳ 多窗口与弱网优化（多路并发、FEC、并发配额与自动降档）已实现并通过单机回环/单元检查（PR #17），M4 上 1/2/5/10 路 1080p 合成编码阶梯全部按计划交付；**1/2/5/10 路物理双机、0/1/5% 真实网络丢包与 100→10 Mbps 阶跃验收仍待完成**。

任务级进度见 [docs/oriel-tasks.md](docs/oriel-tasks.md)（2026-12-23 的快照，合并或验收完成后需手动同步更新），实时状态以 Git 历史与本文件「状态与路线图」一节为准；画质验收与基准证据以 [docs/oriel-quality-validation.md](docs/oriel-quality-validation.md) 为准；应用级运行与验收说明见 [apps/Oriel/README.md](apps/Oriel/README.md)。
