import Combine
import Foundation

enum ViewerFrameLoadingPolicy: Hashable, Sendable {
  case quality
  case responsive

  /// A partial last page and a focused tile use their actual visible count,
  /// never the folder's size or the configured maximum number of slots.
  static func forVisibleItemCount(_ count: Int) -> Self {
    count > 4 ? .responsive : .quality
  }
}

struct ViewerFrameRequest: Hashable, Sendable {
  let asset: ImageAsset
  let maxPixelSize: Int
  let adjustments: ImageAdjustments
  let prefersHDR: Bool
  var loadingPolicy: ViewerFrameLoadingPolicy = .quality
  var awaitsPreviewGeometry = false
  var isMultiImagePage = false

  func hasSameContent(as other: Self) -> Bool {
    asset.url == other.asset.url && asset.byteCount == other.asset.byteCount
      && asset.modificationDate == other.asset.modificationDate
      && asset.archiveOrigin == other.asset.archiveOrigin
      && adjustments == other.adjustments && prefersHDR == other.prefersHDR
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.hasSameContent(as: rhs) && lhs.maxPixelSize == rhs.maxPixelSize
      && lhs.loadingPolicy == rhs.loadingPolicy
      && lhs.awaitsPreviewGeometry == rhs.awaitsPreviewGeometry
      && lhs.isMultiImagePage == rhs.isMultiImagePage
  }

  func hash(into hasher: inout Hasher) {
    hasher.combine(asset.url)
    hasher.combine(asset.byteCount)
    hasher.combine(asset.modificationDate)
    hasher.combine(asset.archiveOrigin)
    hasher.combine(adjustments)
    hasher.combine(prefersHDR)
    hasher.combine(maxPixelSize)
    hasher.combine(loadingPolicy)
    hasher.combine(awaitsPreviewGeometry)
    hasher.combine(isMultiImagePage)
  }
}

/// A tile keeps one preview in flight and replaces only the pending destination.
/// Cancelling every preview on key repeat can otherwise prevent *any* image from
/// completing. Completed samples remain visible, with their own filename, until
/// the next sample arrives. Full resolution and animation wait for a quiet input.
@MainActor
final class ViewerFrameLoader: ObservableObject {
  /// Explicit in-process release diagnostics only; normal app runs leave this nil.
  static var diagnosticPresentationObserver: ((ViewerFrameRequest, RenderedFrame, Bool) -> Void)?
  struct Presentation {
    let request: ViewerFrameRequest
    let frame: RenderedFrame
    fileprivate let revision: UInt64
    fileprivate let refinedPixelSize: Int?
  }

  typealias Preview = @Sendable (ViewerFrameRequest) async throws -> RenderedFrame
  typealias CachedFrame = @Sendable (ViewerFrameRequest) async -> RenderedFrame?
  typealias Render = @Sendable (ViewerFrameRequest, Int) async throws -> RenderedFrame
  typealias FailureReason = @Sendable (Error, URL) async -> String?
  typealias SettleWait = @Sendable (Duration) async throws -> Void

  private struct Work {
    let request: ViewerFrameRequest
    let revision: UInt64
    let preview: Preview
    let render: Render
    let onReady: (ImageAsset) -> Void
  }

  @Published private(set) var presentation: Presentation?
  @Published private(set) var errorMessage: String?
  // Keep the last fitted aspect ratio per tile, never its bitmap. On a
  // reverse turn this avoids probing a larger viewport-sized cache bucket
  // and evicting the real fitted frame while waiting for a preview.
  private var priorFit: (request: ViewerFrameRequest, size: CGSize)?

  func priorFittedSize(for asset: ImageAsset, prefersHDR: Bool) -> CGSize? {
    guard let priorFit, asset.byteCount != nil, asset.modificationDate != nil,
      priorFit.request.asset.url == asset.url,
      priorFit.request.asset.byteCount == asset.byteCount,
      priorFit.request.asset.modificationDate == asset.modificationDate,
      priorFit.request.asset.archiveOrigin == asset.archiveOrigin,
      priorFit.request.prefersHDR == prefersHDR else { return nil }
    return priorFit.size
  }

