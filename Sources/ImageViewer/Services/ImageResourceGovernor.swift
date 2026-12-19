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
  /// A first frame for a visible movie. Same decoder and shared slot as a thumbnail.
  case viewerPoster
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
    case .source, .viewerPoster: plannedDelay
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
    let url: URL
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
  private var pendingDetails: [(key: ImageResourceWorkKey, file: ImageFileVersion, rawFirst: Bool, hinted: Bool)] = []
  private var activeOperations: [UUID: ImageStorageKind] = [:]
  private var unmountRevision: UInt64 = 0
  private var recentUnmounts: [(revision: UInt64, prefix: String)] = []
  private var lastViewerPreview: (directory: URL, storage: ImageStorageKind, end: ContinuousClock.Instant,
    duration: Duration)?
  private var lastDetail: (directory: URL, end: ContinuousClock.Instant, duration: Duration)?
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
    workload: ImageResourceWorkload = .source, visibleSource: ImageFileVersion? = nil,
    operation: @escaping @Sendable (Int) async throws -> Value
  ) async throws -> Value {
    try await pacedValue(for: key, url: url, priority: priority, workload: workload,
      triesEmbeddedPreview: false, visibleSource: visibleSource) { slot, _ in try await operation(slot) }
  }

  /// A visible tile may use part of the source delay before trying a small
  /// embedded image. The remainder is due before any full decode or Quick Look.
  func pacedValue<Value: Sendable>(
    for key: ImageResourceWorkKey, url: URL, priority: ImageWorkPriority,
    workload: ImageResourceWorkload = .source, triesEmbeddedPreview: Bool,
    isDenseViewerPreview: Bool = false,
    visibleSource: ImageFileVersion? = nil,
    operation: @escaping @Sendable (Int, Int) async throws -> Value
  ) async throws -> Value {
    try Task.checkCancellation()
    beginMonitoringPressure()
    let revision = unmountRevision
    let detail = priority == .viewerDetail
    let largeDNG = (priority == .visible || detail) && visibleSource?.url == url
      && visibleSource.map(VisibleDNGReadAhead.canReadSequentially) == true
    // A fixed USB bridge can hide the medium type. Only the dense viewer
    // gets the single-worker flash budget for its tiny embedded first pass.
    let densePreview = triesEmbeddedPreview && priority == .interactivePreview && isDenseViewerPreview
    let denseJPEG = detail && ["jpg", "jpeg"].contains(url.pathExtension.lowercased())
    let storage = await storageKind(for: url, visibleDenseSource: largeDNG || densePreview || denseJPEG)
    let serialDetail = detail && (largeDNG || denseJPEG) && (storage == .external || storage == .removable)
    if wasUnmounted(url, since: revision) {
      throw CancellationError()
    }
    try Task.checkCancellation()
    if priority == .prefetch, !limits(for: storage).permitsSpeculation {
      throw CancellationError()
    }
    if priority == .idleThumbnail, !permitsIdleThumbnails(for: storage) {
      throw CancellationError()
    }
    // Order only admitted detail work. Under warning, group sensor development
    // without granting speculation or blocking the next navigation preview.
    let rawFirst = serialDetail && largeDNG && permitsVisibleDNGProcessing(on: storage)
      && snapshot.physicalMemory >= 16 << 30
    if var request = requests[key] {
      request.waiters += 1
      requests[key] = request
    } else {
      requests[key] = Request(storage: storage, url: url, waiters: 1)
      if let visibleSource, priority == .visible || detail, visibleSource.url == url,
        storage == .external || storage == .removable {
        pendingDetails.append((key, visibleSource, rawFirst, false))
      }
    }
    await refreshScheduling()
    let result: ImageResourceResult
    let executionID = UUID()
    do {
      if wasUnmounted(url, since: revision) {
        throw CancellationError()
      }
      result = try await scheduler.value(for: key, priority: rawFirst ? .viewerRAWDetail : priority) { slot in
        await self.operationStarted(executionID, storage: storage)
        do {
          // Evaluate source pacing at execution time. Cache-only PNG restoration
          // retains this same worker slot and scheduling/pressure limits without
          // waiting through a delay intended for expensive source decoding.
          let (delay, remaining) = await self.executionDelays(for: storage, workload: workload,
            triesEmbeddedPreview: triesEmbeddedPreview && priority == .interactivePreview)
          let visiblePoster = workload == .viewerPoster && priority == .interactivePreview
          let wait: Duration
          if visiblePoster {
            wait = await self.posterWait(for: url, storage: storage, delay: delay)
          } else {
            wait = serialDetail ? await self.detailWait(for: url, storage: storage, delay: delay)
              : Duration.milliseconds(delay)
          }
          if wait > .zero { try await Task.sleep(for: wait) }
          try Task.checkCancellation()
          let viewerPreview = visiblePoster || (triesEmbeddedPreview && priority == .interactivePreview)
          let start = serialDetail || viewerPreview ? ContinuousClock.now : nil
          let value = try await operation(slot, remaining)
          if let start, !Task.isCancelled {
            if viewerPreview { await self.recordViewerPreview(for: url, storage: storage, start: start) }
            else { await self.recordDetail(for: url, start: start) }
          }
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

  // A serial photo preview or poster already separates decoder starts. Deduct only
  // actual work from the warning delay, once, within the same visible burst.
  private func posterWait(for url: URL, storage: ImageStorageKind, delay: Int) -> Duration {
    let previous = lastViewerPreview
    lastViewerPreview = nil
    let full = Duration.milliseconds(delay)
    guard delay > 12, let previous, snapshot.memoryPressure == .warning,
      snapshot.isAppActive, !snapshot.lowPowerMode, snapshot.thermal == .nominal,
      (snapshot.cpuBusyFraction ?? 0) < 0.65, mode == .comfortable || mode == .priority,
      storage == .internalSSD || storage == .external || storage == .removable, storage == previous.storage,
      limits(for: storage).totalConcurrentLoads == 1,
      ContinuousClock.now - previous.end < .milliseconds(250),
      url.deletingLastPathComponent() == previous.directory else { return full }
    return max(.milliseconds(12), full - previous.duration)
  }

  private func recordViewerPreview(for url: URL, storage: ImageStorageKind, start: ContinuousClock.Instant) {
    guard snapshot.memoryPressure == .warning else { return }
    let end = ContinuousClock.now
    lastViewerPreview = (url.deletingLastPathComponent(), storage, end, end - start)
  }

  /// A slow serial read has already spaced out two decoder starts. Count
  /// that time once for adjacent settled tiles. Never change worker count,
  /// accelerate a burst of cache hits or spend credit on another directory.
  private func detailWait(for url: URL, storage: ImageStorageKind, delay: Int) -> Duration {
    let full = Duration.milliseconds(delay)
    guard delay > 12, let lastDetail, permitsVisibleDNGProcessing(on: storage),
      (snapshot.cpuBusyFraction ?? 0) < 0.65,
      ContinuousClock.now - lastDetail.end < .milliseconds(250),
      url.deletingLastPathComponent() == lastDetail.directory else { return full }
    return max(.milliseconds(12), full - lastDetail.duration)
  }

  private func recordDetail(for url: URL, start: ContinuousClock.Instant) {
    let end = ContinuousClock.now
    lastDetail = (url.deletingLastPathComponent(), end, end - start)
  }

  // Classification and scheduler admission both suspend. Retain a bounded
  // event history so neither hop can re-admit a stale request on a remount.
  private func wasUnmounted(_ url: URL, since revision: UInt64) -> Bool {
    guard revision != unmountRevision, url.isFileURL else { return false }
    if unmountRevision &- revision > UInt64(recentUnmounts.count) { return true }
    return recentUnmounts.contains { $0.revision > revision && url.path.hasPrefix($0.prefix) }
  }

  func volumeUnmounted(_ volume: URL) async {
    guard volume.isFileURL, volume.path != "/" else { return }
    unmountRevision &+= 1
    let prefix = volume.path + "/"
    lastDetail = nil
    lastViewerPreview = nil
    recentUnmounts.append((unmountRevision, prefix))
    if recentUnmounts.count > 16 { recentUnmounts.removeFirst() }
    let keys = Set(requests.compactMap { key, request in
      request.url.isFileURL && request.url.path.hasPrefix(prefix) ? key : nil
    })
    pendingDetails.removeAll { keys.contains($0.key) }
    await scheduler.cancel(keys: keys)
    await classifier.invalidate(volume: volume)
  }

  func stateSnapshot() async -> ImageWorkSchedulerState { await scheduler.stateSnapshot() }

  private func storageKind(for url: URL, visibleDenseSource: Bool = false) async -> ImageStorageKind {
    if let storageOverride { return storageOverride }
    if let storageResolver { return await storageResolver(url) }
    return await classifier.storageKind(for: url, visibleDenseSource: visibleDenseSource)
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
  func visibleDNGPlan(for key: ImageResourceWorkKey) -> VisibleDNGReadPlan {
    guard let index = pendingDetails.firstIndex(where: { $0.key == key }) else { return .init() }
    let entry = pendingDetails.remove(at: index)
    let current = entry.file
    guard !Task.isCancelled, let storage = requests[key]?.storage,
      permitsVisibleDNGProcessing(on: storage) else { return .init() }
    if snapshot.memoryPressure == .warning {
      // Keep the current file in the reclaimable filesystem cache. A Data
      // source would overlap sensor development with an entire compressed RAW.
      return VisibleDNGReadPlan(adviseCurrent: !entry.hinted && VisibleDNGReadAhead.canReadSequentially(current))
    }
    guard snapshot.memoryPressure == .normal else { return .init() }
    var plan = VisibleDNGReadPlan()
    plan.sequential = snapshot.physicalMemory >= 16 << 30
      && VisibleDNGReadAhead.canReadSequentially(current)
    if plan.sequential {
      plan.takeHints = { [weak self] budget in
        await self?.takeHints(after: key, current: current, budget: budget) ?? []
      }
    }
    return plan
  }

  /// Resolve the next inputs *after* the slow read. Other visible tiles may
  /// have arrived or disappeared while it ran. Share one measured byte budget
  /// across small files and never allocate another input buffer here.
  private func takeHints(after key: ImageResourceWorkKey, current: ImageFileVersion,
    budget: Int) -> [VisibleDNGReadPlan.Hint] {
    guard budget > 0, !Task.isCancelled, let request = requests[key],
      request.url == current.url, permitsVisibleDNGReadAhead(on: request.storage)
    else { return [] }
    var remaining = min(budget, 48 << 20)
    var hints: [VisibleDNGReadPlan.Hint] = []
    let directory = current.url.deletingLastPathComponent()
    for rawFirst in [true, false] {
      for index in pendingDetails.indices {
        let next = pendingDetails[index]
        guard next.rawFirst == rawFirst, !next.hinted, next.key.namespace == key.namespace,
          requests[next.key]?.storage == request.storage, let count = next.file.byteCount, count > 0,
          next.file.url != current.url, next.file.url.deletingLastPathComponent() == directory,
          !hints.contains(where: { $0.file.url == next.file.url }) else { continue }
        let length = min(remaining, count)
        pendingDetails[index].hinted = true
        hints.append(.init(file: next.file, byteLimit: length))
        remaining -= length
        if remaining == 0 || hints.count == 4 || VisibleDNGReadAhead.eligible(next.file) { return hints }
      }
    }
    return hints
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
      if request.waiters == 0 && !pendingDetails.isEmpty { pendingDetails.removeAll { $0.key == key } }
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
