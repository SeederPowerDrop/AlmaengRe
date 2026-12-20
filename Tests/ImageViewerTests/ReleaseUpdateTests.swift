import AppKit
import SwiftUI
import Testing
@testable import ImageViewer

@Suite("GitHub 정식 업데이트", .serialized)
struct ReleaseUpdateTests {
  private func fixture(tag: String = "v1.10.0", draft: Bool = false, preview: Bool = false,
    immutable: Bool = true, host: String = "github.com", hash: String = String(repeating: "a", count: 64),
    size: Int = 10, count: Int = 1) throws -> Data {
    let name = "AlmaengRe-\(tag.dropFirst())-macos-universal.dmg"
    let asset: [String: Any] = ["name": name, "size": size, "digest": "sha256:" + hash, "state": "uploaded",
      "browser_download_url": "https://\(host)/SeederPowerDrop/AlmaengRe/releases/download/\(tag)/\(name)"]
    return try JSONSerialization.data(withJSONObject: ["tag_name": tag, "draft": draft, "prerelease": preview,
      "immutable": immutable, "assets": Array(repeating: asset, count: count)])
  }

  @Test func onlyNewStableVersion() throws {
    let data = try fixture()
    let update = try #require(try ReleaseUpdate.parse(data, current: "1.9.9"))
    #expect(update.version == "1.10.0")
    #expect(update.image?.size == 10)
    #expect(try ReleaseUpdate.parse(data, current: "1.10") == nil)
    #expect(try ReleaseUpdate.parse(data, current: "2.0") == nil)
    #expect(try ReleaseUpdate.parse(fixture(draft: true), current: "1.0") == nil)
    #expect(try ReleaseUpdate.parse(fixture(preview: true), current: "1.0") == nil)
    for tag in ["v1.09", "v2.0-beta", "2.0", "v../2.0", "v2.1.0.2", "v1..2"] {
      #expect(throws: UpdatePackage.Failure.self) { try ReleaseUpdate.parse(fixture(tag: tag), current: "1.0") }
    }
  }

  @Test func unsafeDownloadsOnlyOfferReleasePage() throws {
    for data in try [fixture(immutable: false), fixture(host: "github.com.example.org"), fixture(hash: "abcdef"),
      fixture(size: -1), fixture(size: Int.max), fixture(count: 2), fixture(count: 0)] {
      let update = try #require(try ReleaseUpdate.parse(data, current: "1.9"))
      #expect(update.image == nil)
      #expect(update.notes.absoluteString == "https://github.com/SeederPowerDrop/AlmaengRe/releases/tag/v1.10.0")
    }
  }

  @Test func verifyBeforeMountAndReversibleExchange() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let old = dir.appendingPathComponent("old"), new = dir.appendingPathComponent("new")
    try Data("one".utf8).write(to: old)
    try Data("two".utf8).write(to: new)
    let digest = try UpdatePackage.sha256(new)
    let data = try fixture(hash: digest, size: 3)
    let image = try #require(try ReleaseUpdate.parse(data, current: "1.9")?.image)
    try image.verify(new)
    #expect(throws: UpdatePackage.Failure.self) { try image.verify(old) }
    try UpdatePackage.swap(old, new)
    try image.verify(old)
    try UpdatePackage.swap(old, new)
    #expect(try Data(contentsOf: old) == Data("one".utf8))
    try Data().write(to: new)
    #expect(throws: UpdatePackage.Failure.self) { try image.verify(new) }
  }

  @Test @MainActor func bannerRequiresChoiceAndCanBeDismissed() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let release = try #require(try ReleaseUpdate.parse(fixture(), current: "1.0"))
    let center = AppUpdateCenter(defaults: defaults, fetch: { _ in release })
    #expect(center.checksAtLaunch)
    center.checksAtLaunch = false
    let other = AppUpdateCenter(defaults: defaults, fetch: { _ in throw URLError(.notConnectedToInternet) })
    #expect(!other.checksAtLaunch)
    center.check(manual: true, version: "1.0")
    while center.working { await Task.yield() }
    #expect(center.status == .available(release, busy: false))
    center.dismiss()
    #expect(center.status == .idle)
    other.check(manual: false, version: "1.0")
    while other.working { await Task.yield() }
    #expect(other.status == .idle)
    other.check(manual: true, version: "1.0")
    while other.working { await Task.yield() }
    #expect(other.status == .checkFailed)
  }

  @Test @MainActor func bannerLayouts() throws {
    _ = NSApplication.shared
    let language = L10n.languageIdentifier
    if let expected = ProcessInfo.processInfo.environment["EXPECTED_APP_LANGUAGE"] {
      try #require(language == expected)
    }
    let release = try #require(try ReleaseUpdate.parse(fixture(), current: "1.0"))
    let manifest = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Packaging/Info.plist")
    let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: manifest), format: nil)
    let version = try #require((info as? [String: Any])?["CFBundleShortVersionString"] as? String)
    for width: CGFloat in [660, 960] {
      for dark in [false, true] {
        let layout = VStack(spacing: 4) {
          ReleaseUpdateBanner(status: .available(release, busy: false), install: { _ in }, dismiss: {})
          ReleaseUpdateBanner(status: .available(release, busy: true), install: { _ in }, dismiss: {})
          ReleaseUpdateBanner(status: .installFailed, install: { _ in }, dismiss: {})
          UpdateNoticeBanner(version: version, dismiss: {})
        }
        .frame(width: width)
        .padding(.horizontal, 10)
        .background(Color(red: 1, green: 0, blue: 1))
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.locale, Locale(identifier: language))
        .environment(\.layoutDirection, language == "ar" ? .rightToLeft : .leftToRight)
        let renderer = ImageRenderer(content: layout)
        let image = try #require(renderer.cgImage)
        let rendered = NSBitmapImageRep(cgImage: image)
        let png = try #require(rendered.representation(using: .png, properties: [:]))
        let bitmap = try #require(NSBitmapImageRep(data: png))
        #expect(image.width == Int(width) + 20)
        #expect((110...480).contains(image.height))
        if let folder = ProcessInfo.processInfo.environment["IMAGEVIEWER_LOCALIZED_CONTROLS_OUTPUT"] {
          try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("updates-\(language)-\(Int(width))-\(dark).png"))
        }
        // Compare against rendered color (including the display profile). The
        // fractional last row of the bitmap may be partially transparent.
        let margin = try #require(bitmap.colorAt(x: 1, y: 2)?.usingColorSpace(.sRGB))
        #expect(min(margin.redComponent, margin.blueComponent) - margin.greenComponent > 0.5)
        for y in 1..<(image.height - 1) {
          for x in [3, image.width - 4] {
            let color = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            try #require(abs(color.redComponent - margin.redComponent) < 0.03
              && abs(color.blueComponent - margin.blueComponent) < 0.03
              && abs(color.greenComponent - margin.greenComponent) < 0.03, "x=\(x), y=\(y), \(language)")
          }
        }
      }
    }
  }
}
