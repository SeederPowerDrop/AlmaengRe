import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import ImageViewer

/// Isolated, opt-in diagnostics. No elapsed-time assertions; reproducible inputs
/// and checksums distinguish CPU bookkeeping from native RAW and display costs.
@Suite("자원 정책·작업 예약·RAW 복귀 비용", .serialized)
struct AdaptiveResourcePerformanceTests {
  private var machine: ImageResourceSnapshot {
    ImageResourceSnapshot(physicalMemory: 24 * 1024 * 1024 * 1024,
      activeProcessorCount: 8, appleSilicon: true, cpuBusyFraction: 0.1)
  }

  @Test("반복 정책 계산과 짧은 작업의 예약 비용을 측정한다",
    .enabled(if: ProcessInfo.processInfo.environment["ADAPTIVE_RESOURCE_BENCHMARK"] == "1"))
  func policyAndAdmission() async throws {
    let modes: [ImageLoadingMode] = [.priority, .comfortable, .normal, .slow]
    let storage: [ImageStorageKind] = [.internalSSD, .external, .removable, .network, .unknown]
    var checksum = 0
    let policyStart = ProcessInfo.processInfo.systemUptime
    let policyCPU = cpuSeconds()
    for index in 0..<20_000 {
      let result = AdaptiveLoadingPolicy.limits(mode: modes[index % 4], snapshot: machine,
        storage: storage[(index / 4) % 5])
      checksum &+= result.renderCacheBytes + result.prefetchCount + result.totalConcurrentLoads
    }
    let policySeconds = ProcessInfo.processInfo.systemUptime - policyStart
    let policyCPUSeconds = cpuSeconds() - policyCPU
    let governor = ImageResourceGovernor(snapshot: machine, storageOverride: .internalSSD,
      monitorsMemoryPressure: false)
    let namespace = UUID()
    let url = URL(fileURLWithPath: "/synthetic/governed-cache-work.png")
    let workStart = ProcessInfo.processInfo.systemUptime
    let workCPU = cpuSeconds()
    var workChecksum = 0
    for batch in 0..<24 {
      workChecksum += try await withThrowingTaskGroup(of: Int.self) { group in
        for item in 0..<48 {
          let index = batch * 48 + item
          group.addTask {
            try await governor.value(for: ImageResourceWorkKey(namespace: namespace, key: index),
              url: url, workload: .cachedThumbnail) { _ in index }
          }
        }
        var total = 0
        for try await value in group { total += value }
        return total
      }
    }
    let workSeconds = ProcessInfo.processInfo.systemUptime - workStart
    let workCPUSeconds = cpuSeconds() - workCPU
    let state = await governor.stateSnapshot()
    #expect(workChecksum == (1151 * 1152 / 2))
    #expect(state.runningCount == 0 && state.queuedCount == 0 && state.waiterCount == 0)
    try report("scheduler", ["policyIterations":20_000,"policySeconds":policySeconds,
      "policyCPUSeconds":policyCPUSeconds,"policyChecksum":checksum,
      "workCount":1152,"admissionSeconds":workSeconds,"admissionCPUSeconds":workCPUSeconds,
      "workChecksum":workChecksum,"drained":true,
      "scope":"in-process release policy and governor bookkeeping, trivial synthetic jobs, not end-to-end image speed"])
  }

  @Test("다른 앱 왕복 뒤 같은 RAW HDR 비트맵을 재사용하는지 측정한다",
    .enabled(if: ProcessInfo.processInfo.environment["ADAPTIVE_RESOURCE_BENCHMARK"] == "1"),
    .timeLimit(.minutes(2)))
  func rawForegroundReturn() async throws {
    let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["IMAGEVIEWER_RAW_DIRECTORY"]))
    let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
      .filter { $0.pathExtension.lowercased() == "dng" && ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0 }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
    let url = try #require(urls.first)
    let version = ImageFileVersion(url: url)
    let asset = ImageAsset(url: url, byteCount: version.byteCount.map(Int64.init), modificationDate: version.modificationDate)
    let governor = ImageResourceGovernor(snapshot: machine, storageOverride: .internalSSD, monitorsMemoryPressure: false)
    let pipeline = ImagePipeline(governor: governor)
    await pipeline.setViewerVisibleItemCount(1, prefersUneditedRAWFrames: true)
    let original = try await pipeline.renderFrame(url: url, maxPixelSize: 2048,
      adjustments: .identity, prefersHDR: true)
    #expect(original.image.bitsPerComponent >= 16 && original.image.bitmapInfo.contains(.floatComponents))
    var inactive = machine
    inactive.isAppActive = false
    var visits: [[String: Any]] = []
    for _ in 0..<6 {
      await governor.update(inactive)
      let shrunken = await pipeline.cacheSnapshot()
      #expect(shrunken.byteCount <= shrunken.byteLimit)
      #expect(shrunken.byteLimit == 32 * 1024 * 1024)
      await governor.update(machine)
      let cpu = cpuSeconds()
      let started = ProcessInfo.processInfo.systemUptime
      let cached = await pipeline.cachedStillFrame(for: asset, maxPixelSize: 2048,
        adjustments: .identity, prefersHDR: true)
      let rendered = try await pipeline.renderFrame(url: url, maxPixelSize: 2048,
        adjustments: .identity, prefersHDR: true)
      let seconds = ProcessInfo.processInfo.systemUptime - started
      #expect(rendered.image.width == original.image.width && rendered.image.height == original.image.height)
      #expect(rendered.image.bitsPerComponent == original.image.bitsPerComponent)
      visits.append(["seconds":seconds,"cpuSeconds":cpuSeconds()-cpu,
        "cacheHit":cached != nil,"sameOriginalBitmap":rendered.image === original.image,
        "backgroundBytes":shrunken.byteCount,"backgroundLimit":shrunken.byteLimit])
    }
    #expect(ImageFileVersion(url: url) == version)
    try report("foreground",["visits":visits,"sourceVersionsUnchanged":true,
      "bitmapBytes":original.image.bytesPerRow * original.image.height,
      "scope":"one real DNG HDR 2048 frame, six simulated foreground/background transitions at fixed nominal hardware policy; accepted frame, not screen paint; OS caches uncontrolled"])
  }

  private func cpuSeconds() -> Double {
    var usage = rusage()
    _ = getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
      + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
  }

  private func report(_ name: String, _ fields: [String: Any]) throws {
    let prefix = try #require(ProcessInfo.processInfo.environment["ADAPTIVE_RESOURCE_OUTPUT"])
    let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .prettyPrinted])
    try data.write(to: URL(fileURLWithPath: prefix + "-" + name + ".json"))
    print("ADAPTIVE_RESOURCE_BENCHMARK \(name) complete")
  }
}
