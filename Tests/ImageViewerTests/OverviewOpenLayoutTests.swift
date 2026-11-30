import AppKit
import SwiftUI
import Testing

@testable import ImageViewer

@Suite("몽땅보기 열기 설정의 다국어 배치", .serialized)
@MainActor
struct OverviewOpenLayoutTests {
  @Test("좁은 폭·라이트·다크·RTL에서 두 선택지와 Space 설명이 넘치지 않는다",
    arguments: [360, 660], [false, true])
  func optionsFit(width: Int, isDark: Bool) async throws {
    _ = NSApplication.shared
    let language = L10n.languageIdentifier
    if let expected = ProcessInfo.processInfo.environment["EXPECTED_APP_LANGUAGE"] { try #require(language == expected) }
    let gutter: CGFloat = 30
    let root = VStack(alignment: .leading, spacing: 20) {
      OverviewOpenOptions(action: .constant(.viewer))
      OverviewOpenOptions(action: .constant(.focus))
    }
    .font(ViewerUIMetrics.font(.body))
    .padding(16)
    .frame(width: CGFloat(width), alignment: .leading)
    .background(ViewerTheme.chrome)
    .padding(gutter)
    .background(Color(red: 1, green: 0, blue: 1))
    .environment(\.locale, Locale(identifier: language))
    .environment(\.layoutDirection, language == "ar" ? .rightToLeft : .leftToRight)
    .environment(\.colorScheme, isDark ? .dark : .light)
    let host = NSHostingView(rootView: root)
    host.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    let size = host.fittingSize
    #expect(abs(size.width - CGFloat(width) - 2 * gutter) < 1)
    #expect(size.height < 400)
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: NSRect(x: -3_000, y: -3_000, width: size.width, height: size.height),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = host.appearance
    window.contentView = host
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
      let file = URL(fileURLWithPath: output).appendingPathComponent("overview-open-\(language)-\(width)-\(isDark ? "dark" : "light").png")
      try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
    }
  }
}
