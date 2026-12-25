# Oriel 任务与当前进度

本文件是 2026-12-23 的快照。任务定义与依赖关系仍在 Multica 项目「Oriel 首版」的 ORIE-1…ORIE-8 中；本文件记录仓库交付、剩余实现和验收证据。

## 依赖链

- 主链：ORIE-1 → ORIE-2 / ORIE-3 / ORIE-7 / ORIE-8 → ORIE-4 → ORIE-5 → ORIE-6。
- ORIE-4 的代码已经合并，但物理双机画质与完整验收尚未闭环。
- ORIE-5 的窗口控制与断线恢复已实现并通过合成/回环检查，物理双机 Safari、TCC 和回显性能仍待验收。
- ORIE-6 的多窗口并发、FEC、并发配额与自动降档已实现并通过单机回环/单元检查；1/2/5/10 路实机并发、丢包与带宽阶跃验收仍待完成。

## 任务表

| Identifier | 标题 | 状态 | 交付 | 已做到哪 | 还缺什么 |
|---|---|---|---|---|---|
| ORIE-1 | 评审 Oriel 单窗口首版设计并拆分开发任务 | done | — | 完成规格、依赖和验收口径拆分。 | 无 |
| ORIE-2 | 窗口生命周期与焦点验证 | done | [#3](https://github.com/gouzil/oriel/pull/3) | AX 元素级投递、20 轮 Safari 手势、撤权与暂停状态机通过。 | 物理双机复测、遮挡/Space 录像和真实 TCC 撤权记录。 |
| ORIE-3 | 局域网发现、配对与授权 | done | [#1](https://github.com/gouzil/oriel/pull/1)、[#5](https://github.com/gouzil/oriel/pull/5)、[#6](https://github.com/gouzil/oriel/pull/6)、[#7](https://github.com/gouzil/oriel/pull/7) | Bonjour、双向 TLS、配对、逐窗授权、撤信、回环与 Bonjour 回归通过；配对方向标签已修正。 | 物理拔 WAN 线冷启动、生产钥匙串和真实双机双向信任记录。 |
| ORIE-7 | 实现可预览的窗口选择器 | done | [#2](https://github.com/gouzil/oriel/pull/2) | 原生 Apps / Recent 选择器、来源分组、搜索、历史与隐私过滤。 | 无 |
| ORIE-8 | 在选择器 PR 中展示 Apps 和 Recent 截图 | done | [#2](https://github.com/gouzil/oriel/pull/2) | 两张实际渲染截图已内嵌。 | 无 |
| ORIE-4 | 选择器与单窗口画面 | in progress | [#4](https://github.com/gouzil/oriel/pull/4)、[#10](https://github.com/gouzil/oriel/pull/10)、[#11](https://github.com/gouzil/oriel/pull/11)、[#12](https://github.com/gouzil/oriel/pull/12) | 单窗口 ScreenCaptureKit → HEVC → QUIC datagram → VideoToolbox 链路、隔离来宾 A/B 授权验收、解码恢复、队列检查与 1080p 编码基准已合并；自动档按共享窗口拥有者是否在前台选择档位。 | 两台物理 Mac 的 15/30/60/自动档 3×60 秒矩阵、可见画面与截图；逐帧复制/分配与队列剖析；完整 ORIE-4 验收。 |
| ORIE-5 | 窗口控制与断线恢复 | in progress | — | 输入/改窗协议、AX/CGEvent 投递、焦点与授权门禁、只读降级、250 ms–5 s 退避重连、旧队列清理、按公钥指纹重新解析 Bonjour 与错峰并发拨号、合成回环检查已实现。 | 物理双机 Safari 正例与反例、TCC 撤权、遮挡/Space 录像、断网恢复和输入到回显 p95 验收。 |
| ORIE-6 | 多窗口与弱网优化 | in progress | [#17](https://github.com/gouzil/oriel/pull/17)、[#18](https://github.com/gouzil/oriel/pull/18)、[#19](https://github.com/gouzil/oriel/pull/19) | 源/接收端按 stream 独立管理画面、控制焦点、统计、重连与编码器；支持多窗口、单分片 XOR FEC、内存分级并发配额、3 路起自动降档与编码器创建失败拒开；回环、单测和 1–16 路预创建扫描通过。 | 1/2/5/10 路物理双机并发与前后台档位、0/1/5% 丢包、100→10 Mbps 阶跃与 FEC 开关对比；端到端弱网调优。 |

## 已完成的基础验证

- Rust 核心锁定依赖测试 15/15，包含多流回环、发送端任意单分片丢失 FEC 恢复、双缺失不可恢复边界，以及 0/1/5% 确定性分片丢失的 FEC 开关对照。
- 配对回环 10 项与 Bonjour 11 项（含源机换端口重启后的重连、无 goodbye 重启与观看窗口恢复）检查通过。
- 接收端解码状态机 9/9，包括真实 HEVC 解码对照。
- 选择器、指标口径、画质队列、源/接收 scope 状态与源机窗口清单存活检查通过。
- 多窗口回环、FEC 单分片恢复、旧对端兼容、并发配额/降档检查通过；M4 1–16 路 640×360 预创建扫描和 1/2/5/10 路 1080p 合成编码阶梯全部按计划交付。
- 1080p 合成编码器 60 fps 与 1 fps 各 30 分钟长稳通过。
- 根目录使用说明与截图见根目录 `README.md`；画质证据见 `docs/oriel-quality-validation.md`。

## 还没做

- ORIE-4：物理双机画质矩阵与完整 GUI 截图；逐帧桥接复制/分配和队列剖析。
- ORIE-5：物理双机 Safari/TCC/遮挡/Space/断网验收与输入到回显 p95 测量。
- ORIE-6：物理双机的 1/2/5/10 路并发、0/1/5% 丢包、100→10 Mbps 阶跃与 FEC 开关对比；本机 M4 的 1–16 路 640×360 预创建扫描已通过，但不替代 1080p 持续并发与端到端验收。
- 性能残余：严格 200 fps 合成短测重建后为 199.6–199.8 fps，尚未过 200.0 门槛；该结果不等于端到端串流性能。
- 前序真机证据：ORIE-2 的遮挡/Space 与撤权记录，ORIE-3 的物理 WAN 断线与生产钥匙串记录。

## 验证命令

```bash
# Rust 核心
cargo test --locked --manifest-path crates/oriel-core/Cargo.toml

# 构建应用与全部轻量检查程序
scripts/build-app.sh --test

# 不需要钥匙串或真实屏幕的检查
build/access-checks --check-nearby-labels
build/decoder-checks
build/video-metrics-checks
build/video-quality-checks
build/source-scope-checks
build/viewer-scope-checks
build/access-checks --check-window-control-loopback
build/access-checks --check-reconnect-backoff
build/access-checks --check-dial-addresses
build/access-checks --check-source-inventory
build/access-checks --check-scoped-video-schema
build/access-checks --check-scoped-video-compatibility
build/access-checks --check-video-loopback
build/access-checks --check-video-stream-quota
scripts/preview-picker.sh --test

# 可选：编码器并发槽位扫描（640×360、15 fps）
scripts/build-app.sh --benchmark-encoder
build/oriel-encoder-benchmark --encoder-slots
build/oriel-encoder-benchmark --concurrent-ladder

# 配对、授权与 Bonjour 回归
python3 scripts/check-pairing.py
python3 scripts/check-pairing.py --bonjour

# Fixed 单窗口实验
cd experiments/fixed-window && swift build -c release
swift test --disable-xctest -Xswiftc -plugin-path \
  -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
```

## Pull Requests

- PR #1–#16 已合并；其中 #10–#13 补齐了画质检查接线、编码器基准、解码恢复与根目录 README，#14–#16 同步任务/检查接线、修复自动档并接入窗口控制与断线恢复。
- PR #17 实现 ORIE-6 的多窗口、FEC、并发配额与自动降档，并保持旧对端兼容；PR #18 增加 0/1/5% 分片丢失模拟，PR #19 增加 1/2/5/10 路 1080p 合成编码阶梯。
- 合并或验收完成后继续同步本文件与 `apps/Oriel/README.md`。
