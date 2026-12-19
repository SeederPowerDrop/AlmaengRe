import AppKit
import Darwin
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

enum ImagePipelineError: LocalizedError {
  case emptyFile(URL)
  case unsupported(URL)
  case decodingFailed(URL)
  case renderingFailed(URL)

  var errorDescription: String? {
    switch self {
    case .emptyFile(let url):
      L10n.format("‘%@’은 비어 있는 파일입니다(0바이트). 원본이나 백업에서 다시 복사해 주세요.", url.lastPathComponent)
    case .unsupported(let url):
      L10n.format("지원 코덱으로 ‘%@’을 열 수 없습니다.", url.lastPathComponent)
    case .decodingFailed(let url):
      L10n.format("‘%@’의 이미지 데이터를 읽지 못했습니다.", url.lastPathComponent)
    case .renderingFailed(let url):
      L10n.format("‘%@’을 화면용 이미지로 만들지 못했습니다.", url.lastPathComponent)
    }
  }
}

/// Swift 동시성 경계에서 CGImage를 안전하게 전달하기 위한 불변 결과입니다.
struct RenderedFrame: @unchecked Sendable {
  let image: CGImage
  let frameIndex: Int
  let frameCount: Int
  let duration: TimeInterval?
  let sourcePixelSize: CGSize?

  init(image: CGImage, frameIndex: Int, frameCount: Int, duration: TimeInterval?,
    sourcePixelSize: CGSize? = nil)
  {
    self.image = image
    self.frameIndex = frameIndex
    self.frameCount = frameCount
    self.duration = duration
    self.sourcePixelSize = sourcePixelSize
  }
}

private final class ImageSourceBox: NSObject {
  let source: CGImageSource

  init(_ source: CGImageSource) {
    self.source = source
  }
}

struct VisibleDNGReadPlan: Sendable {
  var adviseCurrent = false
  var sequential = false
  struct Hint: Sendable {
    let file: ImageFileVersion
    let byteLimit: Int
  }
  var takeHints: (@Sendable (Int) async -> [Hint])?
}

enum VisibleDNGReadAhead {
  static func eligible(_ file: ImageFileVersion) -> Bool {
    guard file.url.isFileURL, file.url.pathExtension.lowercased() == "dng",
      let bytes = file.byteCount, (1_048_576...50_331_648).contains(bytes) else { return false }
    return true
  }

  static func eligibleJPEG(_ file: ImageFileVersion) -> Bool {
    file.url.isFileURL && ["jpg", "jpeg"].contains(file.url.pathExtension.lowercased())
      && file.modificationDate != nil && (1...(48 << 20)).contains(file.byteCount ?? 0)
  }

  static func canReadSequentially(_ file: ImageFileVersion) -> Bool {
    eligible(file) && (file.byteCount ?? 0) >= 20 << 20 && file.modificationDate != nil
  }

  /// Large RAW files can cause interleaved faults on slow USB bridges when
  /// Core Image reads lazily while the next file is being advised. Finish the
  /// admitted input first. Keep it local to this decode, never in sourceCache.
  static func sequentialInput(_ file: ImageFileVersion) throws -> Data? {
    guard canReadSequentially(file), let count = file.byteCount else { return nil }
    try Task.checkCancellation()
    let fd = file.url.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else { return -1 }
      return Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    }
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }
    var initial = stat()
    guard fstat(fd, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG,
      initial.st_size == count else { return nil }
    // Admission and actual I/O are separated by actor hops. Fall back to
    // the URL decoder even if warning began just after normal admission.
    guard ImageMemoryPressureMonitor.currentPressure == .normal else { return nil }
    var data = Data(count: count)
    try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
      var offset = 0
      while offset < count {
        try Task.checkCancellation()
        let n = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), min(1 << 20, count - offset))
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw ImagePipelineError.decodingFailed(file.url) }
        offset += n
      }
    }
    try Task.checkCancellation()
    var final = stat()
    guard fstat(fd, &final) == 0, final.st_size == initial.st_size,
      final.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec,
      final.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec
    else { throw ImagePipelineError.decodingFailed(file.url) }
    return data
  }

  /// Use the admitted read itself, never a calibration pass. Limit advice to
  /// roughly one RAW render interval. A RAM-speed read needs no extra I/O.
  static func nextHintBytes(readBytes: Int, elapsed: TimeInterval) -> Int {
    guard elapsed.isFinite, elapsed > 0, readBytes > 0 else { return 0 }
    let throughput = Double(readBytes) / elapsed
    guard throughput < 256 * 1_048_576 else { return 0 }
    return min(48 << 20, Int(throughput * 0.35))
  }

  /// A kernel cache hint only. No user-space file buffer, persistent copy,
  /// extra decoder or fallback read. Do not follow links or open special files.
  static func advise(_ file: ImageFileVersion, byteLimit: Int = 48 << 20,
    paceCurrentRead: Bool = false) {
    guard !Task.isCancelled, eligible(file) || eligibleJPEG(file), let bytes = file.byteCount else { return }
    let fd = file.url.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else { return -1 }
      return Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    }
    guard fd >= 0 else { return }
    defer { Darwin.close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size == bytes, !Task.isCancelled else { return }
    // F_RDADVISE can block for the entire requested span on a USB volume.
    // Limit one uninterruptible call, even if the current page was abandoned.
    adviseRanges(byteCount: min(bytes, byteLimit)) { offset, length in
      guard ImageMemoryPressureMonitor.currentPressure != .critical else { return false }
      var range = radvisory(ra_offset: off_t(offset), ra_count: Int32(length))
      guard fcntl(fd, F_RDADVISE, &range) == 0 else { return false }
      guard paceCurrentRead else { return true }
      // On removable media the hint can return immediately while the
      // transfer is still queued. Touch only the last byte of this range
      // before submitting another. This gives navigation a cancellation
      // point without retaining a second, file-sized input under pressure.
      guard !Task.isCancelled else { return false }
      var byte: UInt8 = 0
      return pread(fd, &byte, 1, off_t(offset + length - 1)) == 1
    }
  }

  static func advisePending(_ hints: [VisibleDNGReadPlan.Hint]) async {
    for hint in hints {
      guard !Task.isCancelled else { return }
      advise(hint.file, byteLimit: hint.byteLimit)
    }
  }

  static func adviseRanges(byteCount: Int, issue: (Int, Int) -> Bool) {
    var offset = 0
    while offset < byteCount && !Task.isCancelled {
      let length = min(4 << 20, byteCount - offset)
      guard issue(offset, length) else { return }
      offset += length
    }
  }
}

private struct FrameCacheKey: Hashable, Sendable {
  let file: ImageFileVersion
  let frameIndex: Int
  let pixelSize: Int?
  let adjustments: ImageAdjustments
  let prefersHDR: Bool
  let usesSpatialPreview: Bool
  let generation: UInt64

  var needsSerialDecoder: Bool {
    // Full-size exports, RAW, TIFF, floating point and custom decoders may need
    // a full-size workspace even when their resulting thumbnail is small.
    guard pixelSize != nil else { return true }
    return !["jpg", "jpeg", "png", "heic", "heif", "hif", "webp", "gif", "avif", "jxl", "bmp"]
      .contains(file.url.pathExtension.lowercased())
  }
}

private extension ImageAdjustments {
  var usesSpatialFiltering: Bool {
    noiseReduction > 0 || sharpness > 0 || texture > 0 || clarity > 0
  }
}

