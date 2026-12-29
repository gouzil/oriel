import AppKit
import Foundation

@main
private enum PickerChecks {
  @MainActor static func main() throws {
    checkExample()
    checkSameName()
    try checkPrivacy()
    checkIcons()
    print("PASS  picker selection, source identity, recent history, privacy and app icons")
  }

  @MainActor private static func checkIcons() {
    let missing = WindowEntry(
      id: "missing", title: "未安装应用 · 文档", bundleID: "com.oriel.not-installed")
    precondition(ApplicationIcon.image(for: missing) === ApplicationIcon.placeholderImage)
    let legacy = WindowEntry(id: "legacy", title: "预览 · 旧版窗口")
    precondition(ApplicationIcon.image(for: legacy) === ApplicationIcon.placeholderImage)
    let preview = WindowEntry(
      id: "preview", title: "预览 · 版式校样.pdf", applicationName: "预览",
      bundleID: "com.apple.Preview")
    let icon = ApplicationIcon.image(for: preview)
    precondition(icon !== ApplicationIcon.placeholderImage)
    precondition(icon === ApplicationIcon.image(for: preview))
    precondition(
      ApplicationIcon.image(
        for: WindowEntry(id: "x", title: "预览", bundleID: "  com.apple.Preview  ")) === icon)
    let note = PickerExample().catalog.sources.first { $0.origin.name == "Air Mac" }?
      .windows.first?.entry
    precondition(note?.bundleID == "com.apple.Notes")
    let notesIcon = ApplicationIcon.image(
      for: WindowEntry(id: "note", title: "访谈提纲", applicationName: "备忘录", bundleID: "com.apple.Notes"))
    precondition(notesIcon !== ApplicationIcon.placeholderImage && notesIcon !== icon)
    for bundleID in ["", "   "] {
      precondition(
        ApplicationIcon.image(for: WindowEntry(id: "blank", title: "空白", bundleID: bundleID))
          === ApplicationIcon.placeholderImage)
    }
  }

  private static func checkExample() {
    let example = PickerExample()
    let catalog = example.catalog
    let source = catalog.sources[0]
    let documents = source.windows.filter { $0.matches("预览") }
    precondition(catalog.sources.count == 2 && documents.count == 2)
    precondition(documents.filter { $0.matches("校样") }.map(\.id) == [example.proof])
    var history = example.history
    let previous = history.targets.compactMap(catalog.window)
    precondition(previous.map(\.entry.windowTitle) == ["访谈提纲"])
    precondition(history.hasUnavailableWindow(in: catalog))
    let closed = history.targets.last!
    precondition(history.select(closed, in: catalog) == nil)
    // Opening the second document and reopening it via Recent are the same operation.
    precondition(history.select(example.proof, in: catalog)?.entry.windowTitle == "版式校样.pdf")
    precondition(history.select(history.targets.first!, in: catalog)?.id == documents[1].id)
    precondition(history.targets.filter { $0 == example.proof }.count == 1)
    let reopened = WindowEntry(id: "new-id", title: "版式校样.pdf", applicationName: "预览")
    let changed = WindowCatalog(sources: [makeSource(source.origin, [reopened])])
    precondition(history.select(example.proof, in: changed) == nil)
    precondition(history.targets.compactMap(changed.window).isEmpty)
    precondition(history.hasUnavailableWindow(in: changed))
    precondition(!history.hasUnavailableWindow(in: WindowCatalog()))
  }

  private static func checkSameName() {
    precondition(PickerOrigin(id: "00", name: "书房").letter == "S")
    let a = PickerOrigin(id: "abcd02", name: "Studio")
    let b = PickerOrigin(id: "abcd03", name: "Studio")
    let entry = WindowEntry(id: "1", title: "预览 · 图纸")
    let catalog = WindowCatalog(sources: [makeSource(a, [entry]), makeSource(b, [entry])])
    precondition(catalog.label(for: a) != catalog.label(for: b))
    var history = PickerHistory()
    for source in catalog.sources {
      let target = WindowTarget(peerPin: source.id, windowID: entry.id)
      precondition(history.select(target, in: catalog)?.origin.id == source.id)
    }
    precondition(history.targets.count == 2)
    let oneSource = WindowCatalog(sources: [catalog.sources[0]])
    precondition(history.targets.compactMap(oneSource.window).map(\.origin.id) == [a.id])
    precondition(!history.hasUnavailableWindow(in: oneSource))
    let before = history.targets
    let other = WindowTarget(peerPin: b.id, windowID: entry.id)
    precondition(history.select(other, in: oneSource) == nil)
    precondition(history.select(other, in: WindowCatalog()) == nil)
    precondition(history.targets == before)
    let revoked = WindowCatalog(sources: [catalog.sources[0], makeSource(b, [])])
    precondition(history.hasUnavailableWindow(in: revoked))
    precondition(history.select(other, in: revoked) == nil)
    precondition(history.select(other, in: catalog)?.origin.id == b.id)
  }

  private static func checkPrivacy() throws {
    let origin = PickerOrigin(id: "ff01", name: "Mac")
    let oldJSON = Data(#"{"id":"legacy","title":"预览 · 评审 · 附录"}"#.utf8)
    let allowed = try JSONDecoder().decode(WindowEntry.self, from: oldJSON)
    precondition(allowed.application == "预览" && allowed.windowTitle == "评审 · 附录")
    let passwordManager = WindowEntry(
      id: "private", title: "秘密", applicationName: "本地化应用",
      bundleID: "com.1Password.1Password")
    let oldPasswordManager = WindowEntry(id: "legacy-private", title: "Bitwarden · 不可见标题")
    let entries = [allowed, passwordManager, oldPasswordManager]
    let source = makeSource(origin, entries)
    let catalog = WindowCatalog(sources: [source])
    precondition(source.windows.map(\.entry.id) == [allowed.id])
    precondition(source.windows.filter { $0.matches("秘密") || $0.matches("Bitwarden") }.isEmpty)
    precondition(
      !WindowPrivacy.allows(application: allowed.application, bundleID: nil, hidden: true))
    precondition(PickerSource(origin: origin, paired: false, access: snapshot(entries)) == nil)
    precondition(PickerSource(origin: origin, paired: true, access: nil) == nil)
    precondition(
      PickerSource(origin: origin, paired: true, access: snapshot(entries, recording: false)) == nil
    )
    var history = PickerHistory()
    for id in ["never-granted", passwordManager.id, oldPasswordManager.id] {
      precondition(
        history.select(WindowTarget(peerPin: origin.id, windowID: id), in: catalog) == nil)
    }
    precondition(history.targets.isEmpty)
    let target = source.windows[0].id
    history.select(target, in: catalog)
    let revoked = WindowCatalog(sources: [makeSource(origin, [])])
    precondition(
      history.select(target, in: revoked) == nil
        && history.targets.compactMap(revoked.window).isEmpty)
  }

  private static func makeSource(_ origin: PickerOrigin, _ entries: [WindowEntry]) -> PickerSource {
    PickerSource(origin: origin, paired: true, access: snapshot(entries))!
  }

  private static func snapshot(_ entries: [WindowEntry], recording: Bool = true) -> AccessSnapshot {
    AccessSnapshot(
      permissions: .init(recording: recording, accessibility: false),
      windows: entries.map { SharedWindow(window: $0, control: false, controlRequested: false) },
      revision: 1)
  }
}
