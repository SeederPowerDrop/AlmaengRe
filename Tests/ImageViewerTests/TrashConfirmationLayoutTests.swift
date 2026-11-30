import AppKit
import SwiftUI
import Testing
@testable import ImageViewer

@Suite("휴지통 확인의 실제 번역 배치", .serialized)
@MainActor
struct TrashConfirmationLayoutTests {
  @Test("최소 폭과 사이드바 폭에서 확인·이번 실행 체크박스를 라이트·다크·RTL로 표시한다",
    arguments: [620, 900], [false, true])
  func confirmationLayout(width: Int, isDark: Bool) async throws {
    let suite = "TrashLayout.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppStore(defaults: defaults, monitorsSystemResources: false,
      thumbnailDiskCache: nil, deletionSession: FileDeletionSession())
    let request = BatchFileOperationRequest(operation: .trash, assets: [
      ImageAsset(url: URL(fileURLWithPath: "/synthetic/long-synthetic-file-name-for-confirmation.png"), byteCount: nil, modificationDate: nil),
      ImageAsset(url: URL(fileURLWithPath: "/synthetic/second-synthetic-file.png"), byteCount: nil, modificationDate: nil)])
    try await capture(TrashConfirmationSheet(store: store, request: request), width: CGFloat(width),
      maximumHeight: 600, name: "confirmation-\(width)", isDark: isDark)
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
      let file = URL(fileURLWithPath: output).appendingPathComponent("trash-\(language)-\(name)-\(isDark ? "dark" : "light").png")
      try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
    }
  }
}
