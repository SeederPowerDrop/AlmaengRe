@preconcurrency import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Display-only video metadata and a bounded first-frame poster. Actual video
/// playback and video export have separate paths; a poster is never an image
/// conversion of the original movie.
enum VideoMediaReader {
  static func metadata(for url: URL) async throws -> ImageMetadata {
    try Task.checkCancellation()
    guard MediaFormatRegistry.isVideo(url) else { throw ImagePipelineError.unsupported(url) }
    let asset = NativeVideoAsset.make(url: url)
    let size = try await videoSize(of: asset, url: url)
    try Task.checkCancellation()
    return ImageMetadata(
      pixelWidth: Int(size.width.rounded()), pixelHeight: Int(size.height.rounded()),
      frameCount: 1,
      typeIdentifier: UTType(filenameExtension: url.pathExtension)?.identifier ?? UTType.movie.identifier
    )
  }

  static func posterFrame(for url: URL, maxPixelSize: Int) async throws -> RenderedFrame {
    try Task.checkCancellation()
    guard MediaFormatRegistry.isVideo(url) else { throw ImagePipelineError.unsupported(url) }
    let asset = NativeVideoAsset.make(url: url)
    let sourceSize = try await videoSize(of: asset, url: url)
    try Task.checkCancellation()
    let image = try await posterImage(asset: asset, url: url, maxPixelSize: maxPixelSize)
    return RenderedFrame(image: image, frameIndex: 0, frameCount: 1,
      duration: nil, sourcePixelSize: sourceSize)
  }

  /// Thumbnails consume only the transformed pixels. Let the generator
  /// load the track once instead of waiting for the full metadata probe.
  static func posterThumbnail(for url: URL, maxPixelSize: Int) async throws -> CGImage {
    try Task.checkCancellation()
    guard MediaFormatRegistry.isVideo(url) else { throw ImagePipelineError.unsupported(url) }
    return try await posterImage(asset: NativeVideoAsset.make(url: url), url: url, maxPixelSize: maxPixelSize)
  }

  private static func posterImage(asset: AVURLAsset, url: URL, maxPixelSize: Int) async throws -> CGImage {
    let limit = min(4096, max(1, maxPixelSize))
    let request = VideoPosterRequest(asset: asset, maxPixelSize: limit)
    let poster = try await request.value()
    try Task.checkCancellation()
    guard let bounded = ThumbnailBitmapDecoder.rasterized(poster.image, maxPixelSize: limit) else {
      throw ImagePipelineError.decodingFailed(url)
    }
    return bounded.image
  }

  private static func videoSize(of asset: AVURLAsset, url: URL) async throws -> CGSize {
    guard try await asset.load(.isPlayable) else {
      throw ImagePipelineError.unsupported(url)
    }
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
      throw VideoProcessingError.noVideoTrack
    }
    try Task.checkCancellation()
    let (naturalSize, transform) = try await track.load(.naturalSize, .preferredTransform)
    let size = CGRect(origin: .zero, size: naturalSize).applying(transform).standardized.size
    guard size.width.isFinite, size.height.isFinite,
      size.width >= 1, size.height >= 1,
      size.width < CGFloat(Int.max), size.height < CGFloat(Int.max) else {
      throw ImagePipelineError.decodingFailed(url)
    }
    return size
  }
}

/// Normal files use one asynchronous generation. Only a missing-time failure
/// admits a bounded compressed-header lookup and one retry. Cancellation reaches
/// both native operations without retaining a converted copy of the movie.
private final class VideoPosterRequest: @unchecked Sendable {
  private let asset: AVAsset
  private let generator: AVAssetImageGenerator
  private let readerLock = NSLock()
  private var activeReader: AVAssetReader?

  init(asset: AVAsset, maxPixelSize: Int) {
    self.asset = asset
    generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
    generator.requestedTimeToleranceBefore = .zero
    // Some valid movie tracks start a few milliseconds after container time
    // zero (for example after an MP4 edit-list offset). A thumbnail may use
    // the first nearby frame; demanding an exact frame at zero rejects those
    // playable files with AVError.noImageAtTime. Keep the search forward-only
    // and bounded; precise user-requested frame capture uses its own generator.
    generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
  }

  func value() async throws -> RenderedFrame {
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      let result: (image: CGImage, actualTime: CMTime)
      do { result = try await generator.image(at: .zero) }
      catch {
        let native = error as NSError
        guard native.domain == AVFoundationErrorDomain,
          native.code == AVError.Code.noImageAtTime.rawValue else { throw error }
        try Task.checkCancellation()
        // Some phone movies have no sample until 1–3 seconds even though the
        // track reports a zero start. Retry only this timing failure, once, in
        // a bounded five-second interval from container zero. Normal
        // posters keep the cheap first request; no full-movie search is added.
        // Empty edit-list segments can ignore even a wider tolerance at zero.
        // Inspect one compressed sample's timestamp without decoding its pixels.
        let time = try await firstSampleTime() ?? .zero
        try Task.checkCancellation()
        generator.requestedTimeToleranceAfter = CMTime(seconds: max(0, 5 - time.seconds), preferredTimescale: 600)
        result = try await generator.image(at: time)
      }
      try Task.checkCancellation()
      return RenderedFrame(image: result.image, frameIndex: 0, frameCount: 1, duration: nil)
    } onCancel: {
      self.generator.cancelAllCGImageGeneration()
      self.readerLock.withLock { self.activeReader }?.cancelReading()
    }
  }

  private func firstSampleTime() async throws -> CMTime? {
    guard let track = try await asset.loadTracks(withMediaType: .video).first,
      let reader = try? AVAssetReader(asset: asset) else { return nil }
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { return nil }
    reader.add(output)
    let duration = try await asset.load(.duration)
    let seconds = duration.isNumeric && duration.seconds > 0 ? min(5, duration.seconds) : 5
    reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 600))
    readerLock.withLock { activeReader = reader }
    defer {
      readerLock.withLock { if activeReader === reader { activeReader = nil } }
      reader.cancelReading()
    }
    try Task.checkCancellation()
    guard reader.startReading() else { try Task.checkCancellation(); return nil }
    // At most eight compressed headers; no unbounded scan or image buffer.
    for _ in 0..<8 {
      try Task.checkCancellation()
      guard let sample = output.copyNextSampleBuffer() else { return nil }
      // AVAssetReader can vend an empty-media buffer for the leading edit.
      // Its zero timestamp is not a video frame and must not be retried.
      guard CMSampleBufferGetNumSamples(sample) > 0,
        CMSampleBufferGetTotalSampleSize(sample) > 0 else { continue }
      // The raw compressed PTS can still be zero after a leading empty edit;
      // the output PTS is the edited container timeline used by the generator.
      let time = CMSampleBufferGetOutputPresentationTimeStamp(sample)
      if time.isNumeric, time.seconds >= 0, time.seconds <= 5 { return time }
    }
    return nil
  }
}