/// A small worker pool keeps multi-image pages moving without spawning a decoder
/// per file. The scheduler prioritizes visible work and shares identical requests.
actor ImagePipeline {
  private let workers: [ImageDecoder]
  private let largeImageDecoder: ImageDecoder
  private let decodedInputs: DecodedImageInputCache
  private let reusesDecodedInputs: Bool
  private let metadataDecoder = ImageDecoder()
  private let governor: ImageResourceGovernor
  private let renderNamespace = UUID()
  private let metadataNamespace = UUID()
  private let cacheClientID = UUID()
  private var cache = ImageCostCache<FrameCacheKey, RenderedFrame>(costLimit: 0)
  // Under pressure the visible tiles already own their bitmaps. Keep only
  // weak references here, so the existing LRU can hold the page we left.
  private struct DisplayedStill {
    weak var image: CGImage?
    let sourcePixelSize: CGSize?
    let duration: TimeInterval?

    var frame: RenderedFrame? {
      guard let image else { return nil }
      return RenderedFrame(image: image, frameIndex: 0, frameCount: 1,
        duration: duration, sourcePixelSize: sourcePixelSize)
    }
  }
  private var displayedStills: [FrameCacheKey: DisplayedStill] = [:]
  private var exchangesDisplayedStills: Bool {
    favorsFinalViewerFrames && cache.costLimit > 0 && cache.costLimit <= 32 * ImageLoadingPolicy.mebibyte
  }

  // Small metadata values only; no source handles or decoded image buffers.
  // Minimum accounting cost also bounds the entry count to 64.
  private var metadataCache = ImageCostCache<ImageFileVersion, ImageMetadata>(costLimit: 1_048_576)
  private var metadataCacheHits: UInt64 = 0
  private var metadataReads: UInt64 = 0
  private var generation: UInt64 = 0
  private var resourceRevision: UInt64 = 0
  private var registeredCacheClient = false
  private var viewerPageSize = 1
  private var rawReuseRemaining = 0
  private var favorsFinalViewerFrames = false
  private var favorsUneditedRAWFrames = false

  init(maxConcurrentDecodes: Int? = nil, governor: ImageResourceGovernor? = nil,
    reusesDecodedInputs: Bool = true, preparesUneditedRAWInputs: Bool = false,
    usesMetalRAWInputs: Bool = true, releasesRenderContextsOnPurge: Bool = true)
  {
    let decodedInputs = DecodedImageInputCache()
    self.decodedInputs = decodedInputs
    self.reusesDecodedInputs = reusesDecodedInputs
    workers = (0..<4).map { _ in ImageDecoder(decodedInputs: reusesDecodedInputs ? decodedInputs : nil,
      preparesUneditedRAWInputs: preparesUneditedRAWInputs, usesMetalRAWInputs: usesMetalRAWInputs,
      releasesRenderContextsOnPurge: releasesRenderContextsOnPurge) }
    largeImageDecoder = ImageDecoder(decodedInputs: reusesDecodedInputs ? decodedInputs : nil,
      preparesUneditedRAWInputs: preparesUneditedRAWInputs, usesMetalRAWInputs: usesMetalRAWInputs,
      releasesRenderContextsOnPurge: releasesRenderContextsOnPurge)
    self.governor = governor ?? ImageResourceGovernor(
      mode: maxConcurrentDecodes == nil ? .comfortable : .priority,
      maximumConcurrentLoadsOverride: maxConcurrentDecodes)
  }

  func metadata(for url: URL) async throws -> ImageMetadata {
    try Task.checkCancellation()
    let file = ImageFileVersion(url: url)
    guard file.byteCount != 0 else { throw ImagePipelineError.emptyFile(url) }
    if let cached = cachedMetadata(for: file) { return cached }
    let inputGeneration = generation
    let decoder = metadataDecoder
    let result: ImageMetadata = try await governor.value(
      for: ImageResourceWorkKey(namespace: metadataNamespace, key: file),
      url: url
    ) { _ in
      // A visible render can have supplied the header while this request
      // waited for the shared decoder. Recheck before opening the source.
      if let cached = await self.metadataAtAdmission(for: file) { return cached }
      if MediaFormatRegistry.isAudio(url) { return AudioMediaPreview.metadata(for: url) }
      if MediaFormatRegistry.isVideo(url) {
        return try await VideoMediaReader.metadata(for: url)
      }
      return try await decoder.metadata(for: url)
    }
    try Task.checkCancellation()
    rememberMetadata(result, for: file, generation: inputGeneration)
    return result
  }

  private func metadataAtAdmission(for file: ImageFileVersion) -> ImageMetadata? {
    if let cached = cachedMetadata(for: file) { return cached }
    metadataReads &+= 1
    return nil
  }

  private func cachedMetadata(for file: ImageFileVersion) -> ImageMetadata? {
    guard file.byteCount != nil, file.modificationDate != nil,
      let metadata = metadataCache.value(for: file) else { return nil }
    metadataCacheHits &+= 1
    return metadata
  }

  private func rememberMetadata(_ result: ImageMetadata, for file: ImageFileVersion, generation revision: UInt64) {
    if revision == generation, file.byteCount != nil, file.modificationDate != nil {
      let strings = [result.colorModel, result.profileName, result.typeIdentifier, result.cameraMake,
        result.cameraModel, result.lensModel, result.imageDescription, result.copyright,
        result.software, result.artist, result.capturedAt]
      let cost = 16_384 + strings.compactMap { $0 }.reduce(0) { $0 + $1.utf8.count * 2 }
      metadataCache.insert(result, for: file, cost: cost)
    }
  }

  func metadataCacheSnapshot() -> (entries: Int, bytes: Int, limit: Int, hits: UInt64, reads: UInt64) {
    (metadataCache.count, metadataCache.totalCost, metadataCache.costLimit, metadataCacheHits, metadataReads)
  }

  func renderFrame(
    url: URL,
    frameIndex: Int = 0,
    maxPixelSize: Int?,
    adjustments: ImageAdjustments,
    prefersHDR: Bool,
    priority: ImageWorkPriority = .visible, isDenseViewerDetail: Bool = false,
    isMultiImagePage: Bool = false
  ) async throws -> RenderedFrame {
    try Task.checkCancellation()
    if MediaFormatRegistry.isPlaybackMedia(url), maxPixelSize == nil || !adjustments.isIdentity {
      // Playback-media previews are for display only. Image export and image
      // adjustments must not silently turn video/audio into a still image.
      throw ImagePipelineError.unsupported(url)
    }
    if MediaFormatRegistry.isAudio(url), let maxPixelSize {
      return try AudioMediaPreview.frame(for: url, maxPixelSize: maxPixelSize)
    }
    await registerCacheClientIfNeeded()
    let key = frameCacheKey(file: ImageFileVersion(url: url), frameIndex: frameIndex,
      maxPixelSize: maxPixelSize, adjustments: adjustments, prefersHDR: prefersHDR, priority: priority)
    // Use fresh file information, so restoring an empty file needs no cache reset.
    guard key.file.byteCount != 0 else { throw ImagePipelineError.emptyFile(url) }
    if let frame = cachedFrame(for: key) { return frame }
    let inputGeneration = decodedInputs.generationToken()

    let workers = workers
    let largeImageDecoder = largeImageDecoder
    let workKey = ImageResourceWorkKey(namespace: renderNamespace, key: key)
    // The same settled-page scheduling applies to small grids. This affects
    // admission only, not their quality policy or the single-photo decoder.
    let pageDetail = isMultiImagePage || isDenseViewerDetail
    let visibleSource = pageDetail && priority == .visible && key.frameIndex == 0
      && key.pixelSize != nil && key.prefersHDR && adjustments.isIdentity
      && (VisibleDNGReadAhead.eligible(key.file) || VisibleDNGReadAhead.eligibleJPEG(key.file))
      ? key.file : nil
    let frame = try await governor.value(
      for: workKey, url: url,
      priority: pageDetail && priority == .visible && key.frameIndex == 0
        && key.pixelSize != nil && adjustments.isIdentity ? .viewerDetail : priority,
      visibleSource: visibleSource
    ) { [governor] slot in
      // Storage admission can suspend a caller after its first cache miss. A
      // second caller may finish before this job reaches the scheduler at all.
      if let cached = await self.cachedFrame(for: key) { return cached }
      if MediaFormatRegistry.isVideo(key.file.url) {
        let frame = try await VideoMediaReader.posterFrame(for: key.file.url,
          maxPixelSize: key.pixelSize ?? 512)
        return try await self.remember(frame, for: key)
      }
      let decoder = key.needsSerialDecoder ? largeImageDecoder : workers[slot]
      let plan = visibleSource != nil ? await governor.visibleDNGPlan(for: workKey) : VisibleDNGReadPlan()
      let (frame, metadata) = try await decoder.renderFrame(
        file: key.file, inputGeneration: inputGeneration,
        frameIndex: key.frameIndex, maxPixelSize: key.pixelSize,
        adjustments: key.adjustments, prefersHDR: key.prefersHDR,
        usesSpatialPreview: key.usesSpatialPreview,
        hdrFallback: key.needsSerialDecoder ? nil : largeImageDecoder, dngPlan: plan,
        collectsMetadata: pageDetail && key.frameIndex == 0 && key.pixelSize != nil
          && priority == .visible && ["jpg", "jpeg", "dng"].contains(url.pathExtension.lowercased()))
      if let metadata {
        try Task.checkCancellation()
        await self.rememberMetadata(metadata, for: key.file, generation: key.generation)
      }
      // Publish before completing the shared job, so later admitted work can
      // find these exact pixels even before the original waiter resumes.
      return try await self.remember(frame, for: key,
        displayed: isDenseViewerDetail && priority == .visible && adjustments.isIdentity)
    }
    try Task.checkCancellation()
    return frame
  }

  /// Looks for an exact RAM candidate before checking whether the source changed.
  func cachedStillFrame(
    for asset: ImageAsset, maxPixelSize: Int, adjustments: ImageAdjustments, prefersHDR: Bool,
    departing: RenderedFrame? = nil
  ) -> RenderedFrame? {
    guard !Task.isCancelled, cache.count > 0 || !displayedStills.isEmpty else { return nil }
    // Retrieve the destination before charging the outgoing image. The old
    // frame can only be promoted under the exact version that produced it.
    var destination: FrameCacheKey?
    defer {
      if exchangesDisplayedStills, let departing,
        let old = displayedStills.first(where: { $0.value.image === departing.image }),
        old.key.file.url != asset.url, old.key.generation == generation, let previous = old.value.frame {
        if let destination { cache.removeValue(for: destination) }
        let raw = ImageFormatRegistry.cameraRAWExtensions.contains(old.key.file.url.pathExtension.lowercased())
        let cost = previous.image.bytesPerRow * previous.image.height
        // Slot callbacks can arrive in any order. A departing JPEG must not
        // evict a developed RAW whose incoming slot has yet to claim it.
        if raw || rawReuseRemaining == 0 || cost <= cache.costLimit - cache.totalCost {
          cache.insert(previous, for: old.key, cost: cost, reuseWindow: raw ? viewerPageSize : 0)
        }
      }
    }
    guard !asset.isPlaybackMedia,
      let knownSize = asset.byteCount, let byteCount = Int(exactly: knownSize), byteCount > 0,
      let modificationDate = asset.modificationDate else { return nil }
    // Folder scan dates cross the Rust boundary as Unix-epoch doubles. At
    // current timestamps this can round one step away from Foundation's date.
    // Neighboring keys only identify candidates. Fresh version equality is exact.
    let time = modificationDate.timeIntervalSinceReferenceDate
    var freshVersion: ImageFileVersion?
    for candidate in [time, time.nextDown, time.nextUp] {
      let file = ImageFileVersion(url: asset.url, byteCount: byteCount,
        modificationDate: Date(timeIntervalSinceReferenceDate: candidate))
      let key = frameCacheKey(file: file, frameIndex: 0, maxPixelSize: maxPixelSize,
        adjustments: adjustments, prefersHDR: prefersHDR, priority: .visible)
      guard let frame = cachedFrame(for: key), frame.frameIndex == 0, frame.frameCount == 1
      else { continue }
      if freshVersion == nil { freshVersion = ImageFileVersion(url: asset.url) }
      if freshVersion == file {
        if exchangesDisplayedStills, departing != nil, adjustments.isIdentity {
          destination = key
          trackDisplayed(frame, for: key)
        }
        return frame
      }
    }
    return nil
  }

  private func frameCacheKey(
    file: ImageFileVersion, frameIndex: Int, maxPixelSize: Int?, adjustments: ImageAdjustments,
    prefersHDR: Bool, priority: ImageWorkPriority
  ) -> FrameCacheKey {
    FrameCacheKey(file: file, frameIndex: max(0, frameIndex),
      pixelSize: maxPixelSize.map(ImageLoadingPolicy.pixelBucket),
      adjustments: adjustments, prefersHDR: prefersHDR,
      usesSpatialPreview: priority == .interactivePreview && adjustments.usesSpatialFiltering,
      generation: generation)
  }

  private func cachedFrame(for key: FrameCacheKey) -> RenderedFrame? {
    guard key.generation == generation else { return nil }
    return cache.value(for: key) ?? displayedStills[key]?.frame
  }

  private func trackDisplayed(_ frame: RenderedFrame, for key: FrameCacheKey) {
    guard displayedStills[key]?.image !== frame.image else { return }
    if displayedStills.count >= 32 {
      displayedStills = displayedStills.filter { $0.value.image != nil }
      if displayedStills.count >= 32, let first = displayedStills.keys.first {
        displayedStills.removeValue(forKey: first)
      }
    }
    displayedStills[key] = DisplayedStill(image: frame.image,
      sourcePixelSize: frame.sourcePixelSize, duration: frame.duration)
  }

  private func remember(_ frame: RenderedFrame, for key: FrameCacheKey,
    displayed: Bool = false) throws -> RenderedFrame {
    try Task.checkCancellation()
    if key.pixelSize != nil, key.generation == generation {
      let cost = frame.image.bytesPerRow * frame.image.height
      if displayed, exchangesDisplayedStills, frame.frameCount == 1, frame.frameIndex == 0,
        key.frameIndex == 0, cost <= cache.costLimit {
        trackDisplayed(frame, for: key)
        if cost > cache.costLimit - cache.totalCost { return frame }
      }
      cache.insert(frame, for: key, cost: cost)
    }
    return frame
  }

  func prefetch(urls: [URL], maxPixelSize: Int, prefersHDR: Bool) async {
    guard let first = urls.first else { return }
    let limits = await governor.limits(for: first)
    guard limits.permitsSpeculation else { return }
    for url in urls.prefix(limits.prefetchCount) {
      guard !Task.isCancelled else { return }
      _ = try? await renderFrame(url: url, maxPixelSize: maxPixelSize,
        adjustments: .identity, prefersHDR: prefersHDR, priority: .prefetch)
    }
  }

  func purgeCaches() async {
    generation &+= 1
    displayedStills.removeAll()
    metadataCache.removeAll()
    cache.removeAll()
    decodedInputs.removeAll()
    await clearDecoderCaches()
  }

  func cacheSnapshot() -> ImageCacheSnapshot {
    let inputs = decodedInputs.snapshot().cache
    return ImageCacheSnapshot(entryCount: cache.count + inputs.entryCount,
      byteCount: cache.totalCost + inputs.byteCount, byteLimit: cache.costLimit + inputs.byteLimit)
  }

  /// Larger visible pages retain two settled pages within the same total budget.
  /// Unedited single RAWs need no editing intermediates: use that share for
  /// completed HDR frames instead, without increasing the combined allowance.
  func setViewerVisibleItemCount(_ count: Int, prefersUneditedRAWFrames: Bool = false) {
    guard !Task.isCancelled else { return }
    let favorsFinalFrames = count > 4
    // A mixed page calls this once per tile. Do not switch the cache split
    // back and forth as JPEG and RAW requests arrive in different orders.
    if count != viewerPageSize || !favorsFinalFrames { rawReuseRemaining = 0 }
    viewerPageSize = count
    if favorsFinalFrames {
      // Expire after a page of non-RAW requests, even at the same grid size.
      rawReuseRemaining = prefersUneditedRAWFrames ? count : max(0, rawReuseRemaining - 1)
    }
    let favorsRAWFrames = (count == 1 && prefersUneditedRAWFrames) || rawReuseRemaining > 0
    guard favorsFinalViewerFrames != favorsFinalFrames
      || favorsUneditedRAWFrames != favorsRAWFrames else { return }
    favorsFinalViewerFrames = favorsFinalFrames
    favorsUneditedRAWFrames = favorsRAWFrames
    allocateCacheBudget(cacheSnapshot().byteLimit)
  }

  private func allocateCacheBudget(_ budget: Int) {
    // Under a contracted budget a fitted half-float RAW can be larger than
    // the entire intermediate share. Reassign it to final frames on RAW grids.
    let contracted = budget <= 32 * ImageLoadingPolicy.mebibyte
    let denseInputShare = contracted ? budget / 8 : budget / 4
    let finalOnly = favorsUneditedRAWFrames && (!favorsFinalViewerFrames || contracted)
    let inputShare = finalOnly ? 0 : favorsFinalViewerFrames ? denseInputShare : budget / 2
    let inputBudget = reusesDecodedInputs ? min(64 * ImageLoadingPolicy.mebibyte, inputShare) : 0
    decodedInputs.setCostLimit(inputBudget)
    cache.costLimit = budget - inputBudget
    if !exchangesDisplayedStills { displayedStills.removeAll() }
  }

  func decodeReuseSnapshot() -> ImageDecodeReuseSnapshot {
    decodedInputs.snapshot()
  }

  private func registerCacheClientIfNeeded() async {
    guard !registeredCacheClient else { return }
    registeredCacheClient = true
    await governor.registerCacheClient(id: cacheClientID) { [weak self] update in
      await self?.applyResourceLimits(update)
    }
  }

  private func applyResourceLimits(_ update: ImageResourceUpdate) async {
    guard update.revision >= resourceRevision else { return }
    resourceRevision = update.revision
    let budget = max(0, update.limits.renderCacheBytes)
    let smaller = budget < cacheSnapshot().byteLimit
    // Repartition this allowance according to the actual visible page.
    allocateCacheBudget(budget)
    if smaller {
      // Ordinary contraction already evicted the least recently used entries.
      // Preserve the exact pixels that fit the smaller allowance. In-flight
      // results can only enter this same bounded cache, never its old budget.
      // Zero-budget pressure invalidates generations so a late decode cannot
      // repopulate the cache even if the budget recovers before it completes.
      if budget == 0 {
        generation &+= 1
        metadataCache.removeAll()
        cache.removeAll()
        decodedInputs.removeAll()
      }
      await clearDecoderCaches()
    }
  }

  private func clearDecoderCaches() async {
    for decoder in workers { await decoder.purgeCaches() }
    await largeImageDecoder.purgeCaches()
    await metadataDecoder.purgeCaches()
  }
}