  private var target: Work?
  private var revision: UInt64 = 0
  private var lifetime: UInt64 = 0
  private var previewTask: Task<Void, Never>?
  private var cachedPreviewTask: Task<Void, Never>?
  private var renderTask: Task<Void, Never>?
  private var isCheckingCachedRender = false
  private let settleDelay: Duration
  private let rawNavigationSettleDelay: Duration
  private let editingSettleDelay: Duration
  private let multiImageSettleDelay: Duration
  private let waitForSettling: SettleWait
  private let failureReason: FailureReason
  private let now: () -> TimeInterval
  private let adaptsRAWNavigation: Bool
  private var contentStartedAt: TimeInterval?
  private let adaptsDenseNavigation: Bool
  private var denseQuietDelay: Duration = .zero
  private var rawContentQuietDelay: Duration = .zero

  init(
    settleDelay: Duration? = nil,
    rawNavigationSettleDelay: Duration? = nil,
    editingSettleDelay: Duration? = nil,
    multiImageSettleDelay: Duration? = nil,
    now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    waitForSettling: @escaping SettleWait = { try await Task.sleep(for: $0) },
    failureReason: @escaping FailureReason = { error, url in
      await MediaLoadFailure.message(for: error, url: url)
    }
  ) {
    self.settleDelay = settleDelay ?? .milliseconds(120)
    // Explicit delays also govern RAW/edits unless separately overridden, preserving
    // deterministic zero-delay callers and tests of the original loading contract.
    self.rawNavigationSettleDelay = rawNavigationSettleDelay ?? settleDelay ?? .milliseconds(280)
    self.editingSettleDelay = editingSettleDelay ?? settleDelay ?? .milliseconds(280)
    self.multiImageSettleDelay = multiImageSettleDelay ?? settleDelay ?? .milliseconds(450)
    self.waitForSettling = waitForSettling
    self.failureReason = failureReason
    self.now = now
    self.adaptsDenseNavigation = settleDelay == nil && multiImageSettleDelay == nil
    self.adaptsRAWNavigation = settleDelay == nil && rawNavigationSettleDelay == nil
  }

  deinit {
    previewTask?.cancel()
    cachedPreviewTask?.cancel()
    renderTask?.cancel()
  }

