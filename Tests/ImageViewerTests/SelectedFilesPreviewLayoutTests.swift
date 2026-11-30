import AppKit
import SwiftUI
import Testing

@testable import ImageViewer

@Suite("선택 파일 갤러리·목록·상세의 번역 배치", .serialized)
@MainActor
struct SelectedFilesPreviewLayoutTests {
  @Test("실제 대량 RAW 선택도 화면에 필요한 썸네일만 읽는다",
    .enabled(if: ProcessInfo.processInfo.environment["SELECTION_PREVIEW_REAL_RAW"] == "1"))
  func largeRAWSelectionIsLazy() async throws {
    _ = NSApplication.shared
    let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["IMAGEVIEWER_RAW_DIRECTORY"]))
    let assets = try await Task.detached {
      try FileManager.default.contentsOfDirectory(at: folder,
        includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
        .filter { $0.pathExtension.lowercased() == "dng" }
        .compactMap { url -> ImageAsset? in
          let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
          guard let size = values.fileSize, size > 0 else { return nil }
          return ImageAsset(url: url, byteCount: Int64(size), modificationDate: values.contentModificationDate)
        }
    }.value
    try #require(assets.count > 100)
    let versions = assets.map { ImageFileVersion(url: $0.url) }
    let governor = ImageResourceGovernor(mode: .comfortable,
      snapshot: ImageResourceSnapshot(physicalMemory: 16 * 1_024 * 1_024 * 1_024,
        activeProcessorCount: 8, appleSilicon: true), storageOverride: .internalSSD,
      monitorsMemoryPressure: false)
    let pipeline = ImagePipeline(governor: governor)
    let thumbnails = ThumbnailPipeline(governor: governor, diskCache: nil)
    let host = NSHostingView(rootView: SelectedFilesPreview(assets: assets, operation: .move,
      destinationNames: [:], thumbnailPipeline: thumbnails, pipeline: pipeline,
      mode: .constant(.gallery), sort: .constant(.name), ascending: .constant(true)))
    let window = NSWindow(contentRect: NSRect(x: -4_000, y: -4_000, width: 780, height: 420),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host; window.orderBack(nil)
    defer { window.orderOut(nil); window.contentView = nil; window.close() }
    for _ in 0..<200 where await thumbnails.cacheSnapshot().entryCount == 0 {
      host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
      try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .milliseconds(300))
    let cache = await thumbnails.cacheSnapshot()
    #expect(cache.entryCount > 0 && cache.entryCount < 80)
    #expect(cache.byteCount <= cache.byteLimit)
    #expect(assets.map { ImageFileVersion(url: $0.url) } == versions)
    print("SELECTED_RAW_PREVIEW selected=\(assets.count) cachedThumbnails=\(cache.entryCount) bytes=\(cache.byteCount) byteLimit=\(cache.byteLimit) originalsUnchanged=true")
  }

  @Test("최소 폭과 넓은 폭에서 보기·정렬·파일 정보가 겹치지 않는다",
    arguments: SelectedFilesPreviewMode.allCases, [false, true])
  func translatedPreview(mode: SelectedFilesPreviewMode, dark: Bool) async throws {
    _ = NSApplication.shared
    let language = L10n.languageIdentifier
    if let expected = ProcessInfo.processInfo.environment["EXPECTED_APP_LANGUAGE"] { try #require(language == expected) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewLayout-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII="))
    var assets: [ImageAsset] = []
    for name in ["01_landscape_with_a_long_filename.png", "02_portrait.png", "03_square.png"] {
      let url = directory.appendingPathComponent(name)
      try png.write(to: url)
      assets.append(ImageAsset(url: url, byteCount: Int64(png.count), modificationDate: Date(timeIntervalSince1970: 1_700_000_000)))
    }
    let names = Dictionary(uniqueKeysWithValues: assets.map { ($0.url, "copy_" + $0.filename) })
    let pipeline = ImagePipeline()
    let thumbnails = ThumbnailPipeline(diskCache: nil)
    for width in [580, 780] {
      let gutter: CGFloat = 30
      let size = CGSize(width: CGFloat(width) + 2 * gutter, height: 480)
      let content = SelectedFilesPreview(assets: assets, operation: .copy, destinationNames: names,
        thumbnailPipeline: thumbnails, pipeline: pipeline,
        mode: .constant(mode), sort: .constant(.modified), ascending: .constant(false))
        .frame(width: CGFloat(width), height: 420).background(ViewerTheme.chrome)
        .padding(gutter).background(Color(red: 1, green: 0, blue: 1))
        .font(ViewerUIMetrics.font(.body))
        .environment(\.locale, Locale(identifier: language))
        .environment(\.layoutDirection, language == "ar" ? .rightToLeft : .leftToRight)
        .environment(\.colorScheme, dark ? .dark : .light)
      let host = NSHostingView(rootView: content)
      host.frame = NSRect(origin: .zero, size: size)
      let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
      window.setFrameOrigin(NSPoint(x: -5_000, y: -5_000))
      window.isReleasedWhenClosed = false
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      window.contentView = host; window.orderBack(nil)
      defer { window.orderOut(nil); window.contentView = nil; window.close() }
      try await Task.sleep(for: .milliseconds(220))
      host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
      if mode == .details {
        func tables(in view: NSView) -> [NSTableView] {
          (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap { tables(in: $0) }
        }
        let table = try #require(tables(in: host).first)
        #expect(table.numberOfColumns == 5)
        for index in 0..<table.numberOfColumns {
          let rect = table.rect(ofColumn: index)
          #expect(rect.minX >= table.visibleRect.minX - 1 && rect.maxX <= table.visibleRect.maxX + 1,
            "Every column must be visible without horizontal scrolling (\(language), column \(index)")
        }
      }
      let raw = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: raw)
      let bitmap = try #require(raw.converting(to: .sRGB, renderingIntent: .relativeColorimetric))
      let scale = CGFloat(bitmap.pixelsWide) / size.width
      let reference = try #require(bitmap.colorAt(x: 2, y: 2))
      var overflow = 0
      for y in stride(from: 12, to: bitmap.pixelsHigh - 12, by: 4) {
        for x in [CGFloat(8), gutter - 8, size.width - gutter + 8, size.width - 8] {
          let pixel = try #require(bitmap.colorAt(x: Int(x * scale), y: y))
          if max(abs(pixel.redComponent - reference.redComponent), abs(pixel.greenComponent - reference.greenComponent),
            abs(pixel.blueComponent - reference.blueComponent)) > 0.04 { overflow += 1 }
        }
      }
      #expect(overflow == 0)
      if let output = ProcessInfo.processInfo.environment["IMAGEVIEWER_LOCALIZED_CONTROLS_OUTPUT"] {
        let file = URL(fileURLWithPath: output).appendingPathComponent("selection-preview-\(language)-\(mode.rawValue)-\(width)-\(dark ? "dark" : "light").png")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
      }
    }
  }
}
