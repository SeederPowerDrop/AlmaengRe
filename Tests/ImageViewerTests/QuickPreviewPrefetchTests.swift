import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import ImageViewer

@MainActor
@Suite(.serialized)
struct QuickPreviewPrefetchTests {
  private func pipeline(pressure: ImageResourcePressure = .normal) -> ThumbnailPipeline {
    var snapshot = ImageResourceSnapshot.currentHardware
    snapshot.isAppActive = true
    snapshot.memoryPressure = pressure
    snapshot.thermal = .nominal
    snapshot.lowPowerMode = false
    return ThumbnailPipeline(governor: ImageResourceGovernor(snapshot: snapshot,
      storageOverride: .internalSSD, monitorsMemoryPressure: false), diskCache: nil)
  }

  @Test func neighborsReuseExistingPixelsAndStayBounded() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII="))
    for index in 0..<5 { try png.write(to: folder.appendingPathComponent("\(index).png")) }
    let assets = try await ImageLibrary().scan(folder: folder)
    let session = QuickPreviewSession(assets: assets, index: 2, columns: 1, rightToLeft: false, wraps: true)
    let thumbnails = pipeline()
    let existing = try await thumbnails.browsingThumbnail(for: assets[3], maxPixelSize: 256)
    await session.prefetchNeighbors(using: thumbnails)
    #expect(await thumbnails.cachedMemoryPreview(for: assets[3], maxPixelSize: 512) === existing)
    #expect(await thumbnails.cachedMemoryPreview(for: assets[1], maxPixelSize: 512) != nil)
    #expect(await thumbnails.cacheSnapshot().entryCount == 2)
    let paused = pipeline(pressure: .warning)
    await session.prefetchNeighbors(using: paused)
    #expect(await paused.cacheSnapshot().entryCount == 0)
    let cancelled = pipeline()
    let work = Task { await session.prefetchNeighbors(using: cancelled) }
    work.cancel()
    await work.value
    #expect(await cancelled.cacheSnapshot().entryCount == 0)
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["QUICK_PREVIEW_PREFETCH_DIAGNOSTICS"] == "1"))
  func realFolder() async throws {
    let env = ProcessInfo.processInfo.environment
    let folder = URL(fileURLWithPath: try #require(env["PREVIEW_TEST_FOLDER"]))
    let output = URL(fileURLWithPath: try #require(env["PREVIEW_TEST_OUTPUT"]))
    let all = try await ImageLibrary().scan(folder: folder)
      .filter { !$0.isPlaybackMedia && ($0.byteCount ?? 0) > 0 }
      .sorted { $0.url.path < $1.url.path }
    try #require(all.count >= 16)
    let assets = (0..<16).map { all[$0 * all.count / 16] }
    let versions = assets.map { ImageFileVersion(url: $0.url) }
    var rows: [[String: Any]] = []
    for candidate in [false, true, true, false] {
      let thumbnails = pipeline()
      let session = QuickPreviewSession(assets: assets, index: 0, columns: 1, rightToLeft: false, wraps: false)
      for index in 1..<assets.count {
        let cpuStart = cpuSeconds()
        let started = ProcessInfo.processInfo.systemUptime
        if candidate { await session.prefetchNeighbors(using: thumbnails) }
        let preparation = ProcessInfo.processInfo.systemUptime - started
        session.step(1)
        let asset = assets[index]
        let begin = ProcessInfo.processInfo.systemUptime
        let cached = await thumbnails.cachedMemoryPreview(for: asset, maxPixelSize: 512)
        let image: CGImage
        if let cached { image = cached }
        else { image = try await thumbnails.browsingThumbnail(for: asset) }
        let elapsed = ProcessInfo.processInfo.systemUptime - begin
        let cache = await thumbnails.cacheSnapshot()
        rows.append(["candidate": candidate, "visit": index, "preparationMs": preparation * 1000,
          "firstBitmapMs": elapsed * 1000, "ramHit": cached != nil,
          "pixels": image.width * image.height, "cacheBytes": cache.byteCount,
          "cpuMs": (cpuSeconds() - cpuStart) * 1000])
      }
    }
    #expect(assets.map { ImageFileVersion(url: $0.url) } == versions)
    try JSONSerialization.data(withJSONObject: ["eligible": all.count, "sampleCount": assets.count,
      "scope": "Settled-neighbor preparation and first bitmap, fixed normal policy, fresh RAM and no app disk cache; OS caches shared; not native paint or continuous scrolling",
      "rows": rows], options: [.prettyPrinted, .sortedKeys]).write(to: output)
  }
  private func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
      + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
  }

}
