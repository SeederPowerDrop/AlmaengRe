import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ImageViewer

struct ImagePipelineLoadingTests {
  @Test("외장 RAW 읽기 예고는 화면의 바로 다음 작업 하나와 정상 부하로 한정한다")
  func boundedReadAhead() async throws {
    let normal = ImageResourceSnapshot(physicalMemory: 24 << 30,
      activeProcessorCount: 8, appleSilicon: true)
    let governor = ImageResourceGovernor(snapshot: normal, storageOverride: .removable,
      monitorsMemoryPressure: false)
    func file(_ name: String, _ bytes: Int = 24 << 20) -> ImageFileVersion {
      ImageFileVersion(url: URL(fileURLWithPath: "/Volumes/qa/" + name, isDirectory: false),
        byteCount: bytes, modificationDate: Date(timeIntervalSinceReferenceDate: 0))
    }
    let first = file("first.DNG", 40 << 20)
    let second = file("second.dng")
    #expect(VisibleDNGReadAhead.eligible(first))
    #expect(VisibleDNGReadAhead.canReadSequentially(first))
    #expect(!VisibleDNGReadAhead.canReadSequentially(second))
    #expect(VisibleDNGReadAhead.canReadSequentially(file("limit.dng", 48 << 20)))
    #expect(!VisibleDNGReadAhead.canReadSequentially(file("larger.dng", (48 << 20) + 1)))
    #expect(!VisibleDNGReadAhead.eligible(file("large.dng", 49 << 20)))
    #expect(!VisibleDNGReadAhead.eligible(file("tiny.dng", 4096)))
    #expect(!VisibleDNGReadAhead.eligible(file("photo.jpg")))
    #expect(await governor.permitsVisibleDNGReadAhead(on: .removable))
    #expect(await !governor.permitsVisibleDNGReadAhead(on: .internalSSD))
    #expect(await !governor.permitsVisibleDNGReadAhead(on: .network))
    let namespace = UUID()
    let a = ImageResourceWorkKey(namespace: namespace, key: first)
    let b = ImageResourceWorkKey(namespace: namespace, key: second)
    let deadline = ContinuousClock.now + .seconds(3)
    let job = Task {
      try await governor.value(for: a, url: first.url, visibleDNG: first) { _ in
        while await governor.stateSnapshot().queuedCount < 1 && ContinuousClock.now < deadline {
          try await Task.sleep(for: .milliseconds(2))
        }
        return await governor.visibleDNGPlan(for: a)
      }
    }
    defer { job.cancel() }
    while await governor.stateSnapshot().runningCount < 1 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(2))
    }
    let next = try await governor.value(for: b, url: second.url, visibleDNG: second) { _ in
      await governor.visibleDNGPlan(for: b)
    }
    let plan = try await job.value
    #expect(plan.sequential && plan.next == second)
    #expect(!next.sequential && next.next == nil)
    var snapshot = normal
    snapshot.memoryPressure = .warning
    await governor.update(snapshot)
    #expect(await !governor.permitsVisibleDNGReadAhead(on: .removable))
    let limited = try await governor.value(for: a, url: first.url, visibleDNG: first) { _ in
      await governor.visibleDNGPlan(for: a)
    }
    #expect(!limited.sequential && limited.next == nil && limited.adviseCurrent)
    snapshot.memoryPressure = .critical
    await governor.update(snapshot)
    let critical = try await governor.value(for: a, url: first.url, visibleDNG: first) { _ in
      await governor.visibleDNGPlan(for: a)
    }
    #expect(!critical.sequential && critical.next == nil && !critical.adviseCurrent)
    snapshot = normal
    snapshot.lowPowerMode = true
    await governor.update(snapshot)
    #expect(await !governor.permitsVisibleDNGReadAhead(on: .removable))
  }

  @Test("정밀 RAW 입력은 파일 크기가 바뀌거나 취소되면 전체 버퍼를 만들지 않는다")
  func sequentialDNGGuards() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".dng")
    try Data([1]).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let stale = ImageFileVersion(url: url, byteCount: 40 << 20, modificationDate: Date())
    let result = try VisibleDNGReadAhead.sequentialInput(stale)
    #expect(result == nil)
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try VisibleDNGReadAhead.sequentialInput(stale)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
  }

  @Test("일반 캐시 축소는 최근 HDR 픽셀을 예산 안에 남기고 심각한 압박은 전부 회수한다",
    arguments: [false, true])
  func contractionRetainsRecentFrames(pressureWarning: Bool) async throws {
    let normal = ImageResourceSnapshot(physicalMemory: 24 << 30,
      activeProcessorCount: 8, appleSilicon: true)
    let governor = ImageResourceGovernor(snapshot: normal, storageOverride: .internalSSD,
      monitorsMemoryPressure: false)
    let pipeline = ImagePipeline(governor: governor, reusesDecodedInputs: false)
    var urls: [URL] = []
    var frames: [RenderedFrame] = []
    var edited = ImageAdjustments.identity
    edited.exposure = 0.1
    defer { for url in urls { try? FileManager.default.removeItem(at: url) } }
    // Six 6 MiB HDR frames exceed the contracted 32 MiB budget.
    for _ in 0..<6 {
      let url = temporaryURL(); urls.append(url)
      try writePNG(url: url, width: 1024, height: 768)
      let frame = try await pipeline.renderFrame(url: url, maxPixelSize: 1024,
        adjustments: edited, prefersHDR: true)
      #expect(frame.image.bitsPerComponent == 16)
      frames.append(frame)
    }
    let originalLimit = await pipeline.cacheSnapshot().byteLimit
    var contracted = normal
    if pressureWarning { contracted.memoryPressure = .warning }
    else { contracted.isAppActive = false }
    await governor.update(contracted)
    let smaller = await pipeline.cacheSnapshot()
    #expect(smaller.byteLimit == originalLimit / 4)
    #expect(smaller.byteCount > 0 && smaller.byteCount <= smaller.byteLimit)
    #expect(smaller.entryCount == 5)
    await governor.update(normal)
    let recent = try await pipeline.renderFrame(url: urls[5], maxPixelSize: 1024,
      adjustments: edited, prefersHDR: true)
    #expect(recent.image === frames[5].image)
    // Invalidation on disk must still override a retained bitmap.
    try writePNG(url: urls[5], width: 80, height: 40)
    let replaced = try await pipeline.renderFrame(url: urls[5], maxPixelSize: 1024,
      adjustments: edited, prefersHDR: true)
    #expect(replaced.image !== frames[5].image && replaced.image.width == 80)
    contracted.memoryPressure = .critical
    await governor.update(contracted)
    #expect(await pipeline.cacheSnapshot().byteLimit == 0)
    #expect(await pipeline.cacheSnapshot().byteCount == 0)
    await governor.update(normal)
    let fresh = try await pipeline.renderFrame(url: urls[4], maxPixelSize: 1024,
      adjustments: edited, prefersHDR: true)
    #expect(fresh.image !== frames[4].image)
  }

  @Test("한 장 RAW 완성 프레임과 편집 입력은 같은 총예산을 나누어 쓴다")
  func singleRAWCacheBudgetReturnsToEditing() async throws {
    let gib: UInt64 = 1024 * 1024 * 1024
    let governor = ImageResourceGovernor(mode: .comfortable,
      snapshot: ImageResourceSnapshot(physicalMemory: 24 * gib, activeProcessorCount: 8,
        appleSilicon: true), storageOverride: .internalSSD, monitorsMemoryPressure: false)
    let pipeline = ImagePipeline(governor: governor)
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    try writePNG(url: url, width: 64, height: 64)
    // Register and apply the governor's actual allowance.
    _ = try await pipeline.renderFrame(url: url, maxPixelSize: 256,
      adjustments: .identity, prefersHDR: true)
    let total = await pipeline.cacheSnapshot().byteLimit
    #expect(total == 128 * ImageLoadingPolicy.mebibyte)
    await pipeline.setViewerVisibleItemCount(1, prefersUneditedRAWFrames: true)
    #expect(await pipeline.decodeReuseSnapshot().cache.byteLimit == 0)
    #expect(await pipeline.cacheSnapshot().byteLimit == total)
    await pipeline.setViewerVisibleItemCount(1)
    #expect(await pipeline.decodeReuseSnapshot().cache.byteLimit == 64 * ImageLoadingPolicy.mebibyte)
    #expect(await pipeline.cacheSnapshot().byteLimit == total)
    // Comparisons retain working inputs even if one pane is an unedited RAW.
    await pipeline.setViewerVisibleItemCount(2, prefersUneditedRAWFrames: true)
    #expect(await pipeline.decodeReuseSnapshot().cache.byteLimit == 64 * ImageLoadingPolicy.mebibyte)
    #expect(await pipeline.cacheSnapshot().byteLimit == total)
  }

  private actor FirstStorageLookupGate {
    private var count = 0
    private var blocked: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func resolve() async -> ImageStorageKind {
      count += 1
      if count == 1 {
        await withCheckedContinuation { continuation in
          blocked = continuation
          observer?.resume()
          observer = nil
        }
      }
      return .internalSSD
    }

    func waitUntilBlocked() async {
      if blocked != nil { return }
      await withCheckedContinuation { observer = $0 }
    }

    func release() {
      blocked?.resume()
      blocked = nil
    }
  }

  @Test("Empty RAW files report missing data rather than an unsupported codec")
  func emptyRAWFile() async throws {
    let url = temporaryURL().deletingPathExtension().appendingPathExtension("DNG")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data().write(to: url)
    let pipeline = ImagePipeline()
    do {
      _ = try await pipeline.renderFrame(url: url, maxPixelSize: 512,
        adjustments: .identity, prefersHDR: true)
      Issue.record("An empty RAW file produced pixels")
    } catch ImagePipelineError.emptyFile(let failedURL) {
      #expect(failedURL == url)
    }
    do {
      _ = try await pipeline.metadata(for: url)
      Issue.record("An empty RAW file produced metadata")
    } catch ImagePipelineError.emptyFile(let failedURL) {
      #expect(failedURL == url)
    }
  }

  @Test("A cached image replaced by an empty file is rejected and can be restored")
  func emptyFileRestoration() async throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let pipeline = ImagePipeline()
    try writePNG(url: url, width: 80, height: 40)
    _ = try await pipeline.renderFrame(url: url, maxPixelSize: 256,
      adjustments: .identity, prefersHDR: false)
    try Data().write(to: url)
    do {
      _ = try await pipeline.renderFrame(url: url, maxPixelSize: 256,
        adjustments: .identity, prefersHDR: false)
      Issue.record("Cached pixels concealed an empty source")
    } catch ImagePipelineError.emptyFile { }
    try writePNG(url: url, width: 40, height: 80)
    let restored = try await pipeline.renderFrame(url: url, maxPixelSize: 256,
      adjustments: .identity, prefersHDR: false)
    #expect(restored.image.width == 40 && restored.image.height == 80)
    let metadata = try await pipeline.metadata(for: url)
    #expect(metadata.pixelWidth == 40 && metadata.pixelHeight == 80)
  }

  @Test("Apple Silicon concurrency adapts to available cores and memory")
  func hardwareConcurrencyBudget() {
    let gib: UInt64 = 1_024 * 1_024 * 1_024
    #expect(ImageLoadingPolicy.decodeConcurrency(physicalMemory: 24 * gib,
      activeProcessorCount: 8, appleSilicon: true) == 4)
    #expect(ImageLoadingPolicy.decodeConcurrency(physicalMemory: 8 * gib,
      activeProcessorCount: 8, appleSilicon: true) == 2)
    #expect(ImageLoadingPolicy.decodeConcurrency(physicalMemory: 4 * gib,
      activeProcessorCount: 8, appleSilicon: true) == 1)
    #expect(ImageLoadingPolicy.decodeConcurrency(physicalMemory: 24 * gib,
      activeProcessorCount: 2, appleSilicon: true) == 1)
    #expect(ImageLoadingPolicy.decodeConcurrency(physicalMemory: 24 * gib,
      activeProcessorCount: 8, appleSilicon: false) == 2)
  }

  @Test("HDR preference does not expand an unadjusted SDR thumbnail to half float")
  func sdrFastPathAndColorProfile() async throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    try writePNG(url: url, width: 1200, height: 800)
    let pipeline = ImagePipeline()
    let frame = try await pipeline.renderFrame(url: url, maxPixelSize: 512,
      adjustments: .identity, prefersHDR: true)
    #expect(frame.image.width == 512)
    #expect(frame.image.height <= 342)
    #expect(frame.image.bitsPerComponent == 8)
    #expect(frame.image.colorSpace?.name == CGColorSpace.sRGB)
    #expect(frame.sourcePixelSize == CGSize(width: 1200, height: 800))
    let again = try await pipeline.renderFrame(url: url, maxPixelSize: 510,
      adjustments: .identity, prefersHDR: true)
    #expect(frame.image === again.image)
  }

  @Test("Replacing the same file invalidates both source and rendered caches")
  func replacedFile() async throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let pipeline = ImagePipeline()
    try writePNG(url: url, width: 80, height: 40)
    let first = try await pipeline.renderFrame(url: url, maxPixelSize: 256,
      adjustments: .identity, prefersHDR: false)
    try writePNG(url: url, width: 40, height: 80)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)],
      ofItemAtPath: url.path)
    let second = try await pipeline.renderFrame(url: url, maxPixelSize: 256,
      adjustments: .identity, prefersHDR: false)
    #expect(first.image.width == 80)
    #expect(second.image.width == 40)
    #expect(second.image.height == 80)
    let metadata = try await pipeline.metadata(for: url)
    #expect(metadata.pixelWidth == 40)
  }

  @Test("EXIF orientation is applied in the direct path and original pixel dimensions")
  func orientation() async throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    try writePNG(url: url, width: 80, height: 40, orientation: 6)
    let frame = try await ImagePipeline().renderFrame(url: url, maxPixelSize: 256,
      adjustments: .identity, prefersHDR: true)
    #expect(frame.image.width == 40)
    #expect(frame.image.height == 80)
    #expect(frame.sourcePixelSize == CGSize(width: 40, height: 80))
  }

  @Test("Shared page requests return the same decoded bitmap")
  func sharedPageRequests() async throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    try writePNG(url: url, width: 1600, height: 1200)
    let pipeline = ImagePipeline()
    let frames = try await withThrowingTaskGroup(of: RenderedFrame.self) { group in
      for _ in 0..<10 {
        group.addTask {
          try await pipeline.renderFrame(url: url, maxPixelSize: 512,
            adjustments: .identity, prefersHDR: true)
        }
      }
      var frames: [RenderedFrame] = []
      for try await frame in group { frames.append(frame) }
      return frames
    }
    #expect(frames.count == 10)
    #expect(frames.allSatisfy { $0.image === frames[0].image })
  }

  @Test("Immediate still-frame lookup requires the same rendition and current file version")
  func cachedStillFrameRequiresMatchingRenditionAndFileVersion() async throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    try writePNG(url: url, width: 800, height: 400)
    let version = ImageFileVersion(url: url)
    let asset = ImageAsset(url: url, byteCount: version.byteCount.map(Int64.init),
      modificationDate: version.modificationDate)
    let pipeline = ImagePipeline()
    let rendered = try await pipeline.renderFrame(url: url, maxPixelSize: 512,
      adjustments: .identity, prefersHDR: false)
    let reused = try #require(await pipeline.cachedStillFrame(for: asset, maxPixelSize: 510,
      adjustments: .identity, prefersHDR: false))
    #expect(reused.image === rendered.image)
    let time = try #require(asset.modificationDate).timeIntervalSinceReferenceDate
    for neighbor in [time.nextDown, time.nextUp] {
      let scanned = ImageAsset(url: url, byteCount: asset.byteCount,
        modificationDate: Date(timeIntervalSinceReferenceDate: neighbor))
      let reused = try #require(await pipeline.cachedStillFrame(for: scanned, maxPixelSize: 512,
        adjustments: .identity, prefersHDR: false))
      #expect(reused.image === rendered.image)
    }
    #expect(await pipeline.cachedStillFrame(for: asset, maxPixelSize: 768,
      adjustments: .identity, prefersHDR: false) == nil)
    #expect(await pipeline.cachedStillFrame(for: asset, maxPixelSize: 512,
      adjustments: .identity, prefersHDR: true) == nil)
    var edited = ImageAdjustments.identity
    edited.exposure = 0.5
    #expect(await pipeline.cachedStillFrame(for: asset, maxPixelSize: 512,
      adjustments: edited, prefersHDR: false) == nil)
    let unknown = ImageAsset(url: url, byteCount: asset.byteCount, modificationDate: nil)
    #expect(await pipeline.cachedStillFrame(for: unknown, maxPixelSize: 512,
      adjustments: .identity, prefersHDR: false) == nil)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
      ofItemAtPath: url.path)
    #expect(await pipeline.cachedStillFrame(for: asset, maxPixelSize: 512,
      adjustments: .identity, prefersHDR: false) == nil)
  }

  @Test("Two six-image half-float pages retain fitted frames within the 16 GiB comfortable budget")
  func twoSixImagePagesReuseFinalFramesWithinExistingBudget() async throws {
    let gib: UInt64 = 1024 * 1024 * 1024
    let governor = ImageResourceGovernor(mode: .comfortable,
      snapshot: ImageResourceSnapshot(physicalMemory: 16 * gib, activeProcessorCount: 8,
        appleSilicon: true), storageOverride: .internalSSD, monitorsMemoryPressure: false)
    let pipeline = ImagePipeline(governor: governor)
    await pipeline.setViewerVisibleItemCount(6)
    var adjustments = ImageAdjustments.identity
    adjustments.exposure = 0.1
    var urls: [URL] = []
    var frames: [RenderedFrame] = []
    defer { for url in urls { try? FileManager.default.removeItem(at: url) } }
    for _ in 0..<12 {
      let url = temporaryURL()
      urls.append(url)
      try writePNG(url: url, width: 1024, height: 768)
      let frame = try await pipeline.renderFrame(url: url, maxPixelSize: 1024,
        adjustments: adjustments, prefersHDR: true)
      #expect(frame.image.bitsPerComponent == 16)
      frames.append(frame)
    }
    let snapshot = await pipeline.cacheSnapshot()
    #expect(snapshot.byteLimit == 128 * ImageLoadingPolicy.mebibyte)
    #expect(snapshot.byteCount <= snapshot.byteLimit)
    for (url, frame) in zip(urls, frames) {
      let version = ImageFileVersion(url: url)
      let asset = ImageAsset(url: url, byteCount: version.byteCount.map(Int64.init),
        modificationDate: version.modificationDate)
      let cached = try #require(await pipeline.cachedStillFrame(for: asset, maxPixelSize: 1024,
        adjustments: adjustments, prefersHDR: true))
      #expect(cached.image === frame.image)
    }
    #expect(await pipeline.decodeReuseSnapshot().cache.byteLimit == 32 * ImageLoadingPolicy.mebibyte)
    await pipeline.setViewerVisibleItemCount(1)
    #expect(await pipeline.decodeReuseSnapshot().cache.byteLimit == 64 * ImageLoadingPolicy.mebibyte)
    #expect(await pipeline.cacheSnapshot().byteLimit == snapshot.byteLimit)
  }

  @Test("Delayed storage admission shares completed pixels without repopulating purged caches",
    arguments: [false, true])
  func delayedAdmissionRechecksCache(purgeWhileWaiting: Bool) async throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    try writePNG(url: url, width: 800, height: 400)
    let gate = FirstStorageLookupGate()
    let governor = ImageResourceGovernor(mode: .priority,
      storageResolver: { _ in await gate.resolve() })
    let pipeline = ImagePipeline(governor: governor)
    let load: @Sendable () async throws -> RenderedFrame = {
      try await pipeline.renderFrame(url: url, maxPixelSize: 512,
        adjustments: .identity, prefersHDR: true)
    }
    // The first caller misses the cache but cannot enqueue yet. A second caller
    // completely finishes; this deterministically reproduces the admission race.
    let delayed = Task { try await load() }
    defer { Task { await gate.release() } }
    await gate.waitUntilBlocked()
    let completed = try await load()
    let retained: RenderedFrame
    if purgeWhileWaiting {
      await pipeline.purgeCaches()
      retained = try await load()
      #expect(retained.image !== completed.image)
    } else {
      retained = completed
    }
    await gate.release()
    let resumed = try await delayed.value
    if purgeWhileWaiting { #expect(resumed.image !== retained.image) }
    else { #expect(resumed.image === retained.image) }
    #expect(await pipeline.cacheSnapshot().entryCount == 1)
    let again = try await load()
    #expect(again.image === retained.image)
  }

  @Test("A canceled request can be retried and a purge prevents cache reuse")
  func cancellationAndPurge() async throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    try writePNG(url: url, width: 800, height: 600)
    let pipeline = ImagePipeline()
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await pipeline.renderFrame(url: url, maxPixelSize: 256,
        adjustments: .identity, prefersHDR: true)
    }
    do { _ = try await task.value; Issue.record("Canceled request completed") }
    catch is CancellationError {} catch { throw error }
    let first = try await pipeline.renderFrame(url: url, maxPixelSize: 256,
      adjustments: .identity, prefersHDR: true)
    await pipeline.purgeCaches()
    let second = try await pipeline.renderFrame(url: url, maxPixelSize: 256,
      adjustments: .identity, prefersHDR: true)
    #expect(first.image !== second.image)
  }

  @Test("The fitted page bitmap budget holds across 4, 5 and 10 images")
  func pagePixelBudget() {
    for memoryGiB in [4, 8, 16, 32, 64] {
      for count in [1, 4, 5, 10] {
        let memory = UInt64(memoryGiB) * 1_024 * 1_024 * 1_024
        let pixels = ImageLoadingPolicy.requestedPixels(tileSize: CGSize(width: 2000, height: 1500),
          displayScale: 2, zoom: 1, actualPixels: false, itemCount: count, physicalMemory: memory)
        #expect(pixels * pixels * 8 * count <= 256 * ImageLoadingPolicy.mebibyte)
        #expect(pixels.isMultiple(of: 256))
        #expect(ImageLoadingPolicy.previewPixels(for: pixels) <= 1024)
      }
    }
  }

  @Test("Explicit zoom and actual pixels preserve the existing 8K inspection ceiling")
  func inspectionResolution() {
    let memory: UInt64 = 8 * 1_024 * 1_024 * 1_024
    for count in [1, 4, 5, 10] {
      for actualPixels in [true, false] {
        let pixels = ImageLoadingPolicy.requestedPixels(tileSize: CGSize(width: 2000, height: 1500),
          displayScale: 2, zoom: 16, actualPixels: actualPixels, itemCount: count, physicalMemory: memory)
        #expect(pixels == 8192)
      }
    }
  }

  @Test("The LRU never keeps more decoded bytes than its budget")
  func strictCacheBudget() {
    var cache = ImageCostCache<String, Int>(costLimit: 100)
    cache.insert(1, for: "a", cost: 40)
    cache.insert(2, for: "b", cost: 40)
    #expect(cache.value(for: "a") == 1)
    cache.insert(3, for: "c", cost: 40)
    #expect(cache.value(for: "b") == nil)
    #expect(cache.totalCost == 80)
    cache.insert(4, for: "huge", cost: 101)
    #expect(cache.value(for: "huge") == nil)
    cache.costLimit = 0
    #expect(cache.totalCost == 0)
    #expect(cache.value(for: "a") == nil)
  }

  @Test("EXIF 왕복은 헤더를 다시 읽지 않고 파일 교체·캐시 비우기는 즉시 반영한다")
  func metadataReuseAndFreshness() async throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    try writePNG(url: url, width: 80, height: 40)
    let pipeline = ImagePipeline()
    let first = try await pipeline.metadata(for: url)
    for _ in 0..<12 { #expect(try await pipeline.metadata(for: url) == first) }
    let reused = await pipeline.metadataCacheSnapshot()
    #expect(reused.reads == 1 && reused.hits == 12 && reused.entries == 1)
    #expect(reused.bytes <= reused.limit)
    try writePNG(url: url, width: 45, height: 65)
    let changed = try await pipeline.metadata(for: url)
    #expect(changed.pixelWidth == 45 && changed.pixelHeight == 65)
    #expect(await pipeline.metadataCacheSnapshot().reads == 2)
    await pipeline.purgeCaches()
    #expect(await pipeline.metadataCacheSnapshot().entries == 0)
    #expect(try await pipeline.metadata(for: url) == changed)
    #expect(await pipeline.metadataCacheSnapshot().reads == 3)
  }

  private func temporaryURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("imageviewer-load-\(UUID()).png")
  }

  private func writePNG(url: URL, width: Int, height: Int, orientation: Int = 1) throws {
    let context = try #require(CGContext(data: nil, width: width, height: height,
      bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 0.6))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL,
      UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image,
      [kCGImagePropertyOrientation: orientation] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
  }
}
