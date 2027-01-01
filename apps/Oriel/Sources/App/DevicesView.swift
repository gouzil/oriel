import ApplicationServices
import SwiftUI

struct DevicesView: View {
  @ObservedObject var model: SharingModel
  @ObservedObject var discovery: Discovery

  var body: some View {
    Form {
      if model.phase != .reconnecting && !model.notice.isEmpty {
        Text(model.notice).foregroundStyle(.secondary)
      }
      if model.store.needsSave {
        Button("重试保存撤权") { model.retrySavingRestrictions() }
      }
      if model.phase == .idle {
        Section("附近的 Mac") {
          if let problem = discovery.problem { Text(problem) }
          if discovery.machines.isEmpty { Text("正在查找局域网中的 Oriel…").foregroundStyle(.secondary) }
          ForEach(discovery.machines) { mac in
            let labels = NearbyDeviceLabels(peer: model.peers[mac.id])
            HStack {
              Text(mac.name)
              Spacer()
              Text(labels.status).foregroundStyle(.secondary)
              Button(labels.action) { model.connect(mac) }
            }
          }
        }
      } else {
        Section(model.peerName.isEmpty ? "连接中" : model.peerName) { session }
      }
      if !model.peers.isEmpty {
        Section("已信任设备") {
          ForEach(model.peers.keys.sorted(), id: \.self) { pin in
            HStack {
              VStack(alignment: .leading) {
                Text(model.peers[pin]?.name ?? "")
                Text(String(pin.prefix(16))).font(.caption.monospaced()).foregroundStyle(.secondary)
              }
              Spacer()
              Button("撤销信任", role: .destructive) { model.revoke(pin) }
            }
          }
        }
      }
    }
    .formStyle(.grouped)
  }

