import AppKit
import ImageIO
import Testing
@testable import ImageViewer

@Suite("캐시 모드 저장과 Rust 예산 적용", .serialized)
@MainActor
struct ImageCacheProfileTests {
  @Test("빠른 설정 전환은 마지막 캐시 모드를 적용하고 재실행에도 저장한다")
  func persistenceAndLiveBudgets() async throws {
    let name = "CacheProfileTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: name))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("sample.png")
    let context = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
      bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try #require(context.makeImage())
    let destination = try #require(CGImageDestinationCreateWithURL(source as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
    var snapshot = ImageResourceSnapshot(physicalMemory: 16 << 30, activeProcessorCount: 8, appleSilicon: true)
    let governor = ImageResourceGovernor(snapshot: snapshot, storageOverride: .internalSSD, monitorsMemoryPressure: false)
    let store = AppStore(defaults: defaults, monitorsSystemResources: false,
      thumbnailDiskCache: nil, resourceGovernor: governor)
    #expect(store.imageCacheProfile == .standard)
    _ = try await store.pipeline.renderFrame(url: source, maxPixelSize: 64, adjustments: .identity, prefersHDR: false)
    let page = store.pageStartIndex
    let selected = store.selectedURLs
    store.imageCacheProfile = .raw
    try await wait { await store.pipeline.cacheSnapshot().byteLimit == 512 << 20 }
    store.imageCacheProfile = .light
    store.imageLoadingMode = .priority
    store.imageCacheProfile = .raw
    store.imageCacheProfile = .light
    try await wait { await governor.limits(for: source).renderCacheBytes == 64 << 20 }
    let usage = await store.pipeline.cacheSnapshot()
    #expect(usage.byteCount <= usage.byteLimit)
    #expect(store.pageStartIndex == page && store.selectedURLs == selected)
    let restored = AppStore(defaults: defaults, monitorsSystemResources: false, thumbnailDiskCache: nil)
    #expect(restored.imageCacheProfile == .light && restored.imageLoadingMode == .priority)
    snapshot.memoryPressure = .critical
    await governor.update(snapshot)
    #expect(await store.pipeline.cacheSnapshot().byteCount == 0)
    #expect(await governor.limits(for: source).renderCacheBytes == 0)
    store.imageCacheProfile = .raw
    try await wait { defaults.string(forKey: "ImageViewer.ImageCacheProfile.v1") == "raw" }
    // A user preference must never override a critical pressure budget.
    #expect(await governor.limits(for: source).renderCacheBytes == 0)
  }

  @Test("라이트·일반·RAW는 처리량을 바꾸지 않고 메모리 크기와 압박을 따른다")
  func policySafety() {
    for memory in [UInt64(4), 8, 16, 24, 64] {
      var snapshot = ImageResourceSnapshot(physicalMemory: memory << 30,
        activeProcessorCount: 8, appleSilicon: true)
      for mode in ImageLoadingMode.allCases {
        let standard = AdaptiveLoadingPolicy.limits(mode: mode, snapshot: snapshot, storage: .internalSSD)
        for profile in ImageCacheProfile.allCases {
          let limit = AdaptiveLoadingPolicy.limits(mode: mode, snapshot: snapshot,
            storage: .internalSSD, cacheProfile: profile)
          #expect(limit.totalConcurrentLoads == standard.totalConcurrentLoads)
          #expect(limit.prefetchCount == standard.prefetchCount)
          #expect(limit.renderCacheBytes <= 768 << 20)
          if profile == .raw { #expect(limit.renderCacheBytes == min(768 << 20, Int(snapshot.physicalMemory / 32))) }
        }
      }
      snapshot.memoryPressure = .critical
      for profile in ImageCacheProfile.allCases {
        let limits = AdaptiveLoadingPolicy.limits(mode: .priority, snapshot: snapshot,
          storage: .internalSSD, cacheProfile: profile)
        #expect(limits.renderCacheBytes == 0 && limits.thumbnailCacheBytes == 0)
      }
    }
  }

  private func wait(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Cache profile update timed out")
    throw CancellationError()
  }
}
