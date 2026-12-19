import AppKit
import Combine
import SwiftUI

private final class QuickPreviewPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

/// One native panel borrows the viewer's bounded image pipelines. Disposing its
/// content cancels frame/player work; no directory scan or second image cache.
@MainActor
final class QuickPreviewController: NSWindowController, NSWindowDelegate {
  let session: QuickPreviewSession
  private weak var store: AppStore?
  private let overviewRevision: UUID?
  private weak var returnWindow: NSWindow?
  private var eventMonitor: Any?
  private var subscriptions: Set<AnyCancellable> = []
  private var spaceTap = SpaceTapState()
  private var finished = false

  init(session: QuickPreviewSession, store: AppStore) {
    self.session = session
    self.store = store
    overviewRevision = store.presentationMode == .overview ? store.assetOrderRevision : nil
    let window = QuickPreviewPanel(contentRect: NSRect(x: 0, y: 0, width: 960, height: 700),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.tabbingMode = .disallowed
    window.hidesOnDeactivate = true
    window.isFloatingPanel = true
    window.level = .floating
    window.collectionBehavior = [.fullScreenAuxiliary]
    window.minSize = NSSize(width: 420, height: 320)
    window.setAccessibilityIdentifier("quickPreview.window")
    super.init(window: window)
    window.delegate = self
    window.contentView = NSHostingView(rootView: QuickPreviewContent(store: store, session: session))
    session.$index.dropFirst().sink { [weak self] index in
      if let self, let revision = self.overviewRevision {
        self.store?.followOverviewQuickPreview(self, index: index, revision: revision)
      }
      DispatchQueue.main.async { [weak self] in self?.updateTitle() }
    }.store(in: &subscriptions)
    let revision = store.assetOrderRevision
    store.objectWillChange.sink { [weak self, weak store] _ in
      DispatchQueue.main.async { [weak self, weak store] in
        guard let self, let store, !self.finished else { return }
        if !store.canOpenQuickPreview || store.assetOrderRevision != revision {
          self.requestClose(restoreFocus: false)
        }
      }
    }.store(in: &subscriptions)
    NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
      .sink { [weak session] _ in session?.isActive = false }
      .store(in: &subscriptions)
    NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
      .sink { [weak session] _ in session?.isActive = true }
      .store(in: &subscriptions)
    updateTitle()
  }

  required init?(coder: NSCoder) { nil }

  func present() {
    guard let window, !finished else { return }
    returnWindow = NSApp.keyWindow ?? NSApp.mainWindow
    let screen = returnWindow?.screen ?? NSScreen.main
    if let bounds = screen?.visibleFrame {
      let size = NSSize(width: min(960, bounds.width * 0.88), height: min(700, bounds.height * 0.88))
      window.setContentSize(size)
      window.setFrameOrigin(NSPoint(x: bounds.midX - window.frame.width / 2,
        y: bounds.midY - window.frame.height / 2))
    }
    eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) {
      [weak self] event in
      guard let self, event.window === self.window else { return event }
      return self.handleKey(event) ? nil : event
    }
    window.makeKeyAndOrderFront(nil)
  }

  /// Native media controls may own the first responder; Space and arrows still
  /// belong to this preview rather than toggling the background viewer/player.
  @discardableResult
  func handleKey(_ event: NSEvent) -> Bool {
    guard !finished,
      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
    if event.keyCode == 49 {
      if event.type == .keyDown { spaceTap.begin(isRepeat: event.isARepeat); return true }
      if event.type == .keyUp {
        let pending = spaceTap.isPending
        if spaceTap.end() { requestClose() }
        return pending
      }
    }
    guard event.type == .keyDown else { return false }
    spaceTap.useForGesture()
    if event.keyCode == 53 { requestClose(); return true }
    let direction: ViewerSelectionDirection
    switch event.keyCode {
    case 123: direction = .left
    case 124: direction = .right
    case 125: direction = .down
    case 126: direction = .up
    default: return false
    }
    session.navigate(direction)
    return true
  }

