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
      if let selected {
        Divider()
        HStack {
          Label("已选择 \(selected.entry.windowTitle)", systemImage: "checkmark.circle")
            .lineLimit(1)
          Spacer()
          if let preview = model.preview, preview.request.id == selected.id.windowID,
            let image = NSImage(data: preview.image)
          {
            Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 110, maxHeight: 72)
              .accessibilityLabel("窗口静态预览")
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
    if model.features.contains(.jpegPreview) {
      model.request(.previewRequest, window: window.id.windowID)
    }
  }
}
