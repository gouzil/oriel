import Foundation

// Compiled by preview-picker.sh only. The running app gets its catalog from SharingModel.
struct PickerExample {
  let catalog: WindowCatalog
  let history: PickerHistory
  let proof: WindowTarget

  init() {
    let studio = PickerOrigin(id: "0c01", name: "Studio Mac")
    let air = PickerOrigin(id: "1302", name: "Air Mac")
    func document(_ id: String, _ title: String) -> WindowEntry {
      WindowEntry(id: id, title: title, applicationName: "预览", bundleID: "com.apple.Preview")
    }
    let brief = document("window-1", "交互说明.pdf")
    let proof = document("window-2", "版式校样.pdf")
    let draft = document("closed", "旧版草稿.pdf")
    let note = WindowEntry(
      id: "window-1", title: "访谈提纲", applicationName: "备忘录", bundleID: "com.apple.Notes")
    func source(_ origin: PickerOrigin, _ entries: [WindowEntry]) -> PickerSource {
      let snapshot = AccessSnapshot(
        permissions: .init(recording: true, accessibility: false),
        windows: entries.map { SharedWindow(window: $0, control: false, controlRequested: false) },
        revision: 1)
      return PickerSource(origin: origin, paired: true, access: snapshot)!
    }
    let airSource = source(air, [note])
    let beforeClose = WindowCatalog(sources: [source(studio, [brief, proof, draft]), airSource])
    var history = PickerHistory()
    history.select(WindowTarget(peerPin: studio.id, windowID: draft.id), in: beforeClose)
    history.select(WindowTarget(peerPin: air.id, windowID: note.id), in: beforeClose)
    self.catalog = WindowCatalog(sources: [source(studio, [brief, proof]), airSource])
    self.history = history
    self.proof = WindowTarget(peerPin: studio.id, windowID: proof.id)
  }
}
