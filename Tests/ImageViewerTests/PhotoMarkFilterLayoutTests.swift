import AppKit
import SwiftUI
import Testing

@testable import ImageViewer

@Suite("포함·제외 분류 필터의 다국어 배치", .serialized)
@MainActor
struct PhotoMarkFilterLayoutTests {
  @Test("포함·제외 탭과 좁은 비교 칸을 라이트·다크·RTL로 표시한다",
    arguments: [false, true], [false, true])
  func filterEditorFits(editsExclusions: Bool, isDark: Bool) async throws {
    _ = NSApplication.shared
    let language = L10n.languageIdentifier
    if let expected = ProcessInfo.processInfo.environment["EXPECTED_APP_LANGUAGE"] {
      try #require(language == expected)
    }
    let marks = PhotoMarkStore(inMemory: true)
    await marks.waitUntilReady()
    let filter = PhotoMarkFilter(slots: [.s, .a], excludedSlots: [.e])
    let editor = PhotoMarkFilterEditor(filter: .constant(filter), marks: marks,
      title: PhotoMarkL10n.text("filter.title"), editLabels: {}, editsExclusions: editsExclusions)
    try await capture(editor, width: ViewerUIMetrics.scale(430), maximumHeight: 620,
      name: "editor-\(editsExclusions ? "exclude" : "include")", language: language, isDark: isDark)

    let suite = "PhotoMarkFilterLayoutTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let comparison = FolderComparisonStore(defaults: defaults, alignment: .sequence, photoMarks: marks)
    defer {
      comparison.cancelLoads()
      defaults.removePersistentDomain(forName: suite)
    }
    comparison.first.photoMarkFilter = filter
    let controls = ComparisonPhotoMarkControls(comparison: comparison, pane: comparison.first,
      marks: marks, side: .first)
    try await capture(controls.padding(10), width: 260, maximumHeight: 140,
      name: "comparison-\(editsExclusions ? "exclude" : "include")", language: language, isDark: isDark)
  }

