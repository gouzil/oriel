import Combine
import SwiftUI

@MainActor
final class AppState: ObservableObject {
  @Published private(set) var model: SharingModel?
  @Published private(set) var error: String?
  @Published private(set) var requestingMac: String?
  let discovery = Discovery()
  private var starting = false
  private var phaseChanges: AnyCancellable?
  private let iconObservation = NSApplication.shared.publisher(for: \.effectiveAppearance)
    .sink { appearance in
      let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      NSApp.applicationIconImage = dark ? NSImage(named: "AppIcon-Dark") : nil
    }

  func start() async {
    guard !starting, model == nil else { return }
    starting = true
    defer { starting = false }

    do {
      let store: DeviceStore
      if let path = ProcessInfo.processInfo.environment["ORIEL_DEVICE_STORE"] {
        store = try DeviceStore.file(at: URL(fileURLWithPath: path))
      } else {
        store = try DeviceStore.keychain()
      }
      let model = SharingModel(
        name: Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
        store: store, windows: MacWindows())
      let discovery = self.discovery
      model.peerResolver = { [weak discovery] pin in
        discovery?.machines.first { $0.id == pin }
      }
      model.refreshPeer = { [weak discovery] _ in
        discovery?.refresh()
      }
      try await model.start()
      guard let port = model.transport?.port else { throw SharingError.unreachable }
      discovery.start(name: model.name, port: port, certificate: store.saved.identity.certificate)
      self.model = model
      phaseChanges = model.$phase.sink { [weak self, weak model] phase in
        let pending = model?.side == .source && (phase == .comparing || phase == .canApprove)
        self?.requestingMac = pending ? model?.peerName : nil
        if pending && phase == .comparing {
          NSApplication.shared.requestUserAttention(.informationalRequest)
        }
      }
      error = nil
    } catch { self.error = error.localizedDescription }
  }
}

@main
struct OrielApp: App {
  @StateObject private var state = AppState()
  @PickerState private var pickerHistory = PickerHistory()
  @Environment(\.openWindow) private var openWindow

  private func showDevices() {
    openWindow(id: "devices")
    NSApplication.shared.activate(ignoringOtherApps: true)
  }

  var body: some Scene {
    Window("Oriel · 局域网设备", id: "devices") {
      Group {
        if let model = state.model {
          DevicesView(model: model, discovery: state.discovery)
        } else if let error = state.error {
          VStack {
            Text(error)
            Button("重试") { Task { await state.start() } }
          }.padding()
        } else {
          ProgressView("正在启动 Oriel")
        }
      }
      .frame(minWidth: 510, minHeight: 360)
      .task { await state.start() }
    }.defaultSize(width: 630, height: 510)
    MenuBarExtra(
      "Oriel",
      systemImage: state.requestingMac == nil ? "macwindow.on.rectangle" : "person.badge.clock"
    ) {
      VStack(spacing: 0) {
        if let model = state.model {
          LiveWindowPicker(
            model: model, discovery: state.discovery, openDevices: showDevices,
            requestingMac: state.requestingMac, history: $pickerHistory)
        } else {
          if let error = state.error {
            Text(error).padding()
          } else {
            ProgressView("正在启动 Oriel").padding()
          }
          PickerFooter(requestingMac: state.requestingMac, showDevices: showDevices)
        }
      }.frame(width: 390, height: 420)
      .background(Color(nsColor: .windowBackgroundColor))
      .task { await state.start() }
    }.menuBarExtraStyle(.window)
  }
}
