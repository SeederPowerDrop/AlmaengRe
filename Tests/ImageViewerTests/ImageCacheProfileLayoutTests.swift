import AppKit
import SwiftUI
import Testing

@testable import ImageViewer

@Suite("캐시 모드 번역 배치", .serialized)
@MainActor
struct ImageCacheProfileLayoutTests {
  @Test("최소 창 폭·밝은 화면·어두운 화면·RTL에서 설정과 탐색부가 잘리지 않는다", arguments: [false, true])
  func localizedControls(dark: Bool) async throws {
    _ = NSApplication.shared
    let language = L10n.languageIdentifier
    if let expected = ProcessInfo.processInfo.environment["EXPECTED_APP_LANGUAGE"] { try #require(language == expected) }
    for width in [420, 700] {
      let content = VStack(alignment: .leading, spacing: 16) {
        ImageCacheProfileOptions(profile: .constant(.raw), loadingMode: .comfortable,
          physicalMemory: 24 * 1024 * 1024 * 1024)
      }
      .padding(20).frame(width: CGFloat(width))
      .font(ViewerUIMetrics.font(.body))
      .background(ViewerTheme.chrome)
      .environment(\.locale, LanguageStore.locale(languageIdentifier: language))
      .environment(\.layoutDirection, language == "ar" ? .rightToLeft : .leftToRight)
      .environment(\.colorScheme, dark ? .dark : .light)
      let host = NSHostingView(rootView: content)
      let fitting = host.fittingSize
      #expect(fitting.width <= CGFloat(width) + 1)
      #expect(fitting.height < 500)
      host.frame = CGRect(origin: .zero, size: CGSize(width: width, height: Int(ceil(fitting.height))))
      let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.setFrameOrigin(NSPoint(x: -5_000, y: -5_000))
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      window.contentView = host; window.orderBack(nil)
      defer { window.orderOut(nil); window.contentView = nil; window.close() }
      try await Task.sleep(for: .milliseconds(80))
      host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
      let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: bitmap)
      if let path = ProcessInfo.processInfo.environment["IMAGEVIEWER_LOCALIZED_CONTROLS_OUTPUT"] {
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #require(bitmap.representation(using: .png, properties: [:]))
          .write(to: directory.appendingPathComponent("\(language)-cache-profile-\(width)-\(dark ? "dark" : "light").png"))
      }
    }
  }
}
