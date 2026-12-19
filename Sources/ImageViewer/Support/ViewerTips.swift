import SwiftUI

enum ViewerTip: String, CaseIterable {
  case toggle, explanation, open, resume, home, overview, compare, map, viewer, focus, count
  case previous, next, zoomIn, zoomOut, fit, pixels, smooth, slideshow, select, preview
  case mark, filter, rename, export, watermark, share, convert, info, edit, hdr

  func text(language: String = L10n.languageIdentifier) -> String {
    L10n.text(rawValue, localeIdentifier: language, table: "HoverTips")
  }
}

/// Bindings are copied once at the window boundary, never looked up from
/// preferences or by installing mouse monitors on individual thumbnails.
struct ViewerTipKeys: Equatable, Sendable {
  var bindings: [ShortcutAction: KeyBinding] = [:]
  var marking = false
  var quickPreview = false
  var inMap = false

  func key(_ action: ShortcutAction) -> String? {
    guard !inMap || action == .openFolder, let binding = bindings[action],
      !bindings.contains(where: { $0.key != action && $0.value == binding }) else { return nil }
    if marking && binding.modifiers.isEmpty {
      if ["left", "right", "up", "down"].contains(binding.key)
        || PhotoMarkSlot.allCases.contains(where: { $0.keyLabel.lowercased() == binding.key.lowercased() }) {
        return nil
      }
    }
    return binding.displayText
  }

  func help(_ tip: ViewerTip, language: String = L10n.languageIdentifier) -> String {
    let shortcut: String?
    switch tip {
    case .open: shortcut = key(.openFolder)
    case .overview: shortcut = key(.toggleOverview)
    case .compare: shortcut = key(.toggleFolderComparison)
    case .focus: shortcut = key(.toggleFocus)
    case .count:
      if let less = key(.fewerImages), let more = key(.moreImages) {
        shortcut = less + " / " + more
      } else { shortcut = nil }
    case .previous: shortcut = marking ? "←" : key(.previousPage)
    case .next: shortcut = marking ? "→" : key(.nextPage)
    case .zoomIn: shortcut = key(.zoomIn)
    case .zoomOut: shortcut = key(.zoomOut)
    case .fit: shortcut = key(.fitToWindow)
    case .pixels: shortcut = key(.actualPixels)
    case .smooth: shortcut = key(.toggleAntialiasing)
    case .slideshow: shortcut = key(.toggleSlideshow)
    case .mark: shortcut = "⇧⌘M"
    case .preview:
      guard quickPreview else { return ViewerTip.viewer.text(language: language) }
      shortcut = "Space"
    default: shortcut = nil
    }
    let description = tip.text(language: language)
    guard let shortcut else { return description }
    return description + "\n\u{2066}" + shortcut + "\u{2069}"
  }
}

private enum TipVisibilityKey: EnvironmentKey { static let defaultValue = true }
private enum TipBindingsKey: EnvironmentKey { static let defaultValue = ViewerTipKeys() }

extension EnvironmentValues {
  var viewerTipsEnabled: Bool {
    get { self[TipVisibilityKey.self] }
    set { self[TipVisibilityKey.self] = newValue }
  }
  var viewerTipKeys: ViewerTipKeys {
    get { self[TipBindingsKey.self] }
    set { self[TipBindingsKey.self] = newValue }
  }
}

private struct ViewerHelpModifier: ViewModifier {
  @Environment(\.viewerTipsEnabled) private var enabled
  let message: String

  func body(content: Content) -> some View {
    // Keep the same view identity when toggled, including image loaders,
    // open popovers and focused text fields.
    content.help(Text(verbatim: enabled ? message : ""))
  }
}

private struct ViewerTipModifier: ViewModifier {
  @Environment(\.viewerTipKeys) private var keys
  @Environment(\.viewerTipsEnabled) private var enabled
  let tip: ViewerTip

  func body(content: Content) -> some View {
    content.help(Text(verbatim: enabled ? keys.help(tip) : ""))
  }
}

extension View {
  func viewerHelp(_ message: String) -> some View {
    modifier(ViewerHelpModifier(message: message))
  }

  func viewerTip(_ tip: ViewerTip) -> some View {
    modifier(ViewerTipModifier(tip: tip))
  }
}