  @ViewBuilder private var session: some View {
    switch model.phase {
    case .idle: EmptyView()
    case .connecting, .hello:
      HStack {
        ProgressView().controlSize(.small)
        Text("正在建立加密连接")
        Spacer()
        Button("取消") { model.end(.cancelled) }
      }
    case .comparing, .matched, .canApprove, .offered, .committing:
      Text("请当面核对两台 Mac 上的配对码")
      Text(model.code).font(.system(size: 27, weight: .medium, design: .monospaced)).textSelection(
        .enabled)
      if model.side == .source {
        if model.phase == .comparing { Text("等待接收机核对").foregroundStyle(.secondary) }
        HStack {
          Button("批准接收设备") { model.approve() }.disabled(model.phase != .canApprove)
          Button("拒绝") { model.end(.rejected) }.disabled(model.phase == .offered)
        }
      } else {
        if model.phase == .matched { Text("等待源机批准").foregroundStyle(.secondary) }
        HStack {
          Button("配对码一致") { model.confirmCode() }.disabled(model.phase != .comparing)
          Button("取消配对") { model.end(.cancelled) }.disabled(model.phase == .committing)
        }
      }
      Button("配对码不一致") { model.end(.mismatch) }
        .disabled(model.phase == .offered || model.phase == .committing)
    case .paired, .closing: ProgressView().controlSize(.small)
    case .reconnecting:
      Text(model.notice)
      if model.side == .source {
        Button("停止共享并结束", role: .destructive) { model.endReconnect() }
      } else {
        HStack {
          Button("立即重试") { model.retryReconnectNow() }
          Button("结束重连", role: .destructive) { model.endReconnect() }
        }
      }
    case .hosting, .viewing:
      DisclosureGroup("连接详情") {
        LabeledContent("加密直连") {
          Text(model.endpoints).font(.caption.monospaced()).textSelection(.enabled)
        }
      }
      if let host = model.host {
        SourceView(model: model, host: host)
      } else if let access = model.access {
        viewer(access)
      }
      HStack {
        Button("结束连接") { model.end(.stopped) }
        if model.phase == .viewing {
          Text("切换来源前请先结束连接，再从 Apps 选择附近已配对的 Mac。")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
    }
  }

  @ViewBuilder private func viewer(_ access: AccessSnapshot) -> some View {
    if !access.permissions.recording {
      Text("请源机开启屏幕录制")
    } else if access.viewableWindows.isEmpty {
      Text("等待源机允许查看窗口").foregroundStyle(.secondary)
    }
    if let watching = model.watchingTitle {
      HStack {
        Label(watching, systemImage: "play.rectangle").lineLimit(1)
        Spacer()
        Button(model.watchedCount > 1 ? "全部停止" : "停止观看") { model.stopWatching() }
      }
      if let problem = model.videoProblem {
        Text(problem).foregroundStyle(.red)
      } else if let control = model.controlStatus, control.isRealFailure {
        Text(control.message).font(.caption).foregroundStyle(.secondary)
      } else if model.videoStats == nil {
        Text("连接中…").foregroundStyle(.secondary)
      }
    }
    if model.features.contains(.videoFEC) || model.videoStats != nil {
      DisclosureGroup("观看统计与设置") {
        if let stats = model.videoStats {
          Text(stats.summary).font(.caption).foregroundStyle(.secondary)
        }
        if model.features.contains(.videoFEC) {
          Toggle("弱网纠错（FEC，新窗口生效）", isOn: $model.videoFEC)
            .toggleStyle(.switch).controlSize(.small)
        }
      }
    }
    ForEach(access.viewableWindows) { item in
      let window = item.window
      let authorized = item.control && model.features.contains(.windowControl)
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 10) {
          ApplicationIconView(entry: window, size: 30)
          VStack(alignment: .leading, spacing: 2) {
            Text(window.windowTitle).fontWeight(.semibold).lineLimit(1)
              .truncationMode(.middle)
            Text(window.application).font(.caption).foregroundStyle(.secondary).lineLimit(1)
          }
          Spacer(minLength: 6)
          if authorized {
            StatusPill(text: "已授权控制", tint: .accentColor)
          } else {
            StatusPill(text: "只读", tint: .secondary)
          }
        }
        .help(window.title)
        HStack(spacing: 8) {
          if model.features.contains(.scopedWindowVideo) {
            if model.isWatching(window: item.id) {
              if authorized {
                Button("返回控制窗口") { model.focusWindow(window: item.id) }
              }
              Button("停止观看") { model.stopWatching(window: item.id) }
            } else if authorized {
              Button("打开并控制") { model.watch(window: item.id) }
            } else {
              Button("观看") { model.watch(window: item.id) }
            }
          }
          if model.features.contains(.jpegPreview) {
            Button("查看预览") { model.request(.previewRequest, window: item.id) }
          }
          if !item.control && model.features.contains(.windowControl)
            && model.features.contains(.controlRequests)
          {
            Button(item.controlRequested ? "已请求控制" : "请求控制") {
              model.request(.controlRequest, window: item.id)
            }.disabled(item.controlRequested)
          }
        }
        if authorized, model.isWatching(window: item.id) {
          Text("接收窗口聚焦后可尝试后台点击及定向滚动。拖动需源窗聚焦且操作点无遮挡。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        if model.preview?.request.id == item.id, let data = model.preview?.image,
          let image = NSImage(data: data)
        {
          Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 180)
            .accessibilityLabel("窗口预览")
        }
      }
    }
  }
}

private struct SourceView: View {
  @ObservedObject var model: SharingModel
  @ObservedObject var host: SourceSession

