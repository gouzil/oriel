import AppKit
import SwiftUI

@MainActor
private final class PreviewModel: ObservableObject {
  let example = PickerExample()
  @Published var tab = PickerTab.apps
  @Published private(set) var history: PickerHistory
  @Published private(set) var selection: WindowTarget?

  init() { history = example.history }

  func select(_ target: WindowTarget) {
    selection = history.select(target, in: example.catalog)?.id
  }
}

private struct PreviewPanel: View {
  @ObservedObject var model: PreviewModel

  var body: some View {
    let catalog = model.example.catalog
    VStack(spacing: 0) {
      WindowPickerView(
        catalog: catalog, history: model.history, selection: model.selection,
        isDevelopmentPreview: true, tab: $model.tab, onSelect: model.select)
      Divider()
      HStack {
        if let window = model.selection.flatMap(catalog.window) {
          Label(
            "已选择 \(window.entry.windowTitle) · \(window.origin.name)",
            systemImage: "checkmark.circle")
        } else {
          Label("\(catalog.sources.count) 台来源 Mac", systemImage: "desktopcomputer")
        }
        Spacer()
      }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 9)
    }.frame(minWidth: 370, minHeight: 390)
      .background(Color(nsColor: .windowBackgroundColor))
  }
}

@main @MainActor
private final class PickerPreview: NSObject, NSApplicationDelegate {
  private let model = PreviewModel()
  private let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 390, height: 420),
    styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)

  static func main() throws {
    let app = NSApplication.shared
    let arguments = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
    let rendering = arguments.count == 2 && arguments.first == "--render"
    guard arguments.isEmpty || rendering else {
      throw PreviewError("用法：preview-picker.sh [--render 目录 | --test]")
    }
    app.setActivationPolicy(rendering ? .prohibited : .regular)
    let preview = PickerPreview()
    app.delegate = preview
    app.finishLaunching()
    if rendering {
      // README screenshots stay reproducible regardless of the local appearance.
      app.appearance = NSAppearance(named: .aqua)
      preview.window.appearance = NSAppearance(named: .aqua)
    }
    preview.window.title = "Oriel 开发预览"
    preview.window.contentView = NSHostingView(rootView: PreviewPanel(model: preview.model))
    preview.window.isReleasedWhenClosed = false
    if rendering {
      try preview.render(to: URL(fileURLWithPath: arguments[1], isDirectory: true))
    } else {
      let mainMenu = NSMenu()
      let appItem = mainMenu.addItem(withTitle: "Oriel 开发预览", action: nil, keyEquivalent: "")
      let appMenu = NSMenu()
      appMenu.addItem(
        withTitle: "退出 Oriel 开发预览", action: #selector(NSApplication.terminate(_:)),
        keyEquivalent: "q")
      appItem.submenu = appMenu
      app.mainMenu = mainMenu
      preview.window.center()
      preview.window.makeKeyAndOrderFront(nil)
      app.activate(ignoringOtherApps: true)
      withExtendedLifetime(preview) { app.run() }
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

  private func render(to directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try saveContent(to: directory.appendingPathComponent("oriel-apps.png"))
    model.select(model.example.proof)
    model.tab = .recent
    try saveContent(to: directory.appendingPathComponent("oriel-recent.png"))
  }

  private func saveContent(to url: URL) throws {
    // Render this hosting view only. The window never orders front or captures the desktop.
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    guard let view = window.contentView else { throw PreviewError("选择器尚未创建") }
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
      throw PreviewError("无法渲染选择器")
    }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
      throw PreviewError("无法保存 PNG")
    }
    try png.write(to: url, options: .atomic)
    print("Rendered \(url.lastPathComponent)")
  }
}

private struct PreviewError: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}
