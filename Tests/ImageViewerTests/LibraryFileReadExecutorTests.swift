import Foundation
import Testing
@testable import ImageViewer

@Suite("지연된 볼륨 읽기의 취소·다른 폴더 열기", .serialized)
@MainActor
struct LibraryFileReadExecutorTests {
  @Test("멈춘 SSD 읽기를 취소해도 실제 작업 수를 유지하고 다른 볼륨은 즉시 연다")
  func blockedReadDoesNotHoldLibraryActor() async throws {
    let gate = BlockedRead()
    let reader = LibraryFileReadExecutor { urls in
      if urls.first?.pathComponents.contains("BlockedReadFixture") == true { gate.wait() }
    }
    let library = ImageLibrary(fileReads: reader)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ReadLane.\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data([0]).write(to: folder.appendingPathComponent("local.jpg"))
    let safety = Task.detached { try await Task.sleep(for: .seconds(3)); gate.release.signal() }
    defer { gate.release.signal(); safety.cancel(); try? FileManager.default.removeItem(at: folder) }
    let blocked = Task { try await library.open(urls: [URL(fileURLWithPath: "/Volumes/BlockedReadFixture/photos")]) }
    try await wait { gate.started == 1 }
    let began = ContinuousClock.now
    blocked.cancel()
    do { _ = try await blocked.value; Issue.record("Cancelled open returned a result") }
    catch is CancellationError {} catch { throw error }
    #expect(began.duration(to: .now) < .seconds(1))
    #expect(await reader.stateSnapshot().running == 1)

    // Same actor, real local directory, while the old syscall still owns its lane.
    let localStart = ContinuousClock.now
    let local = try await library.open(urls: [folder])
    #expect(local.assets.map(\.filename) == ["local.jpg"])
    #expect(localStart.duration(to: .now) < .seconds(1))
    let retry = Task { try await library.open(urls: [URL(fileURLWithPath: "/Volumes/BlockedReadFixture/retry")]) }
    try await wait { await reader.stateSnapshot().queued == 1 }
    retry.cancel()
    do { _ = try await retry.value; Issue.record("Cancelled queued open returned a result") }
    catch is CancellationError {} catch { throw error }
    #expect(gate.started == 1, "A retry must not start another blocked syscall on the same volume")
    gate.release.signal()
    try await wait { await reader.stateSnapshot().running == 0 }
    #expect(gate.started == 1)
  }

  @Test("볼륨별 작업자 장부는 연결 경로가 계속 바뀌어도 한도 안에서 재사용된다")
  func trackedLanesRemainBounded() async throws {
    let reader = LibraryFileReadExecutor(maximumTrackedLanes: 2)
    for index in 0..<20 {
      let value = try await reader.value(urls: [URL(fileURLWithPath: "/Volumes/ReadFixture\(index)/photos")]) { index }
      #expect(value == index)
      #expect(await reader.stateSnapshot().trackedLanes <= 2)
    }
  }

  @Test("빠른 볼륨 교체와 취소가 겹쳐도 실제 파일 작업 수가 장부 한도를 넘지 않는다")
  func concurrentChurnKeepsActualWorkersBounded() async throws {
    let active = ConcurrentReads()
    let reader = LibraryFileReadExecutor(maximumTrackedLanes: 2, beforeRead: { _ in active.read() })
    let tasks = (0..<300).map { index in
      Task { try await reader.value(urls: [URL(fileURLWithPath: "/Volumes/Churn\(index % 16)/photos")]) { index } }
    }
    try await Task.sleep(for: .milliseconds(2))
    for (index, task) in tasks.enumerated() where index.isMultiple(of: 3) { task.cancel() }
    for task in tasks { _ = try? await task.value }
    try await wait { await reader.stateSnapshot().running == 0 }
    #expect(active.maximum > 0 && active.maximum <= 3, "Two tracked lanes plus one bounded overflow lane")
    #expect(await reader.stateSnapshot().trackedLanes <= 2)
  }

  private func wait(_ ready: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !(await ready()) {
      try #require(ContinuousClock.now < deadline)
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  private final class BlockedRead: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var count = 0
    var started: Int { lock.withLock { count } }
    func wait() { lock.withLock { count += 1 }; release.wait() }
  }

  private final class ConcurrentReads: @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0, peak = 0
    var maximum: Int { lock.withLock { peak } }
    func read() {
      lock.withLock { running += 1; peak = max(peak, running) }
      defer { lock.withLock { running -= 1 } }
      Thread.sleep(forTimeInterval: 0.001)
    }
  }
}