  @Test("현재 분류 이름·조건과 해제 버튼은 좁은 창·사이드바 폭·집중 보기에서도 읽을 수 있다",
    arguments: [false, true])
  func activeScopeFits(isDark: Bool) async throws {
    _ = NSApplication.shared
    let suite = "PhotoMarkFilterScope.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let store = AppStore(defaults: defaults, monitorsSystemResources: false, thumbnailDiskCache: nil)
    defer { defaults.removePersistentDomain(forName: suite) }
    await store.photoMarks.waitUntilReady()
    store.photoMarks.setLabels([.s: "가족과 여행 · Family memories · ذكريات العائلة",
      .a: "인화할 사진 · Photos à imprimer", .e: "검토 제외 · Exclude from review"])
    let language = L10n.languageIdentifier
    for (name, filter) in [
      ("any", PhotoMarkFilter(slots: [.s, .a], excludedSlots: [.e])),
      ("all", PhotoMarkFilter(slots: [.s, .a], matchesAll: true)),
      ("unmarked", PhotoMarkFilter(unmarkedOnly: true)),
    ] {
      store.photoMarkFilter = filter
      for width: CGFloat in [420, 700] {
        try await capture(PhotoMarkFilterScopeView(store: store, marks: store.photoMarks),
          width: width, maximumHeight: 350, name: "scope-\(name)-\(Int(width))",
          language: language, isDark: isDark)
      }
    }
    let reportFixture = FileManager.default.temporaryDirectory
      .appendingPathComponent("PhotoMarkReportLayout-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: reportFixture, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: reportFixture) }
    let missingPhoto = reportFixture.appendingPathComponent("01-trip.jpg")
    try Data("fixture".utf8).write(to: missingPhoto)
    let identity = try #require(PhotoMarkFileIdentity.read(missingPhoto))
    store.photoMarks.toggle(.s, for: ImageAsset(url: missingPhoto, byteCount: 7,
      modificationDate: nil, photoMarkIdentity: identity.key))
    try #require(await store.photoMarks.flushAsync())
    try FileManager.default.removeItem(at: missingPhoto)
    await store.photoMarks.refreshTracking()
    try #require(store.photoMarks.trackingReports.count == 1)
    try await capture(PhotoMarkTrackingReportSheet(marks: store.photoMarks), width: 700,
      maximumHeight: 780, name: "csv-report", language: language, isDark: isDark)
  }

  @Test("분류 패널은 좁은 작업공간에서 세 줄, 넓은 작업공간에서 두 줄 높이 안에 배치된다",
    arguments: [false, true])
  func compactMarkingPanelFits(isDark: Bool) async throws {
    _ = NSApplication.shared
    let suite = "PhotoMarkCompactPanel.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppStore(defaults: defaults, monitorsSystemResources: false, thumbnailDiskCache: nil)
    await store.photoMarks.waitUntilReady()
    store.presentationMode = .overview
    let language = L10n.languageIdentifier
    let panel = PhotoMarkPanel(store: store, marks: store.photoMarks, shortcuts: ShortcutStore(defaults: defaults))
    try await capture(panel, width: 420, maximumHeight: 125, name: "compact-panel-420", language: language, isDark: isDark)
    try await capture(panel, width: 700, maximumHeight: 100, name: "compact-panel-700", language: language, isDark: isDark)
    // Include the comparison target selector at the width left by the folder sidebar.
    store.presentationMode = .folderComparison
    try await capture(panel, width: 420, maximumHeight: 155, name: "compact-comparison-420", language: language, isDark: isDark)
  }

  private func capture<Content: View>(_ content: Content, width: CGFloat, maximumHeight: CGFloat,
    name: String, language: String, isDark: Bool) async throws {
    let gutter: CGFloat = 30
    let root = content
      .frame(width: width)
      .background(ViewerTheme.chrome)
      .padding(gutter)
      .background(Color(red: 1, green: 0, blue: 1))
      .environment(\.locale, Locale(identifier: language))
      .environment(\.layoutDirection, language == "ar" ? .rightToLeft : .leftToRight)
      .environment(\.colorScheme, isDark ? .dark : .light)
    let host = NSHostingView(rootView: root)
    host.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    let size = host.fittingSize
    #expect(abs(size.width - width - 2 * gutter) < 1)
    #expect(size.height <= maximumHeight + 2 * gutter,
      "The production filter must fit without scrolling: \(language), \(name)")
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: NSRect(x: -4_000, y: -4_000,
      width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = host.appearance
    window.contentView = host
    window.orderBack(nil)
    defer { window.orderOut(nil); window.contentView = nil; window.close() }
    try await Task.sleep(for: .milliseconds(150))
    host.layoutSubtreeIfNeeded()
    host.displayIfNeeded()
    let captured = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: captured)
    let bitmap = try #require(captured.converting(to: .sRGB, renderingIntent: .relativeColorimetric))
    let scale = CGFloat(bitmap.pixelsWide) / size.width
    let reference = try #require(bitmap.colorAt(x: 2, y: 2))
    var overflow = 0
    for y in stride(from: CGFloat(10), to: size.height - 10, by: 3) {
      for x in [CGFloat(10), gutter - 8, size.width - gutter + 8, size.width - 10] {
        let pixel = try #require(bitmap.colorAt(x: Int(x * scale), y: Int(y * scale)))
        if max(abs(pixel.redComponent - reference.redComponent),
          abs(pixel.greenComponent - reference.greenComponent),
          abs(pixel.blueComponent - reference.blueComponent)) > 0.04 { overflow += 1 }
      }
    }
    #expect(overflow == 0, "Translated controls must stay within their frame: \(language), \(name)")
    let data = try #require(bitmap.representation(using: .png, properties: [:]))
    #expect(data.count > 3_000)
    if let output = ProcessInfo.processInfo.environment["IMAGEVIEWER_LOCALIZED_CONTROLS_OUTPUT"] {
      let directory = URL(fileURLWithPath: output, isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: directory.appendingPathComponent(
        "photo-mark-filter-\(language)-\(name)-\(isDark ? "dark" : "light").png"))
    }
    print("PHOTO_MARK_FILTER language=\(language) name=\(name) dark=\(isDark) height=\(size.height - 2 * gutter) overflow=\(overflow)")
  }
}
