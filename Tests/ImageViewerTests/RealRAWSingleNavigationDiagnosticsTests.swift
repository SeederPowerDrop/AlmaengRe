import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import SwiftUI
import Testing

@testable import ImageViewer

/// Opt-in, read-only diagnostics using production preview/detail paths. This
/// measures accepted frame state, not monitor scanout. OS/codec caches are not purged.
@Suite("실제 DNG 한 장 보기 지연 진단", .serialized)
@MainActor
struct RealRAWSingleNavigationDiagnosticsTests {
  @Test("큰 DNG의 미리보기·HDR 정밀 표시·왕복 캐시를 구분한다",
    .enabled(if: ProcessInfo.processInfo.environment["RAW_SINGLE_NAVIGATION_DIAGNOSTICS"] == "1"),
    .timeLimit(.minutes(5)))
  func singleNavigation() async throws {
    let env = ProcessInfo.processInfo.environment
    let folder = URL(fileURLWithPath: try #require(env["IMAGEVIEWER_RAW_DIRECTORY"]))
    let output = URL(fileURLWithPath: try #require(env["RAW_SINGLE_OUTPUT"]))
    let all = try FileManager.default.contentsOfDirectory(at: folder,
      includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
      .filter { $0.pathExtension.lowercased() == "dng" }
      .compactMap { url -> ImageAsset? in
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let size = info.fileSize, size > 0 else { return nil }
        return ImageAsset(url: url, byteCount: Int64(size), modificationDate: info.contentModificationDate)
      }.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
    let count = min(8, max(2, Int(env["RAW_SINGLE_COUNT"] ?? "4") ?? 4))
    try #require(all.count >= count)
    let assets = (0..<count).map { all[min(all.count - 1, $0 * max(1, (all.count - 1) / count))] }
    try #require(assets.count == count)
    let versions = assets.map { ImageFileVersion(url: $0.url) }
    let fallback = env["RAW_SINGLE_PREVIEW_FALLBACK"] == "1"
    let pixels = Int(env["RAW_SINGLE_PIXELS"] ?? "3072") ?? 3072
    var snapshot = ImageResourceSnapshot.currentHardware
    snapshot.isAppActive = true
    let profile = ImageCacheProfile(rawValue: env["IMAGEVIEWER_CACHE_PROFILE"] ?? "") ?? .standard
    let governor = ImageResourceGovernor(mode: .comfortable, cacheProfile: profile, snapshot: snapshot, storageOverride: .internalSSD)
    let pipeline = ImagePipeline(governor: governor)
    await pipeline.setViewerVisibleItemCount(1, prefersUneditedRAWFrames: true)
    let thumbnails = ThumbnailPipeline(governor: governor, diskCache: nil)
    let loader = ViewerFrameLoader()
    var activeID: URL?
    var start = 0.0
    var events: [[String: Any]] = []
    ViewerFrameLoader.diagnosticPresentationObserver = { request, frame, refined in
      guard request.asset.id == activeID else { return }
      events.append(["refined": refined, "seconds": ProcessInfo.processInfo.systemUptime - start,
        "pixels": max(frame.image.width, frame.image.height), "bits": frame.image.bitsPerComponent])
    }
    defer { loader.stop(); ViewerFrameLoader.diagnosticPresentationObserver = nil }
    var results: [[String: Any]] = []
    let cpuStart = cpuSeconds()
    let wallStart = ProcessInfo.processInfo.systemUptime
    let sequence = Array(assets.indices) + Array(assets.indices.reversed())
    for (visit, index) in sequence.enumerated() {
      let asset = assets[index]
      events = []
      activeID = asset.id
      start = ProcessInfo.processInfo.systemUptime
      let request = ViewerFrameRequest(asset: asset, maxPixelSize: pixels, adjustments: .identity, prefersHDR: true)
      loader.load(request, cachedRender: { request in
        await pipeline.cachedStillFrame(for: request.asset, maxPixelSize: request.maxPixelSize,
          adjustments: request.adjustments, prefersHDR: request.prefersHDR)
      }, cachedPreview: { request in
        guard let image = await thumbnails.cachedMemoryPreview(for: request.asset, maxPixelSize: 512) else { return nil }
        return RenderedFrame(image: image, frameIndex: 0, frameCount: 1, duration: nil)
      }, preview: { request in
        let image = try await thumbnails.browsingThumbnail(for: request.asset,
          preciseRAWFallbackPixelSize: fallback ? 512 : nil)
        return RenderedFrame(image: image, frameIndex: 0, frameCount: 1, duration: nil)
      }, render: { request, _ in
        try await pipeline.renderFrame(url: request.asset.url, maxPixelSize: request.maxPixelSize,
          adjustments: request.adjustments, prefersHDR: request.prefersHDR)
      })
      // The middle repeat is the very same destination, not a new navigation.
      if visit == assets.count { continue }
      let deadline = ProcessInfo.processInfo.systemUptime + 35
      while !events.contains(where: { $0["refined"] as? Bool == true }), ProcessInfo.processInfo.systemUptime < deadline {
        try await Task.sleep(for: .milliseconds(5))
      }
      try #require(events.contains { $0["refined"] as? Bool == true }, "Timed out at anonymous index \(index)")
      results.append(["visit": visit, "index": index, "bytes": asset.byteCount ?? 0, "events": events])
    }
    let cache = await pipeline.cacheSnapshot()
    let thumbs = await thumbnails.cacheSnapshot()
    let value: [String: Any] = ["cacheProfile": profile.rawValue, "fallback": fallback, "requestedPixels": pixels, "nonemptyCorpusCount": all.count,
      "visits": results, "wallSeconds": ProcessInfo.processInfo.systemUptime - wallStart,
      "cpuSeconds": cpuSeconds() - cpuStart, "cacheBytes": cache.byteCount, "cacheLimit": cache.byteLimit,
      "thumbnailBytes": thumbs.byteCount, "thumbnailLimit": thumbs.byteLimit,
      "sourceVersionsUnchanged": assets.map { ImageFileVersion(url: $0.url) } == versions,
      "scope": "isolated production frame-loader accepted state; fixed foreground policy; OS and codec caches uncontrolled; no actual screen-paint timing or source paths"]
    try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: output)
    #expect(assets.map { ImageFileVersion(url: $0.url) } == versions)
    print("RAW_SINGLE_DIAGNOSTICS fallback=\(fallback) visits=\(results.count) wall=\(ProcessInfo.processInfo.systemUptime-wallStart)")
  }

  @Test("실제 한 장 뷰어에서 큰 창의 정밀 요청과 복귀 지연을 검사한다",
    .enabled(if: ProcessInfo.processInfo.environment["RAW_SINGLE_NATIVE"] == "1"),
    .timeLimit(.minutes(5)))
  func nativeSingleCanvas() async throws {
    _ = NSApplication.shared
    let env = ProcessInfo.processInfo.environment
    let folder = URL(fileURLWithPath: try #require(env["IMAGEVIEWER_RAW_DIRECTORY"]))
    let output = URL(fileURLWithPath: try #require(env["RAW_SINGLE_OUTPUT"]))
    let suite = "RAWSingleNative.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var resources = ImageResourceSnapshot.currentHardware
    resources.isAppActive = true
    resources.thermal = .nominal
    resources.memoryPressure = .normal
    resources.lowPowerMode = false
    resources.cpuBusyFraction = 0.1
    let profile = ImageCacheProfile(rawValue: env["IMAGEVIEWER_CACHE_PROFILE"] ?? "") ?? .standard
    defaults.set(profile.rawValue, forKey: "ImageViewer.ImageCacheProfile.v1")
    let governor = ImageResourceGovernor(mode: .comfortable, cacheProfile: profile, snapshot: resources,
      storageOverride: .internalSSD, monitorsMemoryPressure: false)
    let store = AppStore(defaults: defaults, monitorsSystemResources: false,
      thumbnailDiskCache: nil, resourceGovernor: governor)
    store.thumbnailPanelPlacement = .hidden
    store.showsFolderTree = false
    store.open(urls: [folder])
    for _ in 0..<2000 where store.isLoading { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!store.isLoading)
    let rawIndices = store.assets.indices.filter { store.assets[$0].fileExtension == "dng" && (store.assets[$0].byteCount ?? 0) > 0 }
    try #require(rawIndices.count >= 8)
    let chosen = (0..<4).map { rawIndices[$0 * ((rawIndices.count - 1) / 4)] }
    let versions = chosen.map { ImageFileVersion(url: store.assets[$0].url) }
    store.setImagesPerPage(1)
    store.presentationMode = .viewer
    store.select(index: chosen[0])
    let shortcuts = ShortcutStore(defaults: defaults)
    var activeID: URL? = store.currentAsset?.id
    var started = ProcessInfo.processInfo.systemUptime
    var events: [[String: Any]] = []
    ViewerFrameLoader.diagnosticPresentationObserver = { request, frame, refined in
      guard request.asset.id == activeID else { return }
      if refined {
        #expect(frame.image.bitsPerComponent >= 16)
        #expect(frame.image.bitmapInfo.contains(.floatComponents))
        #expect(frame.image.colorSpace?.name == CGColorSpace.extendedLinearDisplayP3)
      }
      events.append(["refined":refined,"seconds":ProcessInfo.processInfo.systemUptime-started,
        "requestedPixels":request.maxPixelSize,"pixels":max(frame.image.width,frame.image.height),
        "bits":frame.image.bitsPerComponent])
    }
    let host = NSHostingView(rootView: ViewerCanvas(store: store, shortcuts: shortcuts)
      .environment(\.displayScale, 2))
    let window = NSWindow(contentRect: NSRect(x: -5_000, y: -5_000, width: 1_920, height: 1_000),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderBack(nil)
    defer {
      ViewerFrameLoader.diagnosticPresentationObserver = nil
      window.orderOut(nil); window.contentView = nil; window.close()
    }
    var results: [[String: Any]] = []
    let wall = ProcessInfo.processInfo.systemUptime
    let cpu = cpuSeconds()
    for (visit, ordinal) in [0,1,2,3,2,3,2,1,0].enumerated() {
      let index = chosen[ordinal]
      activeID = store.assets[index].id
      events = []
      started = ProcessInfo.processInfo.systemUptime
      if visit > 0 { store.select(index: index) }
      let deadline = started + 35
      while !events.contains(where: { $0["refined"] as? Bool == true }), ProcessInfo.processInfo.systemUptime < deadline {
        host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(5))
      }
      try #require(events.contains { $0["refined"] as? Bool == true }, "Native target \(ordinal) did not refine")
      results.append(["visit":visit,"index":ordinal,"bytes":store.assets[index].byteCount ?? 0,"events":events])
    }
    let cache = await store.pipeline.cacheSnapshot()
    let fields: [String: Any] = ["cacheProfile":profile.rawValue,"nativeCanvas":true,"visits":results,"wallSeconds":ProcessInfo.processInfo.systemUptime-wall,
      "cpuSeconds":cpuSeconds()-cpu,"cacheBytes":cache.byteCount,"cacheLimit":cache.byteLimit,
      "sourceVersionsUnchanged":chosen.map { ImageFileVersion(url:store.assets[$0].url) } == versions,
      "scope":"production ViewerCanvas plus AppStore in native NSHostingView, 1920x1000 at displayScale 2, fixed foreground nominal normal-pressure policy with live resource monitors disabled; accepted image state not physical paint; OS caches and physical CPU thermals uncontrolled"]
    try JSONSerialization.data(withJSONObject: fields,options:[.prettyPrinted,.sortedKeys]).write(to: output)
    #expect(chosen.map { ImageFileVersion(url:store.assets[$0].url) } == versions)
    print("RAW_SINGLE_NATIVE visits=\(results.count) wall=\(ProcessInfo.processInfo.systemUptime-wall)")
  }

  private func cpuSeconds() -> Double {
    var usage = rusage()
    _ = getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
      + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
  }
}