  func load(
    _ request: ViewerFrameRequest, cachedRender: CachedFrame? = nil,
    cachedPreview: CachedFrame? = nil,
    preview: @escaping Preview, render: @escaping Render,
    onReady: @escaping (ImageAsset) -> Void = { _ in }
  ) {
    guard target?.request != request else { return }
    let isRAW = ImageFormatRegistry.cameraRAWExtensions.contains(request.asset.fileExtension)
    let isNavigatingRAW = target.map { $0.request.asset.id != request.asset.id } == true && isRAW
    let isEditing = target.map {
      $0.request.asset.id == request.asset.id && $0.request.adjustments != request.adjustments
    } == true
    // A first RAW preview also supplies fitted geometry. Give it the same bounded
    // head start as navigation, avoiding an oversized decode that cannot stop
    // halfway when that preview replaces the conservative viewport request.
    let previousWasSettled = presentation?.revision == target?.revision
      && presentation?.refinedPixelSize != nil
    if target?.request.hasSameContent(as: request) != true {
      let started = isRAW || request.loadingPolicy == .responsive ? now() : nil
      // Only shorten a deliberate turn from a finished, stationary page.
      // Keep the full guard on entry, edits, key repeat and partial results.
      let deliberateTurn = adaptsDenseNavigation && previousWasSettled
        && target?.request.loadingPolicy == .responsive && request.loadingPolicy == .responsive
        && target?.request.asset.id != request.asset.id && request.adjustments.isIdentity
        && (started ?? 0) - (contentStartedAt ?? .infinity) >= 0.75
      // Once the fitted size is known, a settled page turn can start the
      // serial RAW work with the normal still-image delay. Never accelerate
      // an unfitted RAW, repeated keys or an in-progress edit.
      denseQuietDelay = deliberateTurn ? (isRAW ? settleDelay : .milliseconds(210)) : multiImageSettleDelay
      // A second turn while a small multi-photo page is still developing
      // can otherwise strand the serial decoder on an obsolete RAW. Keep
      // single images, edits and deliberate turns on the quality timing.
      let repeatedMultiRAW = adaptsRAWNavigation && isNavigatingRAW && !previousWasSettled
        && request.isMultiImagePage && request.loadingPolicy == .quality
        && target?.request.isMultiImagePage == true && target?.request.loadingPolicy == .quality
        && request.adjustments.isIdentity && target?.request.adjustments.isIdentity == true
        && (started ?? 0) - (contentStartedAt ?? -.infinity) < 0.5
      contentStartedAt = started
      // Reading a settled photo and then moving once needs only the normal quiet
      // window. Repeated navigation while detail is pending retains the longer
      // RAW guard, protecting noninterruptible sensor development from key repeat.
      rawContentQuietDelay = isEditing ? editingSettleDelay
        : repeatedMultiRAW ? multiImageSettleDelay
        : isNavigatingRAW && !(adaptsRAWNavigation && previousWasSettled)
          ? rawNavigationSettleDelay : settleDelay
    }
    if target?.request.loadingPolicy != request.loadingPolicy { denseQuietDelay = multiImageSettleDelay }
    let denseDelay = isRAW && request.awaitsPreviewGeometry ? multiImageSettleDelay : denseQuietDelay
    var refinementDelay = request.loadingPolicy == .responsive ? denseDelay
      : isEditing ? editingSettleDelay
      : request.awaitsPreviewGeometry ? max(rawNavigationSettleDelay, rawContentQuietDelay)
      : isNavigatingRAW ? rawContentQuietDelay : settleDelay
    if isRAW || request.loadingPolicy == .responsive, request.adjustments.isIdentity,
      let previous = target?.request, previous.hasSameContent(as: request),
      previous.loadingPolicy == request.loadingPolicy, previous.awaitsPreviewGeometry, !request.awaitsPreviewGeometry,
      presentation?.request.hasSameContent(as: request) == true,
      presentation?.refinedPixelSize == nil, let started = contentStartedAt
    {
      // The preview supplied geometry, not new user input. Do not start a fresh
      // quiet window after that source work. Slow/failed previews still have the
      // original bounded fallback above. A dense page keeps its full quiet
      // window counted from navigation, not from each tile's preview arrival.
      let quiet = request.loadingPolicy == .responsive ? denseQuietDelay : rawContentQuietDelay
      refinementDelay = max(.zero, quiet - .seconds(max(0, now() - started)))
    }
    revision &+= 1
    let work = Work(request: request, revision: revision, preview: preview,
      render: render, onReady: onReady)
    target = work
    if errorMessage != nil { errorMessage = nil }
    renderTask?.cancel()
    isCheckingCachedRender = false
    cachedPreviewTask?.cancel()
    cachedPreviewTask = nil
    if let presentation, let pixels = presentation.refinedPixelSize,
      canReuse(presentation, for: request)
    {
      // A small viewport/zoom reduction can use the pixels already on screen.
      // Keep the original refinement size across repeated reductions, and only
      // retain up to 25% extra edge length so a large shrink still releases memory.
      present(presentation.frame, for: work, refinedPixelSize: pixels)
      return
    }
    let session = lifetime
    // A fitted size for the same photo already has its preview. Reapplying
    // the same RAM bitmap would invalidate the tile twice and can replace a
    // larger on-screen frame with a smaller one during resize.
    if let cachedPreview, presentation?.request.hasSameContent(as: request) != true {
      // The one coalesced source preview may still be decoding the previous
      // photo. A current RAM hit must not wait for that noninterruptible work.
      // This lane only borrows an existing bitmap, never admits another decode.
      cachedPreviewTask = Task { [weak self] in
        defer {
          if self?.lifetime == session, self?.target?.revision == work.revision {
            self?.cachedPreviewTask = nil
          }
        }
        guard let frame = await cachedPreview(request), !Task.isCancelled,
          self?.lifetime == session, self?.target?.revision == work.revision else { return }
        // The normal revision gate also keeps a cache reply from replacing a
        // full-quality result or another preview already accepted for this load.
        _ = self?.acceptPreview(frame, for: work, lifetime: session)
      }
    }
    if let cachedRender {
      // A fitted frame can skip settling entirely. Leave the RAM preview lane
      // available, but only start source work if the fitted frame is missing.
      isCheckingCachedRender = true
      renderTask = Task { [weak self] in
        let frame = await cachedRender(request)
        guard !Task.isCancelled, let self, self.lifetime == session,
          self.target?.revision == work.revision else { return }
        self.isCheckingCachedRender = false
        if let frame {
          self.present(frame, for: work, refinedPixelSize: request.maxPixelSize)
        } else {
          self.startDecoding(work, lifetime: session, refinementDelay: refinementDelay)
        }
      }
    } else {
      startDecoding(work, lifetime: session, refinementDelay: refinementDelay)
    }
  }

