# Oriel 任务与当前进度

本文件是 2026-12-15 的快照。实时状态以 Multica 项目「Oriel 首版」下的 issue（ORIE-1…ORIE-8）为准；本文件只记录截至该日期的进度、缺口和验证方式。

## 依赖链

- 主链：ORIE-1 → ORIE-2 / ORIE-3 / ORIE-7 / ORIE-8 → ORIE-4 → ORIE-5 → ORIE-6。
- 阻塞关系：ORIE-4 blocked_by ORIE-2、ORIE-3；ORIE-5 blocked_by ORIE-4；ORIE-6 blocked_by ORIE-5。
- 层级关系：ORIE-7 是 ORIE-4 的子任务（先交付仅用示例数据的原生选择器）；ORIE-8 是 ORIE-7 的子任务（把选择器实机截图补进 PR #2）。
- ORIE-2 与 ORIE-3 并行，都不依赖其他任务；ORIE-7 无阻塞，在 ORIE-4 下先行。

## 任务表

| Identifier | 标题 | 状态 | PR | 已做到哪 | 缺什么 / 残余 |
|---|---|---|---|---|---|
| ORIE-1 | 评审 Oriel 单窗口首版设计并拆分开发任务 | done | — | 完成功能规格与技术设计评审，拆出 ORIE-2…ORIE-8，并建立「Oriel 首版」项目任务树。 | 无 |
| ORIE-2 | 窗口生命周期与焦点验证 | done | [#3](https://github.com/gouzil/oriel/pull/3)（已合并，main `256e30a`） | AX 元素级投递替换 CGEvent：20 轮 × 8 种手势，160 delivered / 0 denied；页面 clicks 5→24、page ⌘F 10→29、每轮 y 0→661；ORIEL-01…20 按序写入备忘录；Safari B 0 次误投递；9 个撤权/暂停单测通过；PR #3 squash 合并。 | 撤权辅助功能的端到端需人工 TCC 开关；B 窗口遮挡与 Space 切换/移回未双机记录；VM 合成输入丢修饰键、鼠标漂移，需真机复测。 |
| ORIE-3 | 局域网发现、配对与授权 | done | [#1](https://github.com/gouzil/oriel/pull/1)（已合并 `6adc2eb`） | Bonjour 发现、当面配对码、录屏/辅助功能/逐窗观看与控制权限矩阵、断外网重连，在宿主 Mac mini M4 + Virtualization guest macOS 27.2.1 近似双机环境中验证通过。 | 物理双机拔路由器 WAN 线未执行；已知标签 bug：`apps/Oriel/Sources/App/DevicesView.swift:19` 的 `known` 只看 `canConnectToSource`，源机已批准的接收端仍显示「待审批/请求配对」。 |
| ORIE-7 | 实现可预览的窗口选择器，并采集 Beam 交互参考图 | done | [#2](https://github.com/gouzil/oriel/pull/2)（已合并） | 原生 SwiftUI 选择器（Apps / Recent、按来源分组、来源字母与色标、搜索、历史）、Beam 官网 3 张参考图与说明、`OrielPickerPreview` 预览应用并入 main。 | 无（真实目录与连续画面由 ORIE-4 接入） |
| ORIE-8 | 在已合并的选择器 PR #2 中展示 Apps 和 Recent 实机截图 | done | [#2](https://github.com/gouzil/oriel/pull/2) | 两张实机截图（`oriel-apps.png`、`oriel-recent.png`）已上传并内嵌到 PR #2 正文，配中文图注。 | 无 |
| ORIE-4 | 选择器与单窗口画面 | blocked | [#4](https://github.com/gouzil/oriel/pull/4)（草稿，`c1769cd`） | 单窗口链路：ScreenCaptureKit 单窗采集 → VideoToolbox HEVC → QUIC datagram → 接收端重组、解码、原生窗口呈现；选择器点行观看、首帧前「连接中…」、源机观看者/档位/统计/停止共享面板、缺录屏权限时主动触发系统提示；`cargo test` 6/6，`bash scripts/build-app.sh` 构建通过。 | ① 真实双机 GUI 验收未做（60/30/15 三档帧率、首帧时间、截图；上次因主机锁屏中断）；② `scripts/build-app.sh:39` 的 `--test` 目标未包含 `Sources/Picker/*.swift` 与 `Sources/App/ViewerWindow.swift`，`bash scripts/build-app.sh --test` 仍失败；③ PR #4 未合并；④ `oriel-devices.json` 未加入 `.gitignore`。 |
| ORIE-5 | 窗口控制与断线恢复 | todo | — | 未开始，blocked_by ORIE-4。 | 全部待做：输入与改窗转发、撤权降级、断线重连与暂停恢复。 |
| ORIE-6 | 多窗口与弱网优化 | backlog | — | 未开始，blocked_by ORIE-5。 | 全部待做：多路并发、编码器配额、FEC 与弱网调优。 |

## 现在已经做到哪

- 已交付并合并：ORIE-1（设计评审与任务拆分）、ORIE-3（局域网配对与授权，PR #1）、ORIE-7（原生窗口选择器与 Beam 参考，PR #2）、ORIE-8（PR #2 实机截图）、ORIE-2（Fixed 单窗口生命周期与焦点验证，PR #3，main `256e30a`）。
- 已实现、待验收和合并：ORIE-4 单窗口画面在 PR #4 草稿（`c1769cd`），包括 Rust/UniFFI 视频模块（`crates/oriel-core/src/video.rs`）、Swift 采集与编码（`apps/Oriel/Sources/Sharing/WindowStreamer.swift`）、解码与呈现（`apps/Oriel/Sources/CoreBridge/VideoStream.swift`、`apps/Oriel/Sources/App/ViewerWindow.swift`）以及选择器和源机面板。本机验证只有 Rust 单测 6/6 与应用构建通过，尚未在真实双机完成 GUI 验收。
- 当前主线：ORIE-4 验收后解锁 ORIE-5，再解锁 ORIE-6。

## 还没做

- ORIE-4：真实双机 GUI 验收（源机与接收机跑 60/30/15 三档，记录帧率与首帧时间，截首帧、源机面板、停止共享的图，覆盖屏幕录制权限提示）；修复 `scripts/build-app.sh --test` 的测试编译源列表；合并 PR #4；把 `oriel-devices.json` 加入 `.gitignore`。
- ORIE-5：窗口控制与断线恢复，未开始。
- ORIE-6：多窗口与弱网优化，未开始。
- 前序残余：ORIE-2 的撤权端到端、遮挡/Space 双机记录、真机复测；ORIE-3 的物理拔 WAN 线、`DevicesView.swift:19` 标签 bug。

## 验证命令

```bash
# Rust 核心单测（当前 6/6 通过）
cargo test --manifest-path crates/oriel-core/Cargo.toml

# 应用构建（当前通过）
bash scripts/build-app.sh
PROFILE=release bash scripts/build-app.sh

# 本机回归测试目标（当前失败：缺少 Sources/Picker/*.swift 与 Sources/App/ViewerWindow.swift）
bash scripts/build-app.sh --test
build/access-checks --check-keychain

# 配对与授权回归
python3 scripts/check-pairing.py
python3 scripts/check-pairing.py --bonjour

# ORIE-2 的 Fixed 单窗口实验样机（见 experiments/fixed-window/README.md）
cd experiments/fixed-window && swift build -c release
swift test --disable-xctest -Xswiftc -plugin-path \
  -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
```

## Pull Requests

- PR #1：https://github.com/gouzil/oriel/pull/1 （ORIE-3，已合并）
- PR #2：https://github.com/gouzil/oriel/pull/2 （ORIE-7 / ORIE-8，已合并）
- PR #3：https://github.com/gouzil/oriel/pull/3 （ORIE-2，已合并）
- PR #4：https://github.com/gouzil/oriel/pull/4 （ORIE-4，草稿，未合并）

合并或验收完成后，请同步更新本文件与 `apps/Oriel/README.md`。
