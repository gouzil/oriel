# Oriel 局域网配对

在两台运行 macOS 14 或更高版本的 Mac 上打开 Oriel。接收机可以查看源机单独允许的窗口标题、静态预览和多个并发连续画面；源机可在连接期间逐窗授予或撤回控制权。单窗口画面由 ORIE-4 实现（[PR #4](https://github.com/gouzil/oriel/pull/4)，已合并；两台物理 Mac 的画质仍待实测），输入、改窗与断线恢复由 ORIE-5 接入（物理双机 Safari/TCC 验收仍待完成），多窗口、FEC 与并发配额由 ORIE-6（[PR #17](https://github.com/gouzil/oriel/pull/17)）接入。

## 运行

在仓库根目录执行以下命令。构建需要 Rust、Cargo 和带 macOS SDK 的 Xcode Command Line Tools。脚本按本机架构生成 App，默认使用临时签名，也可用 `CODE_SIGN_IDENTITY` 指定签名身份。

```bash
PROFILE=release scripts/build-app.sh
open build/Oriel.app
```

## 窗口选择器

接收机已连接源机、源机已允许查看窗口时，点菜单栏的 Oriel 图标，再点 Apps 中的窗口行。列表按来源 Mac 分组，每行显示窗口所属应用的图标，来源 Mac 用分组标题的颜色标记区分；本机未安装对应应用或旧版本未提供 bundle ID 时使用系统通用应用图标。面板会显示所选窗口，并在双方支持时请求该窗口的静态预览。配对和逐窗审批入口在面板底部的「局域网设备」。

在单台 Mac 上评审选择器可从仓库根目录运行以下命令。独立的「Oriel 开发预览」只需要带 macOS SDK 的 Xcode Command Line Tools，所有数据来自内存中的示例目录。

```bash
scripts/preview-picker.sh
```

也可以运行 `scripts/preview-picker.sh --build`，在 Finder 中打开 `build/picker/OrielPickerPreview.app`。应用按本机架构构建，使用独立的应用标识。

在 Studio Mac 下点「版式校样.pdf」，切换到 Recent，确认第一行和底部的选择都是这份文件。点 Air Mac 的「访谈提纲」可以切换来源。两行应分别显示「预览」和「备忘录」的应用图标。历史窗口关闭或观看许可失效时，Recent 只给出重新选择的提示，点「返回 Apps」即可重新浏览。历史只在本次运行内保存，条目只记录设备指纹和窗口 ID。

```bash
scripts/preview-picker.sh --test
scripts/preview-picker.sh --render build/picker-images
```

`--render` 从一个离屏原生窗口以浅色外观导出 Apps 和 Recent 两张 PNG，便于在不同系统外观下重复生成同一组效果图。示例独立编译，正式应用从当前 UniFFI 会话的 `AccessSnapshot` 构建 `WindowCatalog`。

## 连续画面与多窗口

连续观看需要两端使用支持作用域视频的版本且运行 macOS 14.2 或更高版本。此版本可显式排除子窗口；较旧的应用或系统仍可配对和查看已授权的静态预览，但不会协商连续画面。

接收机已连接源机、源机允许查看窗口时，在选择器点该窗口的一行即开始观看；双方都支持多窗口功能时，可继续选择其它已授权窗口。每个窗口有独立 stream、接收窗、解码器、控制焦点和统计，在「局域网设备」窗口列表中可逐窗停止。底栏显示正在观看的窗口数/摘要和「停止观看」，首帧到达前显示「连接中…」，之后用接收端单调时钟显示「点选至首帧入队」和「入队帧率」。入队指送入原生呈现队列，不等于屏幕实际显示；不报告单向网络延时、接收码率或端到端丢帧。

源机为每个所选窗口创建独立 ScreenCaptureKit 过滤器和 VideoToolbox HEVC 编码器，编码后的帧带 32 字节帧头（stream、帧序号、分片序号、帧长、发送时刻）切成 QUIC datagram，走配对后的同一条加密连接，不占用可靠控制流。采集分辨率跟随源窗实际尺寸并保持其宽高比（按所在屏幕缩放因子换算，在 2560×1600 像素预算内等比缩放并取偶数像素），源窗自行改窗后约 0.5 秒内刷新采集配置，不会把窗口画面加黑边塞进固定比例的输出帧。接收机按 stream 独立只保留最新一帧，未收齐或已被新帧取代的旧帧直接丢弃并分别计数，再交给各自的 VideoToolbox 解码器。点击后接收端立即打开原生窗口，标题栏状态行显示「连接中…」，首帧解出后按画面像素尺寸调整窗口并置于前台；之后画面宽高比变化时窗口随之调整，源机回报的实际窗尺寸与接收端拖动尺寸不一致时以源机实际尺寸为准。窗口标题为「设备名 · 窗口标题」，左上角显示来源字母与颜色标记。

源机面板在发送时显示正在观看的窗口数、画面档位与「停止共享」，以及在本机测得的编码帧率、HEVC 编码载荷码率、最近编码回调时延的 p50。编码载荷不包括网络开销，编码回调时延不是接收端解码或显示耗时。停止共享或源机撤回某个窗口后，对应 stream 停止并关闭接收窗，其余窗口继续；接收端提示「来源已停止共享」。

并发策略是保守上限而不是性能承诺：16 GiB 及以上 Mac 最多 12 路、8 GiB 最多 8 路、其余最多 4 路；1–2 路使用所选档位，3–5 路自动不高于 30 fps/6 Mbps，6 路起不高于 15 fps/3 Mbps。超过配额或 VideoToolbox 无法创建会话时，新窗口请求会收到明确失败状态。接收端可在「弱网纠错（FEC，新窗口生效）」开关中为之后开始的 stream 请求单分片 XOR parity；它最多恢复每帧丢失的一个分片，不代表能修复任意 5% 随机丢包。

以上是指标的测量口径，不是性能承诺。自动档、手动档的实际配置与双端实测结果仍待单独验收。

仅观看时不需要授予屏幕录制权限。源机在已配对的连接中需要共享窗口时，点击「打开屏幕录制设置」，由系统询问权限；没有授权时不会列出可共享窗口。macOS 的屏幕录制权限授予后需要重启进程才生效，面板会提示并可直接点「重新启动 Oriel」。

本地默认构建使用 ad-hoc 签名，TCC 的 designated requirement 会绑定当前二进制的 CDHash；每次重新构建 App 后 CDHash 变化，系统会再次询问屏幕录制权限。需要长期保留授权时，应使用稳定的代码签名身份构建，或在当前构建上完成授权后直接重启而不重新构建。

## 连续画面验收

用两台测试 Mac 连接同一个局域网，一台作源机，另一台作接收机；记录两端 macOS 版本与构建号、Oriel 版本。源机打开两个内容不同的窗口 A 和 B，只对 A 开启观看。

| 步骤 | 两端应观察到的结果 |
|---|---|
| 缺录屏权限 | 仅启动或作为接收机时不出现录屏提示。已配对的源机未获录屏时，点「打开屏幕录制设置」，确认只在此时由系统处理授权；授权后源机面板才列出窗口。 |
| 开始观看 | 接收机在选择器点 A 的一行。接收端先显示「连接中…」，随后原生窗口显示 A 的画面，标题为「设备名 · 窗口标题」，只出现 A，不出现 B 或桌面。记录面板的「点选至首帧入队」时延，另外确认真实画面出现。 |
| 画质档位 | 依次切换 60 fps、30 fps、15 fps（另测自动档及前后台切换），每档运行 3×60 秒，另用持续变化的测试内容记录源端编码帧率、编码载荷码率和 p50，以及接收端的入队帧率；不能用档位名称代替实测结果。 |
| 停止共享 | 源机面板点「停止共享」，接收窗关闭并提示「来源已停止共享」；重新点行可再次观看。 |
| 多窗口 | 同时选择 A 和 B；两端各出现两个独立接收窗/stream，关闭 B 不影响 A；第 3 路起源端档位自动降档，超过机型配额时第 N+1 路明确拒开。 |
| FEC | 新开窗口时分别关闭/开启「弱网纠错（FEC，新窗口生效）」，确认旧窗口配置不变；在受控丢包环境中记录单分片丢失恢复，不把单机回环当作 1%/5% 实网结果。 |
| 截图 | 首帧后的接收窗、多窗口接收端与源机面板（窗口数、档位、统计）、停止共享后的接收端状态，以及缺录屏权限时的系统提示。 |

会话隔离基线已通过 Rust 12 项、Swift 测试构建、正常合成回环和配对回归，且构建产物通过严格签名校验。Mac mini 与隔离 macOS 来宾已通过单窗口 A/B、停止和撤销验收；多窗口/FEC/配额通过单机回环，仍未进行两台物理 Mac 的画质、并发与弱网实测。参见[画质验收矩阵与证据规范](../../docs/oriel-quality-validation.md)。

## 窗口控制与断线恢复

控制权默认关闭。接收机在「局域网设备」点「请求控制」，或在投送窗口标题栏点「请求控制」；源机在辅助功能可用时逐窗批准后，接收机列表显示「打开并控制」，已打开时显示「返回控制窗口」，投送窗口成为键盘焦点时会发送带序号和授权版本的点击、拖动、滚动与 `⌘F`。窗口标题栏显示「只读」「等待源机批准」或「可操作 · 点击画面控制」；源端复核失败时显示具体原因（例如「无法确认源窗口的辅助功能元素」）。拖动接收窗框会同步设置源窗尺寸并刷新采集配置。源端每次处理前复核设备指纹、窗口实例、当前授权、辅助功能、窗口可见性和目标焦点，接收窗失焦或目标被遮挡时只读降级。

控制连接中断时，接收窗保留窗框并显示「正在重连」，可立即重试或结束；源机显示等待接收端重连并可停止共享。重连采用 250 ms 起步、最高 5 秒的指数退避，稳定显示 5 秒后重置；新会话重新验证设备指纹、窗口实例和当前授权，并丢弃旧连接帧与旧输入队列。合成回环、事件序号/焦点门禁和断线重连已通过自动检查；真实双机 Safari、TCC 撤权和 50 ms 回显性能仍按验收表单独记录。

![接收窗口正在重连](../../docs/images/oriel-reconnect.png)

*开发预览：使用内置示例窗口标题渲染的「正在重连」界面，不是双机串流实拍。*

## 双机验收

「附近的 Mac」中，「已批准为接收机」表示本机已批准对方接收。若本机也想接收对方的窗口，仍需点「请求配对」并由对方批准。双方均已批准后显示「已双向配对」。

用两台测试 Mac 连接同一个局域网。在源机打开两个有不同标题的测试窗口 A 和 B。系统询问本地网络权限时，两台 Mac 均需允许。

| 操作 | 两端应观察到的结果 |
|---|---|
| 全新配对 | 接收机在「附近的 Mac」看到源机名、「待审批」和「请求配对」。发起后双方当面核对三组字符，接收机点「配对码一致」，源机点「批准接收设备」。分别复验拒绝、取消和配对码不一致，每次都应回到待审批，接收机没有窗口标题或预览。 |
| 只给录屏 | 源机未获录屏时可打开系统设置，接收机看到「请源机开启屏幕录制」。授予录屏后，在源机仅开启 A 的观看。两端标出「只读」，接收机可以请求 A 的预览，B 的标题和画面保持私有。 |
| 请求和撤回控制 | 在接收机对 A 点「请求控制」。源机开启辅助功能并明确批准 A 后，两端才显示「已授权控制」。源机点「撤回控制」或在系统设置中撤回辅助功能，两端应回到「只读」。再次授予辅助功能后仍需逐窗审批。 |
| 撤回观看 | 在预览可见时分别关闭 A 的观看、撤回录屏、撤销设备信任。接收端应清除预览。撤销信任会结束连接，下一次访问需要重新配对。 |
| 断外网冷启动 | 保持 A 原窗口打开并允许观看。在测试网络拔掉路由器的 WAN 线，保留 LAN 和 Wi-Fi。两端用「退出 Oriel」结束进程，再重新打开。接收机通过 Bonjour 找到源机并点「连接」。记录两端「加密直连」中的本地及对端 IP 和端口、窗口清单、只读状态。两端端点应相互对应，A 再次可见。 |
| 撤信或换钥后冷启动 | 撤信可在对端离线时进行。用新的 macOS 测试用户启动同名 Oriel 可生成另一套设备身份。两种情况都应进入重新审批。 |

现场记录请使用专用测试窗口，保留两端 Oriel 版本、macOS 版本和下表中的实测值。

| 断 WAN 且两端退出后重新打开 | 本地 IP 与端口 | 对端 IP 与端口 | 可见窗口 | 观看／控制状态 |
|---|---|---|---|---|
| 源机 | | | | |
| 接收机 | | | | |

## 授权边界

Bonjour 服务 `_oriel._udp.local.` 发布设备名和公有证书。配对码由当次 QUIC / TLS 1.3 会话的 exporter 派生。配对连接结束后，双方通过新连接验证 TLS 私钥持有证明和已保存的 SHA-256 公钥指纹，再协商支持的功能。两台 Mac 分别在钥匙串保存本机身份、对端指纹、授权方向和按设备划分的观看许可。

观看许可绑定系统启动会话、源进程及其启动时间、系统窗口 ID。源机只发送许可与当前可见窗口的交集。控制许可仅在当前连接有效。源机在处理请求和提交异步预览时复核权限，并每 250 毫秒检查系统权限变化。每次授权快照变更都会使旧版预览失效。

## 本机回归

`scripts/build-app.sh --test` 只构建应用和检查程序，不会自动执行检查。`video-metrics-checks` 验证合成时钟和指标文案，`video-quality-checks` 只检查队列逻辑：切档请求串行处理、保留最新选择、取消后忽略旧结果。两项检查都不采集屏幕，也不测实际帧率。另可用 `build/access-checks --check-nearby-labels` 单独检查配对状态文案，无需联网或访问钥匙串。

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
build/access-checks --check-capture-geometry
build/access-checks --check-viewer-layout
build/access-checks --check-ax-window-match
build/access-checks --check-scoped-video-schema
build/access-checks --check-scoped-video-compatibility
build/access-checks --check-video-loopback
build/access-checks --check-video-stream-quota
```

编码器槽位扫描需先构建基准入口，再显式运行：

```bash
scripts/build-app.sh --benchmark-encoder
build/oriel-encoder-benchmark --encoder-slots
build/oriel-encoder-benchmark --concurrent-ladder
```

`--encoder-slots` 验证本机可同时预创建多少个 640×360、15 fps HEVC 会话；
`--concurrent-ladder` 用 1080p 合成帧验证 1/2/5/10 路在配额档位下各持续 3 秒的交付。
两者都不验证 ScreenCaptureKit 采集、60 秒长稳、真实网络或端到端弱网表现。

以下检查涉及钥匙串或本地配对，请在专用测试环境中单独运行：

```bash
build/access-checks --check-keychain
python3 scripts/check-pairing.py
python3 scripts/check-pairing.py --bonjour
```

`check-pairing.py` 启动两个独立进程并重启双方，使用临时身份库、测试窗口和可切换的权限。`--bonjour` 通过独立的 DNS-SD 测试服务发现进程。测试目标包含 Picker 和 ViewerWindow 的依赖。可用以下命令限制两个测试进程的 IP 出站连接，只允许回环，并保留系统 Bonjour 服务。

```bash
sandbox-exec -p '(version 1) (allow default) (deny network-outbound (remote ip "*:*")) (allow network-outbound (remote ip "localhost:*"))' python3 scripts/check-pairing.py --bonjour
```

### 接收端解码回归（无需配对）

运行 `scripts/build-app.sh --test` 后执行 `build/decoder-checks`。检查用本机
VideoToolbox 编码的 1080p 合成画面；需要支持 HEVC 硬编码的 Mac。原生对照走真实
解码；状态机用普通错误回调验证同格式关键帧恢复，并验证换格式后拒绝排队的旧回调。
测试不运行窗口、不读取屏幕、不联网，不验证已进入显示层的帧或肉眼可见画面。