  private func startDecoding(_ work: Work, lifetime session: UInt64, refinementDelay: Duration) {
    if previewTask == nil {
      previewTask = Task { [weak self] in
        defer { if self?.lifetime == session { self?.previewTask = nil } }
        // Keep ownership weak across decoding. Calling an async instance method
        // here would retain the tile's loader for the entire suspended operation.
        while !Task.isCancelled, let work = self?.previewWork(lifetime: session) {
          // Resizing/zooming keeps the detailed bitmap until refinement.
          if self?.presentation?.request.hasSameContent(as: work.request) != true {
            do {
              let frame = try await work.preview(work.request)
              try Task.checkCancellation()
              guard self?.acceptPreview(frame, for: work, lifetime: session) == true else { return }
            } catch {
              guard !Task.isCancelled, self?.lifetime == session else { return }
              // Unsupported previews still get the precise decoder after settling.
            }
          }
          if self?.target?.revision == work.revision { return }
          // Intermediate key repeats never become an unbounded queue.
        }
      }
    }
    let request = work.request
    renderTask = Task { [weak self, waitForSettling, failureReason] in
      do {
        // Larger pages prioritize immediate previews, then let the bounded
        // decoder pool refine every settled tile at its original requested quality.
        // RAW navigation also avoids committing too early to sensor development,
        // which cannot stop midway. Edits keep previews immediate while a longer
        // quiet window prevents detail work at brief pauses during a slider drag.
        // The delay applies only once, never per frame of an animated image.
        try await waitForSettling(refinementDelay)
        // Previews have queue priority, but a slow system thumbnail must not stop
        // the precise decoder from trying after input settles. Both share a budget.
        try Task.checkCancellation()
        var index = 0
        while !Task.isCancelled {
          let frame = try await work.render(request, index)
          try Task.checkCancellation()
          guard self?.acceptRenderedFrame(frame, for: work, lifetime: session) == true else { return }
          guard frame.frameCount > 1 else { return }
          // Do not hold the loader strongly during an animation frame's delay.
          try await Task.sleep(for: .seconds(frame.duration ?? 0.1))
          index = (index + 1) % frame.frameCount
        }
      } catch is CancellationError {
        // Only refinement is cancelled by navigation, never the next sample.
      } catch {
        guard !Task.isCancelled, self?.lifetime == session,
          self?.target?.revision == work.revision else { return }
        // Keep a usable preview, and avoid retaining a discarded tile while the
        // source-file check determines a readable reason for a total failure.
        let message: String?
        if self?.presentation?.request.hasSameContent(as: request) != true {
          message = await failureReason(error, request.asset.url)
        } else {
          message = nil
        }
        guard let self, !Task.isCancelled, self.lifetime == session,
          self.target?.revision == work.revision else { return }
        // A preview can finish during the asynchronous error lookup.
        if self.presentation?.request.hasSameContent(as: request) != true {
          guard let message else { return }
          self.presentation = nil
          self.errorMessage = message
        }
        work.onReady(request.asset)
      }
    }
  }

