import Foundation

/// Only immutable, Sendable keys enter this type erasure. A separate namespace per
/// pipeline/result type prevents accidental sharing between metadata and pixels.
struct ImageResourceWorkKey: Hashable, @unchecked Sendable {
  let namespace: UUID
  private let key: AnyHashable

  init<Key: Hashable & Sendable>(namespace: UUID, key: Key) {
    self.namespace = namespace
    self.key = AnyHashable(key)
  }
}

private struct ImageResourceResult: Sendable {
  let value: any Sendable
}

struct ImageResourceUpdate: Sendable {
  let limits: ImageResourceLimits
  let revision: UInt64
}

enum ImageResourceWorkload: Equatable, Sendable {
  case source
  /// Read still-image properties/headers, with no bitmap generation fallback.
  /// Keep the shared slot and pressure limits without full-decode pacing.
  case metadataHeader
  /// Only restore an existing thumbnail PNG; never fall through to source decoding.
  case cachedThumbnail
  /// A compact overview job already waited through its dedicated adaptive policy.
  /// It still uses the shared worker and idle-work admission checks.
  case overviewPreview

  func pacingDelayMilliseconds(_ plannedDelay: Int) -> Int {
    switch self {
    case .source: plannedDelay
    case .metadataHeader, .cachedThumbnail, .overviewPreview: 0
    }
  }
}

