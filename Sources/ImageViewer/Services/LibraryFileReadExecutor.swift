import Foundation

/// A blocked filesystem call must not hold ImageLibrary's actor or start an
/// unbounded set of replacement reads on that disk. Cancellation releases the
/// caller, while the actual syscall retains its volume's worker until it returns.
actor LibraryFileReadExecutor {
  static let shared = LibraryFileReadExecutor()
  private struct Output: Sendable { let value: any Sendable }
  private final class Lane {
    let scheduler = ImageWorkScheduler<UUID, Output>(maxConcurrentTasks: 1)
    var users = 0
    var generation: UInt64 = 0
  }
  private var lanes: [String: Lane] = [:]
  private let fallback = Lane()
  private let maximumTrackedLanes: Int
  private let beforeRead: @Sendable ([URL]) throws -> Void

  init(maximumTrackedLanes: Int = 8,
    beforeRead: @escaping @Sendable ([URL]) throws -> Void = { _ in }) {
    self.maximumTrackedLanes = max(1, maximumTrackedLanes)
    self.beforeRead = beforeRead
  }

  func value<Value: Sendable>(urls: [URL], priority: ImageWorkPriority = .visible,
    operation: @escaping @Sendable () throws -> Value) async throws -> Value {
    try Task.checkCancellation()
    let lane = await lane(for: Self.volumeKey(urls))
    lane.users += 1
    lane.generation &+= 1
    defer { lane.users -= 1 }
    let beforeRead = beforeRead
    let result = try await lane.scheduler.value(for: UUID(), priority: priority) { _ in
      try Task.checkCancellation()
      try beforeRead(urls)
      try Task.checkCancellation()
      return Output(value: try operation())
    }
    guard let value = result.value as? Value else { preconditionFailure("Invalid file read result") }
    return value
  }

  private func lane(for key: String) async -> Lane {
    if let retained = lanes[key] { return retained }
    if lanes.count >= maximumTrackedLanes {
      for (oldKey, candidate) in Array(lanes) where candidate.users == 0 {
        let generation = candidate.generation
        let state = await candidate.scheduler.stateSnapshot()
        // Recheck after the actor hop: a new caller may have acquired this lane.
        if candidate.users == 0, candidate.generation == generation, lanes[oldKey] === candidate,
          state.runningCount == 0, state.queuedCount == 0, state.waiterCount == 0 {
          lanes.removeValue(forKey: oldKey)
        }
      }
    }
    if let retained = lanes[key] { return retained }
    guard lanes.count < maximumTrackedLanes else { return fallback }
    let created = Lane()
    lanes[key] = created
    return created
  }

  /// Pure path parsing: classifying a potentially unavailable volume must not
  /// perform resource-value, standardized-URL or reachability calls itself.
  private static func volumeKey(_ urls: [URL]) -> String {
    let roots = Set(urls.map { url in
      let parts = url.pathComponents
      if parts.count > 2, parts[1] == "Volumes" { return "volume:" + parts[2] }
      return "local"
    })
    return roots.count == 1 ? roots.first! : "mixed"
  }

  func stateSnapshot() async -> (trackedLanes: Int, running: Int, queued: Int) {
    var running = 0, queued = 0
    for lane in Array(lanes.values) + [fallback] {
      let state = await lane.scheduler.stateSnapshot()
      running += state.runningCount
      queued += state.queuedCount
    }
    return (lanes.count, running, queued)
  }
}