  func stop() {
    lifetime &+= 1
    previewTask?.cancel()
    cachedPreviewTask?.cancel()
    renderTask?.cancel()
    previewTask = nil
    cachedPreviewTask = nil
    renderTask = nil
    isCheckingCachedRender = false
    target = nil
    priorFit = nil
    contentStartedAt = nil
    rawContentQuietDelay = .zero
    presentation = nil
    errorMessage = nil
  }

  private func previewWork(lifetime session: UInt64) -> Work? {
    // An earlier source preview may finish while the current target checks RAM.
    // Only admit a new preview once that lookup has missed.
    lifetime == session && !isCheckingCachedRender ? target : nil
  }

  private func canReuse(_ presentation: Presentation, for request: ViewerFrameRequest) -> Bool {
    guard let refinedPixels = presentation.refinedPixelSize,
      presentation.request.hasSameContent(as: request), presentation.frame.frameCount == 1,
      request.maxPixelSize > 0, request.maxPixelSize <= refinedPixels
    else { return false }
    let bitmapPixels = Double(max(presentation.frame.image.width, presentation.frame.image.height))
    var requiredPixels = Double(request.maxPixelSize)
    if let size = presentation.frame.sourcePixelSize {
      let sourcePixels = max(size.width, size.height)
      if sourcePixels.isFinite, sourcePixels > 0 {
        requiredPixels = min(requiredPixels, Double(sourcePixels))
      }
    }
    // Check actual pixels too: a decoder fallback can be smaller than requested.
    // The immutable bitmap edge bounds retained memory across cumulative resizes.
    return bitmapPixels >= requiredPixels - 1
      && bitmapPixels <= Double(request.maxPixelSize) * 1.25
  }

  private func acceptPreview(_ frame: RenderedFrame, for work: Work, lifetime session: UInt64) -> Bool {
    guard lifetime == session else { return false }
    // A late preview cannot overwrite a newer frame or full-quality result.
    if (errorMessage == nil || target?.revision == work.revision),
      presentation.map({ $0.revision < work.revision }) ?? true
    {
      present(frame, for: work, refinedPixelSize: nil)
    }
    return true
  }

  private func acceptRenderedFrame(
    _ frame: RenderedFrame, for work: Work, lifetime session: UInt64
  ) -> Bool {
    guard target?.revision == work.revision, lifetime == session else { return false }
    present(frame, for: work, refinedPixelSize: work.request.maxPixelSize)
    return true
  }

  private func present(_ frame: RenderedFrame, for work: Work, refinedPixelSize: Int?) {
    if let old = presentation, old.request.asset.url != work.request.asset.url,
      old.request.isMultiImagePage || old.request.loadingPolicy == .responsive,
      old.request.adjustments.isIdentity,
      old.refinedPixelSize != nil, old.frame.frameCount == 1 {
      priorFit = (old.request, CGSize(width: old.frame.image.width, height: old.frame.image.height))
    }
    presentation = Presentation(request: work.request, frame: frame, revision: work.revision,
      refinedPixelSize: refinedPixelSize)
    if target?.revision == work.revision {
      if errorMessage != nil { errorMessage = nil }
      work.onReady(work.request.asset)
    }
    Self.diagnosticPresentationObserver?(work.request, frame, refinedPixelSize != nil)
  }
}
