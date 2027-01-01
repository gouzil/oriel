import SwiftUI

extension SharingModel {
  var pickerCatalog: WindowCatalog {
    guard phase == .viewing, let pin = peerPin,
      let source = PickerSource(
        origin: PickerOrigin(id: pin, name: peerName),
        paired: peers[pin]?.canConnectToSource == true, access: access)
    else { return WindowCatalog() }
    return WindowCatalog(sources: [source])
  }
}

struct LiveWindowPicker: View {
  @ObservedObject var model: SharingModel
  @ObservedObject var discovery: Discovery
  let openDevices: () -> Void
  var requestingMac: String? = nil
  @Binding var history: PickerHistory
  @PickerState private var tab = PickerTab.apps
  @PickerState private var selection: WindowTarget?

  var body: some View {
    let catalog = model.pickerCatalog
    let action = devicesAction
    let selected = selection.flatMap(catalog.window)
    let controlAuthorized = watchingControlAuthorized
    VStack(spacing: 0) {
      WindowPickerView(
        catalog: catalog, history: history, selection: selected?.id,
        isDevelopmentPreview: false, tab: $tab, onSelect: select,
        emptyAction: action, windowProblems: model.windowVideoProblems)
        .onChange(of: model.phase) { previous, phase in
          if phase == .viewing && previous != .reconnecting { tab = .apps }
        }
      if let watching = model.watchingTitle {
        Divider()
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Label(watching, systemImage: "play.rectangle")
              .lineLimit(1).help(watching)
            Spacer()
            if controlAuthorized, let id = model.watchingWindow {
              Button("返回控制窗口") { model.focusWindow(window: id) }.controlSize(.small)
            }
            Button(model.watchedCount > 1 ? "全部停止" : "停止观看") {
              model.stopWatching()
            }.controlSize(.small).layoutPriority(1)
          }
          if model.phase == .reconnecting {
            Button("立即重试") { model.retryReconnectNow() }
          } else if let problem = model.videoProblem {
            Text(problem).font(.caption).foregroundStyle(.red).lineLimit(2)
          } else if let control = model.controlStatus, control.isRealFailure {
            Text(control.message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
          } else if model.viewerStats == nil {
            Text("连接中…").font(.caption).foregroundStyle(.secondary)
          }
        }.padding(.horizontal, 16).padding(.vertical, 8)
      } else if let selected, let preview = model.preview,
                preview.request.id == selected.id.windowID,
                let image = NSImage(data: preview.image)
      {
        Divider()
        HStack(spacing: 8) {
          ApplicationIconView(entry: selected.entry, size: 22)
          Text(selected.entry.windowTitle).lineLimit(1)
          Spacer()
          Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 110, maxHeight: 72)
            .accessibilityLabel("窗口静态预览")
        }.padding(.horizontal, 16).padding(.vertical, 8)
      }
      PickerFooter(
        requestingMac: requestingMac,
        showDevices: tab == .apps && action.open != nil ? nil : openDevices)
    }
    .onChange(of: model.peerPin) { _, _ in selection = nil }
    .onChange(of: selected?.id) { _, target in
      if target == nil { selection = nil }
    }
  }

  private var devicesAction: PickerDevicesAction {
    let sources = model.phase == .idle
      ? Discovery.availableSources(discovery.machines, peers: model.peers) : []
    let hint: String
    switch model.phase {
    case .idle:
      let prompt = sources.isEmpty ? "连接附近的 Mac，或与新设备配对。" : ""
      hint = model.notice.isEmpty ? prompt : model.notice
    case .connecting, .hello: hint = "正在连接 " + model.peerName + "…"
    case .viewing: hint = "请在源机允许查看窗口，或在设备页结束连接后切换来源。"
    case .reconnecting: hint = "正在重连，请在设备页查看进度。"
    default: hint = "请在局域网设备中查看当前连接。"
    }
    let connections = sources.map { mac in
      PickerConnection(id: mac.id, name: model.peers[mac.id]?.name ?? mac.name) {
        guard model.phase == .idle,
          let current = Discovery.availableSources(discovery.machines, peers: model.peers)
            .first(where: { $0.id == mac.id })
        else { return }
        model.connect(current)
      }
    }
    let showInline = model.phase == .idle && sources.isEmpty && requestingMac == nil
    return PickerDevicesAction(hint: hint, open: showInline ? openDevices : nil, sources: connections)
  }

  private var watchingControlAuthorized: Bool {
    guard model.phase == .viewing, model.features.contains(.windowControl),
      let id = model.watchingWindow,
      let item = model.access?.viewableWindows.first(where: { $0.id == id })
    else { return false }
    return item.control
  }

  private func select(_ target: WindowTarget) {
    let selectedAt = VideoStatistics.now()
    guard let window = history.select(target, in: model.pickerCatalog) else {
      selection = nil
      return
    }
    selection = window.id
    if model.features.contains(.scopedWindowVideo) {
      model.watch(window: window.id.windowID, selectedAt: selectedAt)
    } else if model.features.contains(.jpegPreview) {
      model.request(.previewRequest, window: window.id.windowID)
    }
  }
}

struct PickerFooter: View {
  let requestingMac: String?
  let showDevices: (() -> Void)?

  var body: some View {
    Divider()
    HStack {
      if let showDevices {
        Button(action: showDevices) {
          Label(requestingMac.map { "审批 \($0)…" } ?? "局域网设备…", systemImage: "desktopcomputer")
            .lineLimit(1)
        }
      }
      Spacer()
      Button("退出 Oriel") { NSApplication.shared.terminate(nil) }
        .keyboardShortcut("q")
    }.buttonStyle(.borderless).controlSize(.small).padding(.horizontal, 16).padding(.vertical, 8)
  }
}