  func windowWillClose(_ notification: Notification) { finish(restoreFocus: true) }

  func requestClose(restoreFocus: Bool = true) {
    guard !finished else { return }
    finish(restoreFocus: restoreFocus)
    window?.close()
  }

  private func finish(restoreFocus: Bool) {
    guard !finished else { return }
    let ownsKeyboardFocus = window?.isKeyWindow == true || NSApp.keyWindow == nil
    finished = true
    if let eventMonitor { NSEvent.removeMonitor(eventMonitor); self.eventMonitor = nil }
    subscriptions.removeAll()
    spaceTap.reset()
    window?.contentView = nil
    store?.quickPreviewDidClose(self, overviewRevision: restoreFocus ? overviewRevision : nil)
    if restoreFocus, ownsKeyboardFocus, NSApp.isActive, returnWindow?.isVisible == true {
      returnWindow?.makeKeyAndOrderFront(nil)
    }
  }

  private func updateTitle() {
    window?.title = session.asset?.filename ?? LibrarySearchL10n.text("quickPreview.title")
  }
}

struct QuickPreviewContent: View {
  @ObservedObject var store: AppStore
  @ObservedObject var session: QuickPreviewSession
  @State private var displayedAssetID: URL?

  var body: some View {
    VStack(spacing: 0) {
      if session.isActive, let asset = session.asset {
        if asset.isPlaybackMedia {
          InlineMediaViewer(store: store, asset: asset, allowsPlayback: true,
            onDisplayedAssetChange: nil)
        } else {
          ViewerImageTile(asset: asset, itemCount: 1,
            thumbnailPipeline: store.thumbnailPipeline, pipeline: store.pipeline,
            adjustments: store.adjustments(for: asset), prefersHDR: store.prefersHDR,
            interpolationMode: store.imageInterpolationMode, comparisonLayout: .off,
            filenameDisplaySize: .hidden, baseScaleMode: .fit,
            committedZoom: 1, effectiveZoom: 1, effectivePan: .zero,
            showsTileBoundary: false, highlightsSelection: false,
            onPresentationReady: { displayedAssetID = $0.id })
        }
      } else { ViewerTheme.canvas }
      Divider()
      HStack(spacing: 16) {
        Button { session.step(-1) } label: { Image(systemName: "chevron.backward") }
          .accessibilityLabel(LibrarySearchL10n.text("quickPreview.previous"))
        Text(verbatim: "\(session.index + 1) / \(session.assets.count)")
          .font(ViewerUIMetrics.font(.caption).monospacedDigit())
          .foregroundStyle(.secondary).lineLimit(1)
        Button { session.step(1) } label: { Image(systemName: "chevron.forward") }
          .accessibilityLabel(LibrarySearchL10n.text("quickPreview.next"))
      }
      .buttonStyle(.borderless).padding(.vertical, 8)
      .frame(maxWidth: .infinity)
      .background(ViewerTheme.chrome)
    }
    .background(ViewerTheme.canvas)
    .font(ViewerUIMetrics.font(.body))
    .environment(\.viewerTipsEnabled, store.showsViewerTips)
    .environment(\.locale, LanguageStore.locale(languageIdentifier: L10n.languageIdentifier))
    .environment(\.layoutDirection, L10n.languageIdentifier == "ar" ? .rightToLeft : .leftToRight)
    .accessibilityIdentifier("quickPreview.content")
    .task(id: session.isActive && session.asset?.id == displayedAssetID ? session.index : nil) {
      guard session.isActive, session.asset?.id == displayedAssetID else { return }
      await session.prefetchNeighbors(using: store.thumbnailPipeline)
    }
  }
}

struct QuickPreviewOptions: View {
  @Binding var enabled: Bool
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Toggle(LibrarySearchL10n.text("quickPreview.setting"), isOn: $enabled)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("settings.spaceQuickPreview")
      Text(LibrarySearchL10n.text("quickPreview.help"))
        .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}
