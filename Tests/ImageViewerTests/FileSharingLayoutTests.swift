import AppKit
import SwiftUI
import Testing

@testable import ImageViewer

@Suite("파일 공유 조작부의 실제 번역 배치", .serialized)
@MainActor
struct FileSharingLayoutTests {
  @Test("표준 아이콘 조작부는 좁은 폭과 RTL·라이트·다크에서 겹치지 않는다",
    arguments: [96, 320], [false, true])
  func toolbarControls(width: Int, isDark: Bool) async throws {
    let suite = "FileSharingLayout.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppStore(defaults: defaults, monitorsSystemResources: false, thumbnailDiskCache: nil)
    try await capture(HStack(spacing: 8) { FileTransferToolbarControls(store: store) }.padding(8),
      width: CGFloat(width), maximumHeight: 80, name: "toolbar-\(width)", isDark: isDark)
  }

  private func capture<Content: View>(_ content: Content, width: CGFloat, maximumHeight: CGFloat,
    name: String, isDark: Bool) async throws {
    _ = NSApplication.shared
    let language = L10n.languageIdentifier
    if let expected = ProcessInfo.processInfo.environment["EXPECTED_APP_LANGUAGE"] { try #require(language == expected) }
    let gutter: CGFloat = 30
    let root = content.frame(width: width, alignment: .leading).background(ViewerTheme.chrome)
      .padding(gutter).background(Color(red: 1, green: 0, blue: 1))
      .font(ViewerUIMetrics.font(.body))
      .environment(\.locale, Locale(identifier: language))
      .environment(\.layoutDirection, language == "ar" ? .rightToLeft : .leftToRight)
      .environment(\.colorScheme, isDark ? .dark : .light)
    let host = NSHostingView(rootView: root)
    host.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    let size = host.fittingSize
    #expect(abs(size.width - width - 2 * gutter) < 1)
    #expect(size.height <= maximumHeight + 2 * gutter)
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: NSRect(x: -3_000, y: -3_000, width: size.width, height: size.height),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.appearance = host.appearance
    window.orderBack(nil)
    defer { window.orderOut(nil); window.contentView = nil; window.close() }
    try await Task.sleep(for: .milliseconds(100))
    host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
    let raw = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: raw)
    let bitmap = try #require(raw.converting(to: .sRGB, renderingIntent: .relativeColorimetric))
    let scale = CGFloat(bitmap.pixelsWide) / size.width
    let reference = try #require(bitmap.colorAt(x: 2, y: 2))
    var overflow = 0
    for y in stride(from: 10, to: bitmap.pixelsHigh - 10, by: 3) {
      for x in [CGFloat(10), gutter - 8, size.width - gutter + 8, size.width - 10] {
        let pixel = try #require(bitmap.colorAt(x: Int(x * scale), y: y))
        if max(abs(pixel.redComponent - reference.redComponent), abs(pixel.greenComponent - reference.greenComponent),
          abs(pixel.blueComponent - reference.blueComponent)) > 0.04 { overflow += 1 }
      }
    }
    #expect(overflow == 0)
    if let output = ProcessInfo.processInfo.environment["IMAGEVIEWER_LOCALIZED_CONTROLS_OUTPUT"] {
      let file = URL(fileURLWithPath: output).appendingPathComponent("sharing-\(language)-\(name)-\(isDark ? "dark" : "light").png")
      try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
    }
  }
}