/// The app has ONE execution budget for ImageIO, metadata and Quick Look combined.
/// Limits adjust while work is queued. A native decoder keeps its slot until it returns.
actor ImageResourceGovernor {
  private struct OverviewWarmDurationKey: Hashable {
    let storage: ImageStorageKind
    let workKind: OverviewWarmWorkKind
  }

  private struct Request {
    let storage: ImageStorageKind
    var waiters: Int
  }

  private var mode: ImageLoadingMode
  private var cacheProfile: ImageCacheProfile
  private var snapshot: ImageResourceSnapshot
  // At most five tiny values. Invalidate synchronously before an actor hop so a
  // mode/pressure change cannot admit work using a stale policy calculation.
  private var limitsByStorage: [ImageStorageKind: ImageResourceLimits] = [:]
  private let classifier: ImageStorageClassifier
  private let storageOverride: ImageStorageKind?
  private let storageResolver: (@Sendable (URL) async -> ImageStorageKind)?
  private let maximumConcurrentLoadsOverride: Int?
  private let monitorsMemoryPressure: Bool
  private let scheduler = ImageWorkScheduler<ImageResourceWorkKey, ImageResourceResult>(
    maxConcurrentTasks: 4)
  private var requests: [ImageResourceWorkKey: Request] = [:]
  // Only actual visible detail requests, never neighbours inferred from a folder.
  private var pendingDNGs: [(key: ImageResourceWorkKey, file: ImageFileVersion, hinted: Bool)] = []
  private var activeOperations: [UUID: ImageStorageKind] = [:]
  private var schedulingRevision: UInt64 = 0
  private var resourceRevision: UInt64 = 0
  private var clients: [UUID: @Sendable (ImageResourceUpdate) async -> Void] = [:]
  private var pressureMonitor: ImageMemoryPressureMonitor?
  private var overviewWarmDurationEstimates: [OverviewWarmDurationKey: Double] = [:]

  init(
    mode: ImageLoadingMode = .comfortable,
    cacheProfile: ImageCacheProfile = .standard,
    snapshot: ImageResourceSnapshot = .currentHardware,
    storageOverride: ImageStorageKind? = nil,
    storageResolver: (@Sendable (URL) async -> ImageStorageKind)? = nil,
    maximumConcurrentLoadsOverride: Int? = nil,
    monitorsMemoryPressure: Bool = true
  ) {
    self.mode = mode
    self.cacheProfile = cacheProfile
    self.snapshot = snapshot
    self.storageOverride = storageOverride
    self.storageResolver = storageResolver
    self.maximumConcurrentLoadsOverride = maximumConcurrentLoadsOverride
    self.monitorsMemoryPressure = monitorsMemoryPressure
    classifier = ImageStorageClassifier()
  }

  func setMode(_ mode: ImageLoadingMode) async {
    guard self.mode != mode else { return }
    self.mode = mode
    limitsByStorage.removeAll(keepingCapacity: true)
    resourceRevision &+= 1
    await refreshScheduling()
    await notifyCacheClients()
  }

  func update(_ snapshot: ImageResourceSnapshot) async {
    guard self.snapshot != snapshot else { return }
    self.snapshot = snapshot
    limitsByStorage.removeAll(keepingCapacity: true)
    resourceRevision &+= 1
    await refreshScheduling()
    await notifyCacheClients()
  }

  func setCacheProfile(_ profile: ImageCacheProfile) async {
    guard cacheProfile != profile else { return }
    cacheProfile = profile
    limitsByStorage.removeAll(keepingCapacity: true)
    resourceRevision &+= 1
    await notifyCacheClients()
  }

  func limits(for url: URL) async -> ImageResourceLimits {
    let storage = await storageKind(for: url)
    return limits(for: storage)
  }

  /// One compact, disk-only worker can continue with adaptive pacing while the
  /// app is inactive. Critical pressure, serious heat and power-saving choices
  /// still pause it; ordinary CPU contention and warnings increase the interval.
  func overviewWarmDelay(for url: URL,
    workKind: OverviewWarmWorkKind = .sourceFallback) async -> Int? {
    let storage = await storageKind(for: url)
    let key = OverviewWarmDurationKey(storage: storage, workKind: workKind)
    return OverviewWarmPacingPolicy.delayMilliseconds(mode: mode, snapshot: snapshot,
      storage: storage, estimatedWorkSeconds: overviewWarmDurationEstimates[key] ?? 0,
      workKind: workKind)
  }

  /// Called inside the governed operation around native decode plus PNG work,
  /// excluding both scheduler queue time and the adaptive inter-item sleep.
  func recordOverviewWarmDuration(_ seconds: Double, for url: URL,
    workKind: OverviewWarmWorkKind = .sourceFallback) async {
    guard seconds.isFinite, seconds >= 0 else { return }
    let storage = await storageKind(for: url)
    let key = OverviewWarmDurationKey(storage: storage, workKind: workKind)
    let observed = min(10, seconds)
    if let previous = overviewWarmDurationEstimates[key] {
      // React immediately to a costly RAW, then decay cautiously after cheaper
      // embedded previews instead of repeating bursts at the minimum interval.
      overviewWarmDurationEstimates[key] = max(observed, previous * 0.75 + observed * 0.25)
    } else {
      overviewWarmDurationEstimates[key] = observed
    }
  }

  private func permitsIdleThumbnails(for storage: ImageStorageKind) -> Bool {
    OverviewWarmPacingPolicy.delayMilliseconds(mode: mode, snapshot: snapshot,
      storage: storage) != nil
  }

  func registerCacheClient(
    id: UUID, handler: @escaping @Sendable (ImageResourceUpdate) async -> Void
  ) async {
    clients[id] = handler
    beginMonitoringPressure()
    await handler(ImageResourceUpdate(limits: limits(for: .internalSSD), revision: resourceRevision))
  }

  func value<Value: Sendable>(
    for key: ImageResourceWorkKey, url: URL, priority: ImageWorkPriority = .visible,
    workload: ImageResourceWorkload = .source, visibleDNG: ImageFileVersion? = nil,
    operation: @escaping @Sendable (Int) async throws -> Value
  ) async throws -> Value {
    try await pacedValue(for: key, url: url, priority: priority, workload: workload,
      triesEmbeddedPreview: false, visibleDNG: visibleDNG) { slot, _ in try await operation(slot) }
  }

  /// A visible tile may use part of the source delay before trying a small
  /// embedded image. The remainder is due before any full decode or Quick Look.
  func pacedValue<Value: Sendable>(
    for key: ImageResourceWorkKey, url: URL, priority: ImageWorkPriority,
    workload: ImageResourceWorkload = .source, triesEmbeddedPreview: Bool,
    visibleDNG: ImageFileVersion? = nil,
    operation: @escaping @Sendable (Int, Int) async throws -> Value
  ) async throws -> Value {
    try Task.checkCancellation()
    beginMonitoringPressure()
    let largeDNG = priority == .visible && visibleDNG?.url == url
      && visibleDNG.map(VisibleDNGReadAhead.canReadSequentially) == true
    let storage = await storageKind(for: url, visibleLargeDNG: largeDNG)
    try Task.checkCancellation()
    if priority == .prefetch, !limits(for: storage).permitsSpeculation {
      throw CancellationError()
    }
    if priority == .idleThumbnail, !permitsIdleThumbnails(for: storage) {
      throw CancellationError()
    }
    if var request = requests[key] {
      request.waiters += 1
      requests[key] = request
    } else {
      requests[key] = Request(storage: storage, waiters: 1)
      if let visibleDNG, priority == .visible, visibleDNG.url == url,
        storage == .external || storage == .removable {
        pendingDNGs.append((key, visibleDNG, false))
      }
    }
    await refreshScheduling()
    let result: ImageResourceResult
    let executionID = UUID()
    do {
      result = try await scheduler.value(for: key, priority: priority) { slot in
        await self.operationStarted(executionID, storage: storage)
        do {
          // Evaluate source pacing at execution time. Cache-only PNG restoration
          // retains this same worker slot and scheduling/pressure limits without
          // waiting through a delay intended for expensive source decoding.
          let (delay, remaining) = await self.executionDelays(for: storage, workload: workload,
            triesEmbeddedPreview: triesEmbeddedPreview && priority == .interactivePreview)
          if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
          try Task.checkCancellation()
          let value = try await operation(slot, remaining)
          await self.operationFinished(executionID)
          return ImageResourceResult(value: value)
        } catch {
          await self.operationFinished(executionID)
          throw error
        }
      }
    } catch {
      await finishedWaiting(for: key)
      throw error
    }
    await finishedWaiting(for: key)
    try Task.checkCancellation()
    // A namespace is permanently bound to its operation's return type.
    guard let value = result.value as? Value else { preconditionFailure("Image resource result type mismatch") }
    return value
  }

  func stateSnapshot() async -> ImageWorkSchedulerState { await scheduler.stateSnapshot() }

  private func storageKind(for url: URL, visibleLargeDNG: Bool = false) async -> ImageStorageKind {
    if let storageOverride { return storageOverride }
    if let storageResolver { return await storageResolver(url) }
    return await classifier.storageKind(for: url, visibleLargeDNG: visibleLargeDNG)
  }

  private func limits(for storage: ImageStorageKind) -> ImageResourceLimits {
    if let cached = limitsByStorage[storage] { return cached }
    var limits = AdaptiveLoadingPolicy.limits(mode: mode, snapshot: snapshot, storage: storage,
      cacheProfile: cacheProfile)
    if let maximumConcurrentLoadsOverride {
      limits.totalConcurrentLoads = min(limits.totalConcurrentLoads, max(1, maximumConcurrentLoadsOverride))
    }
    limitsByStorage[storage] = limits
    return limits
  }

  func executionDelays(for storage: ImageStorageKind, workload: ImageResourceWorkload,
    triesEmbeddedPreview: Bool) -> (initial: Int, fallback: Int) {
    let delay = workload.pacingDelayMilliseconds(limits(for: storage).interLoadDelayMilliseconds)
    guard triesEmbeddedPreview, workload == .source, mode == .comfortable || mode == .priority,
      snapshot.isAppActive, !snapshot.lowPowerMode, snapshot.memoryPressure != .critical,
      snapshot.thermal == .nominal || snapshot.thermal == .fair,
      storage != .network, storage != .unknown
    else { return (delay, 0) }
    // Preserve the single-worker cap under pressure. Decide both intervals at
    // admission, without classifying the file again on an embedded miss.
    let initial = min(delay, 12)
    return (initial, delay - initial)
  }

  /// Only the admitted visible RAW can use a temporary sequential input.
  /// The following queued RAW receives a kernel hint, never a second buffer.
  func visibleDNGPlan(for key: ImageResourceWorkKey) -> VisibleDNGReadPlan {
    guard let index = pendingDNGs.firstIndex(where: { $0.key == key }) else { return .init() }
    let entry = pendingDNGs.remove(at: index)
    let current = entry.file
    guard !Task.isCancelled, let storage = requests[key]?.storage,
      permitsVisibleDNGProcessing(on: storage) else { return .init() }
    // Under warning, no file-sized input and no speculation. Give the OS a
    // sequential access hint only for the already admitted current decode.
    if snapshot.memoryPressure == .warning {
      return VisibleDNGReadPlan(adviseCurrent: !entry.hinted && VisibleDNGReadAhead.canReadSequentially(current))
    }
    guard snapshot.memoryPressure == .normal else { return .init() }
    var plan = VisibleDNGReadPlan()
    plan.sequential = snapshot.physicalMemory >= 16 << 30
      && VisibleDNGReadAhead.canReadSequentially(current)
    guard let next = pendingDNGs.first,
      !next.hinted, next.key.namespace == key.namespace, requests[next.key]?.storage == storage,
      current.url != next.file.url,
      current.url.deletingLastPathComponent() == next.file.url.deletingLastPathComponent()
    else { return plan }
    pendingDNGs[0].hinted = true
    plan.next = next.file
    return plan
  }

  func permitsVisibleDNGReadAhead(on storage: ImageStorageKind) -> Bool {
    snapshot.memoryPressure == .normal && permitsVisibleDNGProcessing(on: storage)
  }

  private func permitsVisibleDNGProcessing(on storage: ImageStorageKind) -> Bool {
    (storage == .external || storage == .removable)
      && (mode == .priority || mode == .comfortable)
      && limits(for: storage).totalConcurrentLoads == 1
      && snapshot.isAppActive && !snapshot.lowPowerMode && snapshot.memoryPressure != .critical
      && (snapshot.thermal == .nominal || snapshot.thermal == .fair)
      && (snapshot.cpuBusyFraction ?? 0) < 0.8
  }

  private func operationStarted(_ id: UUID, storage: ImageStorageKind) async {
    activeOperations[id] = storage
    await refreshScheduling()
  }

  private func operationFinished(_ id: UUID) async {
    activeOperations.removeValue(forKey: id)
    await refreshScheduling()
  }

  private func finishedWaiting(for key: ImageResourceWorkKey) async {
    if var request = requests[key] {
      request.waiters -= 1
      requests[key] = request.waiters > 0 ? request : nil
      if request.waiters == 0 && !pendingDNGs.isEmpty { pendingDNGs.removeAll { $0.key == key } }
    }
    await refreshScheduling()
  }

  private func refreshScheduling() async {
    let base = limits(for: .internalSSD)
    // Mixed selections use the most conservative outstanding source's I/O limit.
    let waitingLimit = requests.values.reduce(base.totalConcurrentLoads) {
      min($0, limits(for: $1.storage).totalConcurrentLoads)
    }
    let concurrent = activeOperations.values.reduce(waitingLimit) {
      min($0, limits(for: $1).totalConcurrentLoads)
    }
    schedulingRevision &+= 1
    await scheduler.configure(
      concurrencyLimit: concurrent, executionPriority: base.visibleTaskPriority,
      permitsPrefetch: base.permitsSpeculation,
      permitsIdleThumbnails: permitsIdleThumbnails(for: .internalSSD), revision: schedulingRevision)
  }

  private func notifyCacheClients() async {
    let update = ImageResourceUpdate(limits: limits(for: .internalSSD), revision: resourceRevision)
    for client in clients.values { await client(update) }
  }

  private func beginMonitoringPressure() {
    guard monitorsMemoryPressure, pressureMonitor == nil else { return }
    // Standalone exporters/tests can use a pipeline without an AppStore monitor.
    pressureMonitor = ImageMemoryPressureMonitor { [weak self] rawValue in
      Task { await self?.memoryPressureChanged(rawValue) }
    }
  }

  private func memoryPressureChanged(_ rawValue: UInt) async {
    let event = DispatchSource.MemoryPressureEvent(rawValue: rawValue)
    var updated = snapshot
    updated.memoryPressure = event.contains(.critical) ? .critical
      : event.contains(.warning) ? .warning : .normal
    await update(updated)
  }
}
