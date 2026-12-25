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
  @Binding var history: PickerHistory
  @PickerState private var tab = PickerTab.apps
  @PickerState private var selection: WindowTarget?

  var body: some View {
    let catalog = model.pickerCatalog
    let selected = selection.flatMap(catalog.window)
    let controlAuthorized = watchingControlAuthorized
    VStack(spacing: 0) {
      WindowPickerView(
        catalog: catalog, history: history, selection: selected?.id,
        isDevelopmentPreview: false, tab: $tab, onSelect: select)
      if let watching = model.watchingTitle {
        Divider()
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Label(watching, systemImage: "play.rectangle")
              .lineLimit(1)
            Spacer()
            if controlAuthorized, let id = model.watchingWindow {
              Button("返回控制窗口") { model.focusWindow(window: id) }.controlSize(.small)
            }
            Button("停止观看") { model.stopWatching() }.controlSize(.small)
          }
          if let problem = model.videoProblem {
            Text(problem).font(.caption).foregroundStyle(.red).lineLimit(2)
          } else if let control = model.controlStatus, control.isRealFailure {
            Text(control.message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
          } else {
            if controlAuthorized {
              Text("可操作 · 点击接收窗口画面控制")
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let stats = model.viewerStats {
              Text(stats.summary).font(.caption).foregroundStyle(.secondary)
            } else if model.phase == .reconnecting {
              Text("正在重连…").font(.caption).foregroundStyle(.secondary)
            } else {
              Text("连接中…").font(.caption).foregroundStyle(.secondary)
            }
          }
          if model.features.contains(.videoFEC) {
            Toggle("弱网纠错（FEC，新窗口生效）", isOn: $model.videoFEC)
              .toggleStyle(.switch)
              .controlSize(.small)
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
    }.onChange(of: selected?.id) { _, target in
      if target == nil { selection = nil }
    }
  }

  private var watchingControlAuthorized: Bool {
    guard model.phase == .viewing, model.features.contains(.windowControl),
      let id = model.watchingWindow,
      let item = model.access?.viewableWindows.first(where: { $0.id == id })
    else { return false }
    return item.control
  }

  private func select(_ target: WindowTarget) {
    guard let window = history.select(target, in: model.pickerCatalog) else {
      selection = nil
      return
    }
    selection = window.id
    if model.features.contains(.scopedWindowVideo) {
      model.watch(window: window.id.windowID)
    } else if model.features.contains(.jpegPreview) {
      model.request(.previewRequest, window: window.id.windowID)
    }
  }
}
