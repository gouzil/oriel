# Oriel 局域网配对

在两台运行 macOS 14 或更高版本的 Mac 上打开 Oriel。接收机可以查看源机单独允许的窗口标题和静态预览。源机可在连接期间逐窗授予或撤回控制权。单窗口连续画面由 ORIE-4 实现（[PR #4](https://github.com/gouzil/oriel/pull/4)，尚待验收和合并）；实际输入和改窗仍由 ORIE-5 接入。

## 运行

在仓库根目录执行以下命令。构建需要 Rust、Cargo 和带 macOS SDK 的 Xcode Command Line Tools。脚本按本机架构生成 App，默认使用临时签名，也可用 `CODE_SIGN_IDENTITY` 指定签名身份。

```bash
PROFILE=release scripts/build-app.sh
open build/Oriel.app
```

## 窗口选择器

接收机已连接源机、源机已允许查看窗口时，点菜单栏的 Oriel 图标，再点 Apps 中的窗口行。面板会显示所选窗口，并在双方支持时请求该窗口的静态预览。配对和逐窗审批入口在面板底部的「局域网设备」。

在单台 Mac 上评审选择器可从仓库根目录运行以下命令。独立的「Oriel 开发预览」只需要带 macOS SDK 的 Xcode Command Line Tools，所有数据来自内存中的示例目录。

```bash
scripts/preview-picker.sh
```

也可以运行 `scripts/preview-picker.sh --build`，在 Finder 中打开 `build/picker/OrielPickerPreview.app`。应用按本机架构构建，使用独立的应用标识。

在 Studio Mac 下点「版式校样.pdf」，切换到 Recent，确认第一行和底部的选择都是这份文件。点 Air Mac 的「访谈提纲」可以切换来源。历史窗口关闭或观看许可失效时，Recent 只给出重新选择的提示，点「返回 Apps」即可重新浏览。历史只在本次运行内保存，条目只记录设备指纹和窗口 ID。

```bash
scripts/preview-picker.sh --test
scripts/preview-picker.sh --render build/picker-images
```

`--render` 从一个离屏原生窗口导出 Apps 和 Recent 两张 PNG。示例独立编译，正式应用从当前 UniFFI 会话的 `AccessSnapshot` 构建 `WindowCatalog`。

## 单窗口画面

接收机已连接源机、源机允许查看窗口时，在选择器点该窗口的一行即开始观看。底栏显示正在观看的窗口和「停止观看」，首帧到达前显示「连接中…」，收到统计后改为显示帧率、码率、网络与解码耗时、丢帧。

源机用 ScreenCaptureKit 的单窗口过滤器（`SCContentFilter(desktopIndependentWindow:)`）采集所选窗口，VideoToolbox 实时编码 HEVC，编码后的帧带 24 字节帧头（帧序号、分片序号、帧长、发送时刻）切成 QUIC datagram，走配对后的同一条加密连接，不占用可靠控制流。接收机只保留最新一帧，未收齐或已被新帧取代的旧帧直接丢弃并分别计数，再交给 VideoToolbox 解码。点击后接收端立即打开原生窗口，标题栏状态行显示「连接中…」，首帧解出后按画面像素尺寸调整窗口并置于前台；窗口标题为「设备名 · 窗口标题」，左上角显示来源字母与颜色标记。

源机面板在发送时显示「<设备名> 正在观看」、画面档位（自动 / 60 fps / 30 fps / 15 fps，对应 10 / 6 / 3 Mbps；自动档随源应用前后台切换 60 / 30 fps）、实时帧率、码率、耗时与「停止共享」。停止共享或源机撤回观看后，两端都会停止发送并关闭接收窗，接收端提示「来源已停止共享」。

应用启动时若缺少屏幕录制权限，会主动触发一次系统提示，使 Oriel 出现在系统设置的「屏幕与系统音频录制」列表中。

## 单窗口画面验收

用两台测试 Mac 连接同一个局域网，一台作源机，另一台作接收机；记录两端 macOS 版本与构建号、Oriel 版本。源机打开两个内容不同的窗口 A 和 B，只对 A 开启观看。

| 步骤 | 两端应观察到的结果 |
|---|---|
| 缺录屏权限 | 源机首次打开且未授予屏幕录制时，出现系统录屏提示；在「屏幕与系统音频录制」中允许并重新打开应用后，源机面板才列出窗口。 |
| 开始观看 | 接收机在选择器点 A 的一行。接收端先显示「连接中…」，随后原生窗口显示 A 的画面，标题为「设备名 · 窗口标题」，只出现 A，不出现 B 或桌面。记录从发送到显示的首帧耗时。 |
| 画质档位 | 依次切换 60 fps、30 fps、15 fps（另测自动档及前后台切换），每档运行 3×60 秒，记录两端显示的帧率、码率、网络与编解码耗时、丢帧。 |
| 停止共享 | 源机面板点「停止共享」，接收窗关闭并提示「来源已停止共享」；重新点行可再次观看。 |
| 截图 | 首帧后的接收窗、源机面板（观看者、档位、统计）、停止共享后的接收端状态，以及缺录屏权限时的系统提示。 |

目前只完成了 `cargo test --locked --manifest-path crates/oriel-core/Cargo.toml`（6/6 通过）和应用构建（`bash scripts/build-app.sh` 通过），上述真实双机 GUI 验收尚未完成（三档帧率、首帧时间与截图均未采集）。

## 双机验收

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

```bash
cargo test --locked --manifest-path crates/oriel-core/Cargo.toml
scripts/build-app.sh --test
build/access-checks --check-keychain
python3 scripts/check-pairing.py
python3 scripts/check-pairing.py --bonjour
```

脚本启动两个独立进程并重启双方，使用临时身份库、测试窗口和可切换的权限。`--bonjour` 通过独立的 DNS-SD 测试服务发现进程。`scripts/build-app.sh --test` 目前尚未把 `Sources/Picker/*.swift` 和 `Sources/App/ViewerWindow.swift` 加入测试目标编译，会因找不到 `ViewerWindow` 等符号而失败，详见 [docs/oriel-tasks.md](../../docs/oriel-tasks.md)。可用以下命令限制两个测试进程的 IP 出站连接，只允许回环，并保留系统 Bonjour 服务。

```bash
sandbox-exec -p '(version 1) (allow default) (deny network-outbound (remote ip "*:*")) (allow network-outbound (remote ip "localhost:*"))' python3 scripts/check-pairing.py --bonjour
```
