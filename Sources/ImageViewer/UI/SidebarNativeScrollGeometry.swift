import AppKit
import SwiftUI

/// One content anchor and, when realized, one focused-row anchor per panel.
/// Native coordinates avoid ScrollViewProxy's linear realization of every row
/// before a distant URL. Existing row IDs and bitmap State remain unchanged.
@MainActor
final class SidebarNativeScrollGeometry: ObservableObject {
  private weak var content: SidebarNativeScrollAnchorView?
  private weak var focused: SidebarNativeScrollAnchorView?
  private(set) var lastRevealIndex: Int?
  private(set) var lastRevealWasExact = false
  private var lastPageRequest: ContinuousClock.Instant?
  private var lastPageReveal: ContinuousClock.Instant?

  /// Moving the clip view synchronously lays out and starts loading new rows.
  /// Follow an isolated jump promptly. During repeats, let the next destination
  /// replace a pending jump, but keep following even on a long key hold.
  func pageRevealDelay(at now: ContinuousClock.Instant = .now) -> Duration {
    defer { lastPageRequest = now }
    guard let lastPageRequest, now - lastPageRequest < .milliseconds(550),
      let lastPageReveal else { return .milliseconds(85) }
    let remaining = now.duration(to: lastPageReveal.advanced(by: .milliseconds(900)))
    return min(.milliseconds(420), max(.zero, remaining))
  }

  func didRevealPage(at now: ContinuousClock.Instant = .now) {
    lastPageReveal = now
  }

  func attach(_ view: SidebarNativeScrollAnchorView) {
    if view.index == nil { content = view } else { focused = view }
  }

  func detach(_ view: SidebarNativeScrollAnchorView) {
    if content === view { content = nil }
    if focused === view { focused = nil }
  }

  /// nil means native layout is not attached yet; false is a coarse jump;
  /// true uses the actual focused row after the lazy stack realizes it.
  func reveal(index: Int, count: Int, revision: UUID, horizontal: Bool,
    isRightToLeft: Bool) -> Bool? {
    guard count > 0, (0..<count).contains(index), let content,
      content.revision == revision, let scroll = content.enclosingScrollView,
      let document = scroll.documentView, content.window != nil,
      content.isDescendant(of: document), !content.isHiddenOrHasHiddenAncestor else { return nil }
    let clip = scroll.contentView
    let contentRect = content.convert(content.bounds, to: document)
    let extent = horizontal ? contentRect.width : contentRect.height
    guard extent.isFinite, extent > 0 else { return nil }
    var center: CGFloat
    var exact = false
    if let focused, focused.revision == revision, focused.index == index,
      focused.enclosingScrollView === scroll, focused.isDescendant(of: document),
      focused.bounds.width > 0, focused.bounds.height > 0 {
      let row = focused.convert(focused.bounds, to: document)
      center = horizontal ? row.midX : row.midY
      exact = true
    } else {
      // Rows have the same constrained thumbnail/text layout. The lazy stack's
      // native extent supplies its current estimate, including locale/font size.
      // Refine from the real focused row on a subsequent event-loop turn.
      let spacing: CGFloat = horizontal ? 6 : 4
      let stride = (extent + spacing) / CGFloat(count)
      let logicalCenter = CGFloat(index) * stride + (stride - spacing) / 2
      if horizontal {
        center = isRightToLeft ? contentRect.maxX - logicalCenter : contentRect.minX + logicalCenter
      } else {
        center = document.isFlipped ? contentRect.minY + logicalCenter : contentRect.maxY - logicalCenter
      }
    }
    guard center.isFinite else { return nil }
    var proposed = clip.bounds
    if horizontal { proposed.origin.x = center - proposed.width / 2 }
    else { proposed.origin.y = center - proposed.height / 2 }
    let origin = clip.constrainBoundsRect(proposed).origin
    if abs(origin.x - clip.bounds.origin.x) > 0.25 || abs(origin.y - clip.bounds.origin.y) > 0.25 {
      clip.scroll(to: origin)
      scroll.reflectScrolledClipView(clip)
    }
    lastRevealIndex = index
    lastRevealWasExact = exact
    return exact
  }

  func stop() {
    content = nil; focused = nil; lastRevealIndex = nil; lastRevealWasExact = false
    lastPageRequest = nil; lastPageReveal = nil
  }
}

@MainActor
final class SidebarNativeScrollAnchorView: NSView {
  private weak var geometry: SidebarNativeScrollGeometry?
  private(set) var revision: UUID?
  private(set) var index: Int?

  func configure(geometry: SidebarNativeScrollGeometry, revision: UUID, index: Int?) {
    if self.geometry !== geometry || self.index != index { self.geometry?.detach(self) }
    self.geometry = geometry
    self.revision = revision
    self.index = index
    geometry.attach(self)
  }

  func detach() { geometry?.detach(self); geometry = nil }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct SidebarNativeScrollAnchor: NSViewRepresentable {
  let geometry: SidebarNativeScrollGeometry
  let revision: UUID
  var index: Int? = nil

  func makeNSView(context: Context) -> SidebarNativeScrollAnchorView {
    let view = SidebarNativeScrollAnchorView(frame: .zero)
    view.configure(geometry: geometry, revision: revision, index: index)
    return view
  }

  func updateNSView(_ view: SidebarNativeScrollAnchorView, context: Context) {
    view.configure(geometry: geometry, revision: revision, index: index)
  }

  static func dismantleNSView(_ view: SidebarNativeScrollAnchorView, coordinator: ()) { view.detach() }
}
