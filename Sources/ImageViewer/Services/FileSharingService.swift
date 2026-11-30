import AppKit
import Combine
import UniformTypeIdentifiers

enum FileShareValidation {
  static func readableURLs(_ urls: [URL]) throws -> [URL] {
    guard !urls.isEmpty else { throw CocoaError(.fileNoSuchFile) }
    var seen: Set<URL> = []
    return try urls.compactMap { url in
      guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path),
        (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
        throw CocoaError(.fileReadNoSuchFile)
      }
      let normalized = url.standardizedFileURL
      return seen.insert(normalized).inserted ? url : nil
    }
  }
}

/// Keep native sharing, archive leases and security-scoped access alive until
/// completion. An editor may read the files after its open-event callback, so
/// editor leases last until that application terminates.
@MainActor
final class FileSharingService: NSObject, ObservableObject,
  @preconcurrency NSSharingServicePickerDelegate, NSSharingServiceDelegate {
  static let shared = FileSharingService()
  @Published private(set) var isSharing = false
  private var picker: NSSharingServicePicker?
  private var activeService: NSSharingService?
  private var activeLease: FileShareLease?
  private var applicationLeases: [pid_t: [FileShareLease]] = [:]
  private var terminationSubscription: AnyCancellable?

  private struct FileShareLease {
    let assets: [ImageAsset]
    let access: ImageLibraryAccess
    init(urls: [URL], assets: [ImageAsset]) {
      self.assets = assets
      access = ImageLibraryAccess(urls)
    }
  }

  override init() {
    super.init()
    terminationSubscription = NSWorkspace.shared.notificationCenter
      .publisher(for: NSWorkspace.didTerminateApplicationNotification)
      .sink { [weak self] notification in
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        Task { @MainActor [weak self] in self?.applicationLeases.removeValue(forKey: pid) }
      }
  }

  func canAirDrop(_ urls: [URL]) -> Bool {
    !urls.isEmpty && (NSSharingService(named: .sendViaAirDrop)?.canPerform(withItems: urls) ?? false)
  }

  func share(urls: [URL], retaining assets: [ImageAsset] = [], from anchor: NSView? = nil) {
    let anchor = anchor.flatMap { candidate -> NSView? in
      guard let window = candidate.window, !candidate.isHiddenOrHasHiddenAncestor,
        !candidate.visibleRect.isEmpty else { return nil }
      if let toolbar = window.toolbar,
        let item = toolbar.items.first(where: { $0.view.map { candidate.isDescendant(of: $0) } ?? false }),
        toolbar.visibleItems?.contains(where: { $0 === item }) != true { return nil }
      return candidate
    }
    guard !isSharing, let view = anchor ?? (NSApp.keyWindow ?? NSApp.mainWindow)?.contentView,
      let urls = validate(urls) else { return }
    activeLease = FileShareLease(urls: urls, assets: assets)
    isSharing = true
    let picker = NSSharingServicePicker(items: urls)
    self.picker = picker
    picker.delegate = self
    let bounds = anchor != nil ? view.bounds
      : NSRect(x: view.bounds.maxX - 36, y: view.isFlipped ? view.bounds.minY : view.bounds.maxY - 24,
        width: 24, height: 24)
    picker.show(relativeTo: bounds, of: view, preferredEdge: .minY)
  }

  func airDrop(urls: [URL], retaining assets: [ImageAsset] = []) {
    guard !isSharing, let urls = validate(urls) else { return }
    guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: urls) else {
      showFailure(BatchActionsL10n.text("share.airdropUnavailable"))
      return
    }
    activeLease = FileShareLease(urls: urls, assets: assets)
    activeService = service
    service.delegate = self
    isSharing = true
    service.perform(withItems: urls)
  }

  func chooseApplication(urls: [URL], retaining assets: [ImageAsset] = []) {
    guard !isSharing, let urls = validate(urls) else { return }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.application]
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
    panel.message = BatchActionsL10n.text("share.chooseApp")
    panel.prompt = L10n.text("열기")
    guard panel.runModal() == .OK, let application = panel.url else { return }
    activeLease = FileShareLease(urls: urls, assets: assets)
    isSharing = true
    NSWorkspace.shared.open(urls, withApplicationAt: application,
      configuration: NSWorkspace.OpenConfiguration()) { [weak self] app, error in
      let pid = app?.processIdentifier
      let message = error?.localizedDescription
      Task { @MainActor [weak self] in
        guard let self else { return }
        if let pid, NSRunningApplication(processIdentifier: pid)?.isTerminated == false,
          let lease = self.activeLease {
          self.applicationLeases[pid, default: []].append(lease)
        }
        self.finish()
        if let message { self.showFailure(message) }
      }
    }
  }

  func reveal(urls: [URL]) {
    guard let urls = validate(urls) else { return }
    NSWorkspace.shared.activateFileViewerSelecting(urls)
  }

  func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker,
    didChoose service: NSSharingService?) {
    activeService = service
    picker = nil
    if service == nil { finish() }
  }

  func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker,
    delegateFor sharingService: NSSharingService) -> (any NSSharingServiceDelegate)? { self }

  func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) { finish() }

  func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
    finish()
    showFailure(error.localizedDescription)
  }

  private func validate(_ urls: [URL]) -> [URL]? {
    do { return try FileShareValidation.readableURLs(urls) }
    catch {
      let alert = NSAlert()
      alert.messageText = BatchActionsL10n.text("share.unavailable")
      alert.informativeText = BatchActionsL10n.text("share.unavailableHint")
      alert.runModal()
      return nil
    }
  }

  private func showFailure(_ message: String) {
    let alert = NSAlert()
    alert.messageText = BatchActionsL10n.text("share.failed")
    alert.informativeText = message
    alert.runModal()
  }

  private func finish() {
    activeService = nil
    picker = nil
    activeLease = nil
    isSharing = false
  }
}
