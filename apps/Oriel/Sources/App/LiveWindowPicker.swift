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
            Button("停止观看") { model.stopWatching() }.controlSize(.small)
          }
          if let problem = model.videoProblem {
            Text(problem).font(.caption).foregroundStyle(.red).lineLimit(2)
          } else if let stats = model.viewerStats {
            Text(stats.summary).font(.caption).foregroundStyle(.secondary)
          } else {
            Text("连接中…").font(.caption).foregroundStyle(.secondary)
          }
        }.padding(.horizontal, 16).padding(.vertical, 8)
      }
    }.onChange(of: selected?.id) { _, target in
      if target == nil { selection = nil }
    }
  }

  private func select(_ target: WindowTarget) {
    guard let window = history.select(target, in: model.pickerCatalog) else {
      selection = nil
      return
    }
    selection = window.id
    model.watch(window: window.id.windowID)
  }
}