  var body: some View {
    if let access = host.access {
      if !access.permissions.recording {
        VStack(alignment: .leading, spacing: 6) {
          Text("允许屏幕录制后可选择要共享的窗口")
          Text("开启权限后需要重新启动 Oriel 才会生效")
            .font(.caption)
            .foregroundStyle(.secondary)
          HStack {
            Button("打开屏幕录制设置") {
              _ = CGRequestScreenCaptureAccess()
              openPrivacy("ScreenCapture")
            }
            Button("重新启动 Oriel") { relaunch() }
          }
        }
      } else {
        if let error = host.inventoryError {
          Text(error)
        } else if host.windows.isEmpty {
          Text("当前没有可共享的窗口").foregroundStyle(.secondary)
        } else {
          Text("允许此设备查看的窗口").font(.headline)
        }
        ForEach(host.windows) { window in
          let shared = access.windows.first { $0.id == window.id }
          VStack(alignment: .leading, spacing: 6) {
            Toggle(
              isOn: Binding(
                get: { shared != nil }, set: { host.allowViewing(window.id, allow: $0) })
            ) {
              HStack(spacing: 10) {
                ApplicationIconView(entry: window, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                  Text(window.windowTitle).fontWeight(.semibold).lineLimit(1)
                    .truncationMode(.middle)
                  Text(window.application).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
              }
            }
            .toggleStyle(.switch)
            .accessibilityLabel("允许查看 \(window.title)")
            .help(window.title)
            if let shared {
              let canControl = model.features.contains(.windowControl)
              let authorized = canControl && shared.control
              HStack {
                if authorized {
                  VStack(alignment: .leading, spacing: 4) {
                    StatusPill(text: "已授权控制", tint: .accentColor)
                    Text("对方可在接收窗口中操作此窗口")
                      .font(.caption)
                      .foregroundStyle(.secondary)
                    Text("后台或遮挡时可尝试点击；拖动和滚动需源窗聚焦且操作点无遮挡。")
                      .font(.caption2)
                      .foregroundStyle(.secondary)
                  }
                } else if shared.controlRequested && !shared.control {
                  VStack(alignment: .leading, spacing: 4) {
                    StatusPill(text: "对方请求控制", tint: .orange)
                    Text("批准后可尝试后台点击。拖动和滚动需源窗聚焦且操作点无遮挡。")
                      .font(.caption2)
                      .foregroundStyle(.secondary)
                  }
                } else {
                  StatusPill(text: "只读", tint: .secondary)
                }
                Spacer()
                if shared.control {
                  Button("撤回控制") { host.allowControl(window.id, allow: false) }
                } else if shared.controlRequested {
                  if !access.permissions.accessibility {
                    Button("打开辅助功能设置") {
                      let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                      _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
                      openPrivacy("Accessibility")
                    }
                  }
                  if canControl {
                    Button("允许控制") { host.allowControl(window.id, allow: true) }
                      .disabled(!access.permissions.accessibility)
                  }
                  Button("拒绝控制") { host.allowControl(window.id, allow: false) }
                }
              }
            }
          }
        }
      }
      if host.isStreaming {
        Divider()
        HStack {
          Label(
            host.activeVideoCount > 1
              ? "\(model.peerName) 正在观看 \(host.activeVideoCount) 个窗口"
              : "\(model.peerName) 正在观看",
            systemImage: "eye")
          Spacer()
          Button("停止共享", role: .destructive) { host.stopSharing() }
        }
        Picker("画面档位", selection: $model.quality) {
          ForEach(VideoQuality.allCases) { Text($0.label).tag($0) }
        }.pickerStyle(.segmented)
        if let status = host.videoQualityStatus {
          Text(status).font(.caption).foregroundStyle(.secondary)
        }
        if let problem = host.videoProblem {
          Text(problem).foregroundStyle(.red)
        } else if let control = host.controlStatus, control.outcome != .applied {
          Text(control.message).font(.caption).foregroundStyle(.secondary)
        } else if let stats = host.videoStats {
          DisclosureGroup("发送统计") {
            Text(stats.summary).font(.caption).foregroundStyle(.secondary)
          }
        } else {
          Text("正在发送画面…").foregroundStyle(.secondary)
        }
      }
      if host.hasViewingGrants {
        Button("停止所有窗口的观看", role: .destructive) { host.stopAllViewing() }
      }
    }
  }

  private func openPrivacy(_ pane: String) {
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)")
    {
      NSWorkspace.shared.open(url)
    }
  }

  private func relaunch() {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    task.arguments = ["-n", Bundle.main.bundleURL.path]
    do {
      try task.run()
    } catch {
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
      NSApplication.shared.terminate(nil)
    }
  }
}

private struct StatusPill: View {
  let text: String
  let tint: Color

  var body: some View {
    HStack(spacing: 5) {
      Circle().fill(tint).frame(width: 6, height: 6)
      Text(text).font(.caption.weight(.medium)).foregroundStyle(.primary)
    }
    .padding(.horizontal, 8).padding(.vertical, 3)
    .background(tint.opacity(0.12), in: Capsule())
  }
}