/// Each scheduler slot owns a decoder. Synchronous codec calls never run on the UI actor.
private actor ImageDecoder {
  private let sourceCache = NSCache<NSString, ImageSourceBox>()
  private let decodedInputs: DecodedImageInputCache?
  private let preparesUneditedRAWInputs: Bool
  private let usesMetalRAWInputs: Bool
  private let releasesRenderContextsOnPurge: Bool
  private var existingRenderer: MetalImageRenderer?
  private var renderer: MetalImageRenderer {
    if let existingRenderer { return existingRenderer }
    let value = MetalImageRenderer(usesMetal: usesMetalRAWInputs)
    existingRenderer = value
    return value
  }
  private var context: CIContext { renderer.context }
  private var existingSoftwareContext: CIContext?
  private var softwareContext: CIContext {
    if let existingSoftwareContext { return existingSoftwareContext }
    let context = CIContext(options: [
      .useSoftwareRenderer: true,
      .cacheIntermediates: false,
      .highQualityDownsample: true,
      .name: "ImageViewer CPU Fallback",
    ])
    existingSoftwareContext = context
    return context
  }

  init(decodedInputs: DecodedImageInputCache? = nil, preparesUneditedRAWInputs: Bool = false,
    usesMetalRAWInputs: Bool = true, releasesRenderContextsOnPurge: Bool = true) {
    self.decodedInputs = decodedInputs
    self.preparesUneditedRAWInputs = preparesUneditedRAWInputs
    self.usesMetalRAWInputs = usesMetalRAWInputs
    self.releasesRenderContextsOnPurge = releasesRenderContextsOnPurge
    sourceCache.countLimit = 2
  }

  func metadata(for url: URL) throws -> ImageMetadata {
    try Task.checkCancellation()
    return try autoreleasepool { try readMetadata(for: url) }
  }

  private func readMetadata(for url: URL) throws -> ImageMetadata {
    if let source = imageSource(for: url) {
      let properties =
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
      return metadata(from: source, properties: properties)
    }

    let image = try decodeCustomOrAppKit(url: url)
    return ImageMetadata(
      pixelWidth: image.width,
      pixelHeight: image.height,
      frameCount: 1,
      bitDepth: image.bitsPerComponent,
      colorModel: image.colorSpace?.model.description,
      profileName: image.colorSpace?.name as String?,
      typeIdentifier: nil
    )
  }

  private func metadata(from source: CGImageSource, properties: [CFString: Any]) -> ImageMetadata {
    let exif = dictionary(properties[kCGImagePropertyExifDictionary])
    let tiff = dictionary(properties[kCGImagePropertyTIFFDictionary])
    let gps = dictionary(properties[kCGImagePropertyGPSDictionary])
    let capturedAt: String?
    if let originalDate = text(exif[kCGImagePropertyExifDateTimeOriginal]) {
      capturedAt = originalDate
    } else {
      capturedAt = text(tiff[kCGImagePropertyTIFFDateTime])
    }
    return ImageMetadata(
      pixelWidth: number(properties[kCGImagePropertyPixelWidth]),
      pixelHeight: number(properties[kCGImagePropertyPixelHeight]),
      frameCount: max(1, CGImageSourceGetCount(source)),
      bitDepth: optionalNumber(properties[kCGImagePropertyDepth]),
      colorModel: text(properties[kCGImagePropertyColorModel]),
      profileName: text(properties[kCGImagePropertyProfileName]),
      typeIdentifier: CGImageSourceGetType(source) as String?,
      orientation: optionalNumber(properties[kCGImagePropertyOrientation]),
      hasAlpha: optionalBool(properties[kCGImagePropertyHasAlpha]),
      dpiWidth: optionalDouble(properties[kCGImagePropertyDPIWidth]),
      dpiHeight: optionalDouble(properties[kCGImagePropertyDPIHeight]),
      cameraMake: text(tiff[kCGImagePropertyTIFFMake]),
      cameraModel: text(tiff[kCGImagePropertyTIFFModel]),
      lensModel: text(exif[kCGImagePropertyExifLensModel]),
      imageDescription: text(tiff[kCGImagePropertyTIFFImageDescription]),
      copyright: text(tiff[kCGImagePropertyTIFFCopyright]),
      software: text(tiff[kCGImagePropertyTIFFSoftware]),
      artist: text(tiff[kCGImagePropertyTIFFArtist]),
      capturedAt: capturedAt,
      exposureTime: optionalDouble(exif[kCGImagePropertyExifExposureTime]),
      aperture: optionalDouble(exif[kCGImagePropertyExifFNumber]),
      iso: isoValue(exif[kCGImagePropertyExifISOSpeedRatings]),
      focalLength: optionalDouble(exif[kCGImagePropertyExifFocalLength]),
      location: imageLocation(from: gps)
    )
  }

  typealias Output = (frame: RenderedFrame, metadata: ImageMetadata?)

  func renderFrame(
    file: ImageFileVersion,
    inputGeneration: UInt64,
    frameIndex: Int,
    maxPixelSize: Int?,
    adjustments: ImageAdjustments,
    prefersHDR: Bool,
    usesSpatialPreview: Bool,
    hdrFallback: ImageDecoder? = nil, dngPlan: VisibleDNGReadPlan = .init(),
    collectsMetadata: Bool
  ) async throws -> Output {
    try Task.checkCancellation()
    // Gain-map JPEG and high-bit HEIC/AVIF can require a full HDR workspace too.
    // Inspect before decoding and route them through the single large-image actor.
    let inspectedSource = hdrFallback == nil ? nil : imageSource(for: file)
    if let hdrFallback, let inspectedSource,
      shouldPreserveHDR(source: inspectedSource, url: file.url)
    {
      return try await hdrFallback.renderFrame(file: file, inputGeneration: inputGeneration,
        frameIndex: frameIndex,
        maxPixelSize: maxPixelSize, adjustments: adjustments, prefersHDR: prefersHDR,
        usesSpatialPreview: usesSpatialPreview, collectsMetadata: collectsMetadata)
    }
    let readStart = dngPlan.sequential ? ProcessInfo.processInfo.systemUptime : 0
    let bytes = dngPlan.sequential ? try VisibleDNGReadAhead.sequentialInput(file) : nil
    func decode() throws -> Output {
      try autoreleasepool {
        try decodeFrame(file: file, inputGeneration: inputGeneration,
          frameIndex: frameIndex, maxPixelSize: maxPixelSize,
          adjustments: adjustments, prefersHDR: prefersHDR, usesSpatialPreview: usesSpatialPreview,
          bytes: bytes, inspectedSDRSource: inspectedSource, cacheSource: !dngPlan.adviseCurrent,
          collectsMetadata: collectsMetadata)
      }
    }
    if dngPlan.adviseCurrent {
      VisibleDNGReadAhead.advise(file, paceCurrentRead: true)
      try Task.checkCancellation()
      return try decode()
    }
    guard let bytes, let takeHints = dngPlan.takeHints else { return try decode() }
    let limit = VisibleDNGReadAhead.nextHintBytes(readBytes: bytes.count,
      elapsed: ProcessInfo.processInfo.systemUptime - readStart)
    guard limit > 0 else { return try decode() }
    let hints = await takeHints(limit)
    try Task.checkCancellation()
    guard !hints.isEmpty else { return try decode() }
    // The current file is now entirely in memory. Some USB bridges block
    // inside F_RDADVISE. Overlap that bounded hint with sensor development
    // and join it before releasing the same scheduler slot.
    async let advice: Void = VisibleDNGReadAhead.advisePending(hints)
    let frame = try decode()
    await advice
    try Task.checkCancellation()
    return frame
  }

  private func decodeFrame(
    file: ImageFileVersion,
    inputGeneration: UInt64,
    frameIndex requestedFrameIndex: Int,
    maxPixelSize: Int?,
    adjustments: ImageAdjustments,
    prefersHDR: Bool,
    usesSpatialPreview: Bool, bytes: Data?, inspectedSDRSource: CGImageSource?, cacheSource: Bool,
    collectsMetadata: Bool
  ) throws -> Output {
    try Task.checkCancellation()
    let url = file.url
    // The routing check above already tested both gain-map formats for this
    // exact source. Only reuse a negative result on the same actor and call.
    let memorySource = bytes.flatMap {
      CGImageSourceCreateWithData($0 as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    }
    let source = inspectedSDRSource ?? memorySource ?? imageSource(for: file, cache: cacheSource)
    let frameCount = max(1, source.map(CGImageSourceGetCount) ?? 1)
    let frameIndex = min(max(0, requestedFrameIndex), frameCount - 1)
    let pixelBucket = maxPixelSize ?? 0
    let isCameraRAW = ImageFormatRegistry.cameraRAWExtensions.contains(url.pathExtension.lowercased())
    let wantsPrimaryRAWPrecision = prefersHDR && isCameraRAW && frameIndex == 0
    // A sensor RAW needs its high-precision source even without an Apple/ISO
    // gain map. Samsung DNGs can otherwise take the SDR ImageIO thumbnail path
    // and return eight-bit first pixels even for an explicit HDR-quality frame.
    let preservesHDRSource: Bool
    if wantsPrimaryRAWPrecision { preservesHDRSource = true }
    else if inspectedSDRSource != nil { preservesHDRSource = false }
    else if let source { preservesHDRSource = shouldPreserveHDR(source: source, url: url) }
    else { preservesHDRSource = true }
    var sourcePixelSize: CGSize?
    var header: ImageMetadata?
    if let source,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, frameIndex, nil) as? [CFString: Any]
    {
      if collectsMetadata && frameIndex == 0 {
        header = metadata(from: source, properties: properties)
      }
      let width = number(properties[kCGImagePropertyPixelWidth])
      let height = number(properties[kCGImagePropertyPixelHeight])
      if width > 0, height > 0 {
        let swapsAxes = (5...8).contains(number(properties[kCGImagePropertyOrientation]))
        sourcePixelSize = CGSize(width: swapsAxes ? height : width, height: swapsAxes ? width : height)
      }
    }
    let decodePixels = cropDecodePixelSize(
      requestedPixels: maxPixelSize, sourceSize: sourcePixelSize, adjustments: adjustments)

    try Task.checkCancellation()
    let input: CIImage
    var isDirectRAW = false
    var directlyDecodedBitmap: CGImage?
    var shouldDecodeWithImageIO = frameCount > 1 && !wantsPrimaryRAWPrecision
    if !shouldDecodeWithImageIO, pixelBucket > 0, source != nil {
      shouldDecodeWithImageIO = !preservesHDRSource
    }
    let options: [CIImageOption: Any] = [
      .applyOrientationProperty: true, .expandToHDR: prefersHDR, .cacheImmediately: false,
    ]
    if let source,
      shouldDecodeWithImageIO,
      let frameImage = reusableImageIOFrame(
        source: source,
        file: file,
        inputGeneration: inputGeneration,
        frameIndex: frameIndex,
        maxPixelSize: decodePixels
      )
    {
      // 화면 크기가 정해진 SDR 이미지는 Image I/O 단계에서 먼저 축소합니다.
      // 수천만 화소 JPEG/RAW를 온전히 디코딩한 뒤 줄이는 비용을 피하는 핵심 경로입니다.
      input = CIImage(cgImage: frameImage)
      if !preservesHDRSource { directlyDecodedBitmap = frameImage }
    } else if frameCount == 1 || wantsPrimaryRAWPrecision,
      let directImage = bytes.flatMap({ CIImage(data: $0, options: options) })
        ?? CIImage(contentsOf: url, options: options)
    {
      input = directImage
      isDirectRAW = ImageFormatRegistry.cameraRAWExtensions.contains(url.pathExtension.lowercased())
    } else {
      let bitmap = try decodeCustomOrAppKit(url: url)
      directlyDecodedBitmap = bitmap
      input = CIImage(cgImage: bitmap)
    }

    if sourcePixelSize == nil { sourcePixelSize = input.extent.size }
    if adjustments.normalizedQuarterTurns.isMultiple(of: 2) == false, let size = sourcePixelSize {
      sourcePixelSize = CGSize(width: size.height, height: size.width)
    }
    if let crop = adjustments.effectiveCrop, let size = sourcePixelSize {
      sourcePixelSize = crop.pixelRect(in: size).size
    }

    // A decoded SDR bitmap already carries its ICC profile. Core Animation performs
    // display color management; an identity edit needs no extra GPU/P3/half-float copy.
    if let bitmap = directlyDecodedBitmap,
      !wantsPrimaryRAWPrecision,
      adjustments.isIdentity,
      pixelBucket == 0 || max(bitmap.width, bitmap.height) <= pixelBucket
    {
      try Task.checkCancellation()
      return (RenderedFrame(
        image: bitmap,
        frameIndex: frameIndex,
        frameCount: frameCount,
        duration: source.flatMap {
          animationDuration(source: $0, frameIndex: frameIndex, frameCount: frameCount)
        },
        sourcePixelSize: sourcePixelSize
      ), header)
    }

    try Task.checkCancellation()
    // 원본 좌표에서 회전·자르기를 먼저 적용해야 작은 선택 영역도 화면 크기를 채웁니다.
    var image = applyingGeometry(adjustments, to: input)
    image = downsample(image, maxPixelSize: maxPixelSize)
    // A raster boundary can slightly change Core Image's edge-aware filter
    // fusion. Keep settled noise/sharpness/texture/clarity on the original graph;
    // only interactive samples may reuse that working plane. Their cache keys
    // are distinct, so a sample can never stand in for precise output.
    // Browsing an unedited RAW needs only its final display image. Preparing a
    // Float32 editing plane here adds a render/materialization and competes with
    // other visible files for the same budget. Build it on the first adjustment;
    // later edits still share the exact high-precision input as before.
    if isDirectRAW, !adjustments.isIdentity || preparesUneditedRAWInputs, let maxPixelSize,
      !adjustments.usesSpatialFiltering || usesSpatialPreview
    {
      image = try reusableRAWWorkingImage(image, file: file, frameIndex: frameIndex,
        maxPixelSize: maxPixelSize, adjustments: adjustments, prefersHDR: prefersHDR,
        inputGeneration: inputGeneration)
    }
    image = applying(adjustments, to: image)

    let extent = image.extent.integral
    guard !extent.isEmpty, extent.width.isFinite, extent.height.isFinite else {
      throw ImagePipelineError.decodingFailed(url)
    }

    let outputColorSpace =
      prefersHDR
      ? CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
      : CGColorSpace(name: CGColorSpace.displayP3)!
    let outputFormat: CIFormat = prefersHDR ? .RGBAh : .RGBA8

    try Task.checkCancellation()
    let colorManagedImage = context.createCGImage(
      image,
      from: extent,
      format: outputFormat,
      colorSpace: outputColorSpace
    )
    // 일부 매우 작은 이미지나 비표준 비트맵은 강제 출력 색공간 변환을
    // 거부할 수 있습니다. 그 경우 Core Image가 고른 원본 호환 형식으로 재시도합니다.
    let compatibleImage =
      colorManagedImage
      ?? context.createCGImage(image, from: extent)
      ?? softwareContext.createCGImage(
        image,
        from: extent,
        format: .RGBA8,
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
      )
      ?? softwareContext.createCGImage(image, from: extent)
    guard let rendered = compatibleImage else {
      throw ImagePipelineError.renderingFailed(url)
    }

    let duration: TimeInterval?
    if let source {
      duration = animationDuration(
        source: source, frameIndex: frameIndex, frameCount: frameCount)
    } else {
      duration = nil
    }
    let frame = RenderedFrame(
      image: rendered,
      frameIndex: frameIndex,
      frameCount: frameCount,
      duration: duration,
      sourcePixelSize: sourcePixelSize
    )
    try Task.checkCancellation()
    return (frame, header)
  }

  func purgeCaches() {
    sourceCache.removeAllObjects()
    existingRenderer?.context.clearCaches()
    existingSoftwareContext?.clearCaches()
    // clearCaches() can leave a context's large Metal workspaces allocated.
    // Pixel caches have already been trimmed or invalidated; release the idle
    // contexts too. Retained immutable frames remain valid independently.
    // Contexts are rebuilt lazily by the next actual render.
    if releasesRenderContextsOnPurge {
      existingRenderer = nil
      existingSoftwareContext = nil
    }
  }

  private func imageSource(for url: URL) -> CGImageSource? {
    imageSource(for: ImageFileVersion(url: url))
  }

  private func imageSource(for file: ImageFileVersion, cache: Bool = true) -> CGImageSource? {
    let key = file.encoded
    if let cached = sourceCache.object(forKey: key) {
      return cached.source
    }

    guard
      let source = CGImageSourceCreateWithURL(
        file.url as CFURL,
        [
          kCGImageSourceShouldCache: false
        ] as CFDictionary)
    else {
      return nil
    }

    if cache { sourceCache.setObject(ImageSourceBox(source), forKey: key) }
    return source
  }

  private func makeImageIOFrame(
    source: CGImageSource,
    frameIndex: Int,
    maxPixelSize: Int?
  ) -> CGImage? {
    var options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceShouldAllowFloat: true,
    ]
    if let maxPixelSize {
      let properties =
        CGImageSourceCopyPropertiesAtIndex(source, frameIndex, nil) as? [CFString: Any]
      let sourceMaximumDimension = max(
        number(properties?[kCGImagePropertyPixelWidth]),
        number(properties?[kCGImagePropertyPixelHeight])
      )
      // Image I/O는 원본보다 큰 썸네일 상한을 오류로 기록합니다. 작은 이미지에는
      // 원본 치수를 상한으로 써 불필요한 업스케일과 로그 잡음을 함께 피합니다.
      options[kCGImageSourceThumbnailMaxPixelSize] =
        sourceMaximumDimension > 0 ? min(maxPixelSize, sourceMaximumDimension) : maxPixelSize
    }
    return CGImageSourceCreateThumbnailAtIndex(source, frameIndex, options as CFDictionary)
  }

  private func reusableImageIOFrame(
    source: CGImageSource, file: ImageFileVersion, inputGeneration: UInt64,
    frameIndex: Int, maxPixelSize: Int?
  ) -> CGImage? {
    // Exports/original-size reads and HDR/gain-map CIImage paths remain untouched.
    // Keep ImageIO's exact decoded precision and ICC profile, without rendering
    // through an intermediate SDR color space or retaining full RAW sensor data.
    let ext = file.url.pathExtension.lowercased()
    guard let decodedInputs, let maxPixelSize,
      ImageFormatRegistry.cameraRAWExtensions.contains(ext) || ["tif", "tiff"].contains(ext)
    else {
      return makeImageIOFrame(source: source, frameIndex: frameIndex, maxPixelSize: maxPixelSize)
    }
    let key = DecodedImageInputKey(file: file, frameIndex: frameIndex,
      pixelSize: maxPixelSize)
    if let image = decodedInputs.lookup(key, generation: inputGeneration) { return image }
    guard let image = makeImageIOFrame(source: source, frameIndex: frameIndex,
      maxPixelSize: maxPixelSize) else { return nil }
    decodedInputs.insert(image, for: key, generation: inputGeneration)
    return image
  }

  private func reusableRAWWorkingImage(
    _ image: CIImage, file: ImageFileVersion, frameIndex: Int, maxPixelSize: Int,
    adjustments: ImageAdjustments, prefersHDR: Bool, inputGeneration: UInt64
  ) throws -> CIImage {
    guard let decodedInputs else { return image }
    let originalExtent = image.extent
    let extent = originalExtent.integral
    let storageBytes = extent.width * extent.height * 16
    guard !extent.isEmpty, extent.minX.isFinite, extent.minY.isFinite,
      extent.width.isFinite, extent.height.isFinite, storageBytes.isFinite,
      storageBytes > 0, storageBytes < CGFloat(Int.max),
      decodedInputs.canRetain(cost: Int(storageBytes),
        generation: inputGeneration)
    else { return image }
    let key = DecodedImageInputKey(file: file, frameIndex: frameIndex,
      pixelSize: maxPixelSize, geometry: DecodedImageGeometry(adjustments), prefersHDR: prefersHDR)
    let working: CIImage
    if let reused = decodedInputs.lookupWorkingImage(key, generation: inputGeneration) {
      working = reused
    } else {
      // Retain the established Float32 raster boundary: it preserves crop phase,
      // alpha, negative values and HDR precision, including edge-aware previews.
      guard let rendered = context.createCGImage(image, from: extent, format: .RGBAf,
        colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)
      else { return image }
      if usesMetalRAWInputs {
        do {
          if let prepared = try renderer.workingImage(rendered, canRetain: {
            decodedInputs.canRetain(cost: $0, generation: inputGeneration)
          }) {
            decodedInputs.insert(prepared, for: key, generation: inputGeneration)
            return prepared.image.transformed(
              by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
              .cropped(to: originalExtent)
          }
        } catch is CancellationError { throw CancellationError() }
        catch { /* Keep the previous Float32 CGImage path if Metal rejects this input. */ }
      }
      working = CIImage(cgImage: rendered)
      decodedInputs.insert(rendered, for: key, generation: inputGeneration)
    }
    return working.transformed(
      by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
      // Restore fractional bounds too: edge-aware filters must clamp to exactly
      // the same crop/downsample extent as the uncached pipeline.
      .cropped(to: originalExtent)
  }

  private func shouldPreserveHDR(source: CGImageSource, url: URL) -> Bool {
    let extensionName = url.pathExtension.lowercased()
    if extensionName == "hdr" || extensionName == "exr" {
      return true
    }

    if CGImageSourceCopyAuxiliaryDataInfoAtIndex(
      source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
    {
      return true
    }

    if #available(macOS 15.0, *),
      CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
    {
      return true
    }

    let wideDynamicRangeContainers: Set<String> = ["avif", "heic", "heif", "hif", "jxl"]
    guard wideDynamicRangeContainers.contains(extensionName),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else {
      return false
    }
    return number(properties[kCGImagePropertyDepth]) > 8
  }

  private func decodeCustomOrAppKit(url: URL) throws -> CGImage {
    switch url.pathExtension.lowercased() {
    case "qoi":
      return try QOIDecoder.decode(url: url)
    case "pcx":
      return try PCXDecoder.decode(url: url)
    default:
      // NSImage는 SVG/PDF 계열처럼 Image I/O가 직접 노출하지 않는 벡터 표현을
      // AppKit 플러그인으로 읽을 수 있어 마지막 폴백으로 사용합니다.
      guard let image = NSImage(contentsOf: url) else {
        throw ImagePipelineError.unsupported(url)
      }
      var proposedRect = CGRect(origin: .zero, size: image.size)
      guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
      else {
        throw ImagePipelineError.decodingFailed(url)
      }
      return cgImage
    }
  }

  private func downsample(_ image: CIImage, maxPixelSize: Int?) -> CIImage {
    guard let maxPixelSize, maxPixelSize > 0 else { return image }
    let maximumDimension = max(image.extent.width, image.extent.height)
    guard maximumDimension > CGFloat(maxPixelSize) else { return image }

    let scale = CGFloat(maxPixelSize) / maximumDimension
    return image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
  }

  private func cropDecodePixelSize(
    requestedPixels: Int?, sourceSize: CGSize?, adjustments: ImageAdjustments
  ) -> Int? {
    guard let requestedPixels, let crop = adjustments.effectiveCrop else { return requestedPixels }
    let retainedFraction: Double
    if var size = sourceSize, size.width > 0, size.height > 0 {
      if !adjustments.normalizedQuarterTurns.isMultiple(of: 2) {
        size = CGSize(width: size.height, height: size.width)
      }
      let retained = crop.pixelRect(in: size).size
      retainedFraction = max(retained.width, retained.height) / max(size.width, size.height)
    } else {
      retainedFraction = max(crop.width, crop.height)
    }
    // A small crop must not force every thumbnail through an unbounded full decode.
    // Keep the existing 8K ceiling and allow at most four times the requested edge.
    let multiplier = min(4, max(1, 1 / max(retainedFraction, 0.000_001)))
    return min(8_192, max(requestedPixels, Int(ceil(Double(requestedPixels) * multiplier))))
  }

  private func applyingGeometry(_ adjustments: ImageAdjustments, to input: CIImage) -> CIImage {
    var image = input
    switch adjustments.normalizedQuarterTurns {
    case 1: image = image.oriented(.right)
    case 2: image = image.oriented(.down)
    case 3: image = image.oriented(.left)
    default: break
    }
    if adjustments.isFlippedHorizontally || adjustments.isFlippedVertically {
      let extent = image.extent
      image = image.transformed(by: CGAffineTransform(
        a: adjustments.isFlippedHorizontally ? -1 : 1, b: 0, c: 0,
        d: adjustments.isFlippedVertically ? -1 : 1,
        tx: adjustments.isFlippedHorizontally ? extent.minX + extent.maxX : 0,
        ty: adjustments.isFlippedVertically ? extent.minY + extent.maxY : 0))
    }
    if let crop = adjustments.effectiveCrop {
      image = image.cropped(to: crop.coreImageRect(in: image.extent))
    }
    let extent = image.extent
    if extent.origin != .zero {
      image = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }
    return image
  }

  private func applying(_ adjustments: ImageAdjustments, to input: CIImage) -> CIImage {
    guard !adjustments.isIdentity else { return input }
    var image = input

    let noise = adjustmentValue(adjustments.noiseReduction, range: 0...1)
    if noise > 0 {
      let extent = image.extent
      let filter = CIFilter.noiseReduction()
      filter.inputImage = image.clampedToExtent()
      filter.noiseLevel = Float(noise * 0.1)
      filter.sharpness = 0
      if let output = filter.outputImage { image = output.cropped(to: extent) }
    }

    let exposure = adjustmentValue(adjustments.exposure, range: -4...4)
    if exposure != 0 {
      let filter = CIFilter.exposureAdjust()
      filter.inputImage = image
      filter.ev = Float(exposure)
      if let output = filter.outputImage { image = output }
    }

    let temperature = adjustmentValue(adjustments.temperature, range: -100...100)
    if temperature != 0 {
      let filter = CIFilter.temperatureAndTint()
      filter.inputImage = image
      filter.neutral = CIVector(x: 6_500, y: 0)
      // Lower target white-point temperatures add warmth; this is a relative control,
      // not a claim to recover the camera's original Kelvin white-balance setting.
      filter.targetNeutral = CIVector(x: 6_500 - temperature * 30, y: 0)
      if let output = filter.outputImage { image = output }
    }

    let hue = adjustmentValue(adjustments.hue, range: -180...180)
    if hue != 0 {
      let filter = CIFilter.hueAdjust()
      filter.inputImage = image
      filter.angle = Float(hue * .pi / 180)
      if let output = filter.outputImage { image = output }
    }

    let vibrance = adjustmentValue(adjustments.vibrance, range: -1...1)
    if vibrance != 0 {
      let filter = CIFilter.vibrance()
      filter.inputImage = image
      filter.amount = Float(vibrance)
      if let output = filter.outputImage { image = output }
    }

    if adjustments.brightness != 0 || adjustments.contrast != 1 || adjustments.saturation != 1 {
      let controls = CIFilter.colorControls()
      controls.inputImage = image
      controls.brightness = Float(adjustmentValue(adjustments.brightness, range: -1...1))
      controls.contrast = Float(adjustmentValue(adjustments.contrast, range: 0.25...2, fallback: 1))
      controls.saturation = Float(adjustmentValue(adjustments.saturation, range: 0...2, fallback: 1))
      if let output = controls.outputImage { image = output }
    }

    if adjustments.highlights != 0 || adjustments.shadows != 0 {
      let highlights = CIFilter.highlightShadowAdjust()
      highlights.inputImage = image
      highlights.highlightAmount = Float(1 + adjustmentValue(adjustments.highlights, range: -1...1))
      highlights.shadowAmount = Float(adjustmentValue(adjustments.shadows, range: -1...1))
      if let output = highlights.outputImage { image = output }
    }

    image = AdvancedImageProcessor.apply(adjustments, to: image)

    if adjustments.isInverted {
      let invert = CIFilter.colorInvert()
      invert.inputImage = image
      if let output = invert.outputImage { image = output }
    }

    let sharpness = adjustmentValue(adjustments.sharpness, range: 0...2)
    if sharpness > 0 {
      let extent = image.extent
      let filter = CIFilter.sharpenLuminance()
      filter.inputImage = image.clampedToExtent()
      filter.sharpness = Float(sharpness)
      if let output = filter.outputImage { image = output.cropped(to: extent) }
    }

    return image
  }

  private func adjustmentValue(_ value: Double, range: ClosedRange<Double>, fallback: Double = 0) -> Double {
    value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
  }

  private func animationDuration(
    source: CGImageSource,
    frameIndex: Int,
    frameCount: Int
  ) -> TimeInterval? {
    guard frameCount > 1,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, frameIndex, nil)
        as? [AnyHashable: Any]
    else {
      return nil
    }

    let unclamped = findDelay(in: properties, keyContains: "UnclampedDelayTime")
    let regular = findDelay(in: properties, keyContains: "DelayTime")
    let value = unclamped ?? regular ?? 0.1
    return max(0.02, value)
  }

  private func findDelay(in value: Any, keyContains needle: String) -> TimeInterval? {
    guard let dictionary = value as? [AnyHashable: Any] else { return nil }

    for (key, nestedValue) in dictionary {
      let keyName = String(describing: key)
      if keyName.localizedCaseInsensitiveContains(needle),
        let number = nestedValue as? NSNumber
      {
        return number.doubleValue
      }
    }

    for nestedValue in dictionary.values {
      if let found = findDelay(in: nestedValue, keyContains: needle) {
        return found
      }
    }
    return nil
  }

  private func number(_ value: Any?) -> Int {
    (value as? NSNumber)?.intValue ?? 0
  }

  private func optionalNumber(_ value: Any?) -> Int? {
    (value as? NSNumber)?.intValue
  }

  private func optionalDouble(_ value: Any?) -> Double? {
    (value as? NSNumber)?.doubleValue
  }

  private func optionalBool(_ value: Any?) -> Bool? {
    (value as? NSNumber)?.boolValue
  }

  private func text(_ value: Any?) -> String? {
    guard let value = value as? String else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private func dictionary(_ value: Any?) -> [CFString: Any] {
    value as? [CFString: Any] ?? [:]
  }

  private func isoValue(_ value: Any?) -> Int? {
    if let number = value as? NSNumber {
      return number.intValue
    }
    if let values = value as? [NSNumber] {
      return values.first?.intValue
    }
    if let values = value as? [Any], let first = values.first {
      return optionalNumber(first)
    }
    return nil
  }

  private func imageLocation(from gps: [CFString: Any]) -> ImageLocation? {
    guard var latitude = optionalDouble(gps[kCGImagePropertyGPSLatitude]),
      var longitude = optionalDouble(gps[kCGImagePropertyGPSLongitude])
    else {
      return nil
    }

    switch text(gps[kCGImagePropertyGPSLatitudeRef])?.uppercased() {
    case "S": latitude = -abs(latitude)
    case "N": latitude = abs(latitude)
    default: break
    }
    switch text(gps[kCGImagePropertyGPSLongitudeRef])?.uppercased() {
    case "W": longitude = -abs(longitude)
    case "E": longitude = abs(longitude)
    default: break
    }

    guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
      return nil
    }

    var altitude = optionalDouble(gps[kCGImagePropertyGPSAltitude])
    if optionalNumber(gps[kCGImagePropertyGPSAltitudeRef]) == 1, let value = altitude {
      altitude = -abs(value)
    }

    return ImageLocation(
      latitude: latitude,
      longitude: longitude,
      altitude: altitude,
      direction: optionalDouble(gps[kCGImagePropertyGPSImgDirection])
    )
  }
}

extension CGColorSpaceModel {
  fileprivate var description: String {
    switch self {
    case .unknown: "Unknown"
    case .monochrome: "Monochrome"
    case .rgb: "RGB"
    case .cmyk: "CMYK"
    case .lab: "Lab"
    case .deviceN: "Device N"
    case .indexed: "Indexed"
    case .pattern: "Pattern"
    case .XYZ: "XYZ"
    @unknown default: "Unknown"
    }
  }
}
