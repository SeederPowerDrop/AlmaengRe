import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One file URL per dragging item lets native apps and web upload fields read
/// the selection as files in a single drop.
@MainActor
final class ExternalFileDragPayload {
  let assets: [ImageAsset]
  let urls: [URL]
  private let access: ImageLibraryAccess

  init(assets: [ImageAsset]) throws {
    // Archive members have temporary URLs that a shelf app cannot keep after
    // the library closes. File drags expose only stable original files.
    guard !assets.contains(where: \.isReadOnly) else { throw CocoaError(.fileReadUnsupportedScheme) }
    let proposed = assets.map(\.url)
    self.assets = assets
    access = ImageLibraryAccess(proposed)
    urls = try FileShareValidation.readableURLs(proposed)
  }

  func draggingItems(center: CGPoint, artwork: NSImage) -> [NSDraggingItem] {
    let frame = NSRect(x: center.x - 20, y: center.y - 20, width: 40, height: 40)
    return urls.map { url in
      let item = NSDraggingItem(pasteboardWriter: url as NSURL)
      item.setDraggingFrame(frame, contents: artwork)
      return item
    }
  }
}

/// A non-interactive anchor. Clicks, contextual menus and playback controls
/// keep receiving normal events. The shared source claims only file drags.
struct ExternalFileDragRegion: NSViewRepresentable {
  let store: AppStore
  let asset: ImageAsset
  var isEnabled = true
  var requiresOption = false

  func makeNSView(context: Context) -> ExternalFileDragAnchor { ExternalFileDragAnchor() }

  func updateNSView(_ view: ExternalFileDragAnchor, context: Context) {
    view.store = store
    view.assetID = asset.id
    view.isEnabled = isEnabled
    view.requiresOption = requiresOption
  }
}

@MainActor
final class ExternalFileDragAnchor: NSView {
  weak var store: AppStore?
  var assetID: URL?
  var isEnabled = true
  var requiresOption = false

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if window != nil { ExternalFileDragSource.shared.remove(self) }
    super.viewWillMove(toWindow: newWindow)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { ExternalFileDragSource.shared.register(self) }
  }

  func acceptsDrag(in window: NSWindow, at point: CGPoint, modifiers: NSEvent.ModifierFlags) -> Bool {
    guard isEnabled, self.window === window, !isHiddenOrHasHiddenAncestor,
      modifiers.intersection([.command, .control, .shift]).isEmpty,
      !requiresOption || modifiers.contains(.option),
      let assetID, store?.selectedURLs.contains(assetID) == true else { return false }
    return visibleRect.contains(convert(point, from: nil))
  }
}

@MainActor
final class ExternalFileDragSource: NSObject, NSDraggingSource {
  static let shared = ExternalFileDragSource()
  private let anchors = NSHashTable<ExternalFileDragAnchor>.weakObjects()
  private weak var candidate: ExternalFileDragAnchor?
  private var startingAsset: URL?
  private var startingPoint = CGPoint.zero
  private var modifiers: NSEvent.ModifierFlags = []
  private var eventMonitor: Any?
  private var payload: ExternalFileDragPayload?
  private weak var sourceStore: AppStore?

  func assetsDragged(from store: AppStore) -> [ImageAsset]? {
    sourceStore === store ? payload?.assets : nil
  }

  func register(_ anchor: ExternalFileDragAnchor) {
    anchors.add(anchor)
    guard eventMonitor == nil else { return }
    eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
      [weak self] event in
      guard let self else { return event }
      return self.handle(event)
    }
  }

  func remove(_ anchor: ExternalFileDragAnchor) {
    anchors.remove(anchor)
    if candidate === anchor { candidate = nil }
    if anchors.count == 0, let eventMonitor {
      NSEvent.removeMonitor(eventMonitor)
      self.eventMonitor = nil
    }
  }

  private func handle(_ event: NSEvent) -> NSEvent? {
    if event.type == .leftMouseDown {
      candidate = nil
      guard payload == nil, event.clickCount == 1, let window = event.window,
        window.attachedSheet == nil else { return event }
      startingPoint = event.locationInWindow
      modifiers = event.modifierFlags
      candidate = anchors.allObjects.first { $0.acceptsDrag(in: window, at: startingPoint, modifiers: modifiers) }
      startingAsset = candidate?.assetID
      return event
    }
    if event.type == .leftMouseUp { candidate = nil; return event }
    guard let anchor = candidate, let window = event.window, let store = anchor.store,
      anchor.assetID == startingAsset, anchor.acceptsDrag(in: window, at: startingPoint, modifiers: modifiers)
      else { return event }
    let point = event.locationInWindow
    guard hypot(point.x - startingPoint.x, point.y - startingPoint.y) >= 4 else { return event }
    candidate = nil
    guard let payload = store.prepareExternalFileDrag() else { return event }
    self.payload = payload
    sourceStore = store
    let items = payload.draggingItems(center: anchor.convert(point, from: nil),
      artwork: NSWorkspace.shared.icon(for: .item))
    let session = anchor.beginDraggingSession(with: items, event: event, source: self)
    session.draggingFormation = .stack
    return nil
  }

  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
    // Inside the app, copy is a preview operation until the user confirms the
    // transfer sheet. No drop destination can implicitly move an original.
    .copy
  }

  func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
    payload = nil
    sourceStore = nil
  }
}
