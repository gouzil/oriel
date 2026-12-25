import SwiftUI

// Use the property wrapper on CLT-only installations, including SDKs that also expose a State macro.
typealias PickerState<Value> = State<Value>

enum PickerTab: String, CaseIterable {
  case apps = "Apps"
  case recent = "Recent"
}

struct WindowPickerView: View {
  let catalog: WindowCatalog
  let history: PickerHistory
  let selection: WindowTarget?
  let isDevelopmentPreview: Bool
  @Binding var tab: PickerTab
  let onSelect: (WindowTarget) -> Void
  @PickerState private var query = ""

  private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text("选择窗口").font(.title2.weight(.semibold))
          Spacer()
          if isDevelopmentPreview {
            Label("Oriel 开发预览", systemImage: "hammer").font(.caption).foregroundStyle(.secondary)
          }
        }
        Picker("浏览方式", selection: $tab) {
          ForEach(PickerTab.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
        }.labelsHidden().pickerStyle(.segmented)
        HStack(spacing: 7) {
          Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
          TextField("搜索应用或窗口", text: $query).textFieldStyle(.plain)
          if !query.isEmpty {
            Button {
              query = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清除搜索")
          }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
      }.padding(16)

      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if tab == .apps { apps } else { recent }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
      }
    }
    .background(Color(nsColor: .windowBackgroundColor))
  }

  @ViewBuilder private var apps: some View {
    let groups = catalog.sources.map { source in
      (source, source.windows.filter { $0.matches(search) })
    }.filter { !$0.1.isEmpty }
    if groups.isEmpty {
      if search.isEmpty {
        emptyState("没有可查看的窗口", hint: "请在局域网设备中连接源机，并允许查看窗口。", symbol: "macwindow")
      } else {
        emptyState("未找到匹配的窗口", hint: "试试其他应用名或窗口标题。", symbol: "magnifyingglass")
      }
    }
    ForEach(groups, id: \.0.id) { source, windows in
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          Image(systemName: "desktopcomputer").font(.system(size: 12, weight: .semibold))
            .foregroundStyle(sourceTint(for: source.origin))
          Text(catalog.label(for: source.origin)).font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary).lineLimit(1)
          Spacer()
          Text("\(windows.count) 个窗口").font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(.quaternary.opacity(0.6), in: Capsule())
        }.padding(.horizontal, 6).padding(.bottom, 2)
        ForEach(windows) { window in row(window) }
      }
    }
  }

  @ViewBuilder private var recent: some View {
    let windows = history.targets.compactMap(catalog.window).filter { $0.matches(search) }
    let unavailable = search.isEmpty && history.hasUnavailableWindow(in: catalog)
    if windows.isEmpty && !unavailable {
      if search.isEmpty {
        emptyState("还没有最近窗口", hint: "从 Apps 选择一个窗口，即可在这里再次打开。", symbol: "clock")
      } else {
        emptyState("未找到匹配的窗口", hint: "试试其他应用名或窗口标题。", symbol: "magnifyingglass")
      }
    }
    ForEach(windows) { window in row(window) }
    if unavailable {
      Divider().padding(.vertical, 2)
      HStack(spacing: 10) {
        Image(systemName: "clock.badge.exclamationmark").font(.system(size: 15, weight: .medium))
          .foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 2) {
          Text("最近的窗口已失效").fontWeight(.medium)
          Text("请从 Apps 重新选择。").font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        Button("返回 Apps") { tab = .apps }.controlSize(.small)
      }.padding(.horizontal, 8).padding(.vertical, 4)
    }
  }

  private func row(_ window: PickerWindow) -> some View {
    PickerRow(
      window: window, sourceLabel: catalog.label(for: window.origin),
      selected: selection == window.id
    ) {
      onSelect(window.id)
    }
  }

  private func emptyState(_ title: String, hint: String, symbol: String) -> some View {
    VStack(spacing: 10) {
      Image(systemName: symbol).font(.system(size: 21, weight: .medium)).foregroundStyle(.secondary)
        .frame(width: 46, height: 46)
        .background(.quaternary.opacity(0.5), in: Circle())
      VStack(spacing: 4) {
        Text(title).font(.headline)
        Text(hint).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
      }
    }.frame(maxWidth: .infinity).padding(.vertical, 34).padding(.horizontal, 16)
  }
}

private func sourceTint(for origin: PickerOrigin) -> Color {
  let palette: [Color] = [.teal, .indigo, .orange, .pink, .blue, .purple]
  let byte = UInt8(origin.id.prefix(2), radix: 16) ?? 0
  return palette[Int(byte) % palette.count]
}

private struct PickerRow: View {
  let window: PickerWindow
  let sourceLabel: String
  let selected: Bool
  let action: () -> Void
  @PickerState private var hovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 11) {
        ApplicationIconView(entry: window.entry, size: 32)
        VStack(alignment: .leading, spacing: 2) {
          Text(window.entry.windowTitle).fontWeight(.semibold).lineLimit(1)
          Text("\(window.entry.application) · \(sourceLabel)").font(.caption)
            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        Spacer(minLength: 4)
        if selected {
          Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.tint).padding(.trailing, 2)
        }
      }
      .padding(.horizontal, 8).padding(.vertical, 6)
      .background {
        RoundedRectangle(cornerRadius: 8).fill(
          selected
            ? Color.accentColor.opacity(0.12)
            : hovering ? Color.secondary.opacity(0.10) : Color.clear)
      }.contentShape(Rectangle())
    }
    .buttonStyle(.plain).onHover { hovering = $0 }
    .accessibilityLabel("\(window.entry.windowTitle)，\(window.entry.application)，\(sourceLabel)")
    .accessibilityAddTraits(selected ? .isSelected : [])
    .help("\(window.entry.application) · \(window.entry.windowTitle)（\(sourceLabel)）")
  }
}
