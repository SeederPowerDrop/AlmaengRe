import AppKit
import ImageIO
import QuartzCore
import Testing

@testable import ImageViewer

@Suite("이미지 표시 레이어의 픽셀 재사용")
@MainActor
struct ImageLayerReuseTests {
  @Test("실제 가로·세로 DNG의 미리보기와 HDR 정밀 프레임은 교체 중에도 비율을 유지한다",
    .enabled(if: ProcessInfo.processInfo.environment["RAW_ASPECT_TRANSITIONS"] == "1"))
  func realRAWTransitions() async throws {
    let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["IMAGEVIEWER_RAW_DIRECTORY"]))
    var chosen: [Bool: ImageAsset] = [:]
    for url in try FileManager.default.contentsOfDirectory(at: folder,
      includingPropertiesForKeys: [.fileSizeKey]).sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
      where url.pathExtension.lowercased() == "dng" {
      guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let w = properties[kCGImagePropertyPixelWidth] as? Int,
        let h = properties[kCGImagePropertyPixelHeight] as? Int else { continue }
      let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
      let landscape = (5...8).contains(orientation) ? h > w : w > h
      if chosen[landscape] == nil {
        chosen[landscape] = ImageAsset(url: url,
          byteCount: Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0), modificationDate: nil)
      }
      if chosen.count == 2 { break }
    }
    try #require(chosen.count == 2)
    let assets = [try #require(chosen[false]), try #require(chosen[true])]
    let versions = assets.map { ImageFileVersion(url: $0.url) }
    let thumbnails = ThumbnailPipeline(diskCache: nil)
    let pipeline = ImagePipeline()
    let view = ExtendedRangeBackingView(frame: CGRect(x: 0, y: 0, width: 180, height: 300))
    var samples = 0, hdrFrames = 0
    for asset in assets {
      let preview = try await thumbnails.browsingThumbnail(for: asset)
      let detail = try await pipeline.renderFrame(url: asset.url, maxPixelSize: 1536,
        adjustments: .identity, prefersHDR: true)
      if detail.image.bitsPerComponent >= 16 {
        #expect(detail.image.bitmapInfo.contains(.floatComponents))
        hdrFrames += 1
      }
      let previewRatio = Double(preview.width) / Double(preview.height)
      let detailRatio = Double(detail.image.width) / Double(detail.image.height)
      #expect(abs(previewRatio - detailRatio) < 0.02)
      for image in [preview, detail.image] {
        view.update(image: image, prefersHDR: true, interpolationMode: .smooth)
        for bounds in [CGSize(width: 180, height: 300), CGSize(width: 300, height: 180)] {
          try assertProportionalPixels(in: view, image: image, bounds: bounds)
          samples += 1
        }
      }
    }
    #expect(assets.map { ImageFileVersion(url: $0.url) } == versions)
    #expect(hdrFrames > 0)
    print("RAW_ASPECT_TRANSITIONS samples=\(samples) orientations=2 hdrFrames=\(hdrFrames) originalsUnchanged=true")
  }

  @Test("가로·세로 사진 교체 중 비트맵과 뷰 크기의 갱신 순서가 달라도 비율을 보존한다")
  func orientationChangesNeverStretchPixels() throws {
    let view = ExtendedRangeBackingView(frame: CGRect(x: 0, y: 0, width: 180, height: 300))
    let layer = try #require(view.layer)
    // Simulate both intermediate states of a reused native view: new pixels in
    // old bounds and old pixels in new bounds. Inspect rendered pixels, rather
    // than only testing a gravity property or final settled SwiftUI geometry.
    for size in [CGSize(width: 240, height: 120), CGSize(width: 120, height: 240)] {
      let source = try #require(CGContext(data: nil, width: Int(size.width), height: Int(size.height),
        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      source.setFillColor(NSColor.white.cgColor)
      source.fill(CGRect(origin: .zero, size: size))
      view.update(image: try #require(source.makeImage()), prefersHDR: true, interpolationMode: .smooth)
      for bounds in [CGSize(width: 180, height: 300), CGSize(width: 300, height: 180)] {
        try assertProportionalPixels(in: view, image: try #require(source.makeImage()), bounds: bounds)
      }
    }
    #expect(layer.contentsGravity == .resizeAspect)
  }

  private func assertProportionalPixels(in view: ExtendedRangeBackingView,
    image: CGImage, bounds: CGSize) throws {
    let layer = try #require(view.layer)
    layer.bounds = CGRect(origin: .zero, size: bounds)
    let width = Int(bounds.width), height = Int(bounds.height)
    let context = try #require(CGContext(data: nil, width: width, height: height,
      bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    layer.render(in: context)
    let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var minX = width, minY = height, maxX = -1, maxY = -1
    for y in 0..<height { for x in 0..<width where bytes[(y * width + x) * 4 + 3] > 128 {
      minX = min(minX, x); maxX = max(maxX, x)
      minY = min(minY, y); maxY = max(maxY, y)
    } }
    try #require(maxX >= minX && maxY >= minY)
    let ratio = Double(maxX - minX + 1) / Double(maxY - minY + 1)
    #expect(abs(ratio - Double(image.width) / Double(image.height)) < 0.025)
  }

  private final class CountingLayer: CALayer {
    var uploads = 0
    override var contents: Any? {
      didSet { uploads += 1 }
    }
  }

  @Test("이동·선택·품질 설정 갱신은 같은 이미지 픽셀을 다시 제출하지 않는다")
  func unchangedBitmapDoesNotUploadAgain() throws {
    let view = ExtendedRangeBackingView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    let layer = CountingLayer()
    view.layer = layer
    let context = try #require(CGContext(data: nil, width: 64, height: 32,
      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(NSColor.systemBlue.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
    let first = try #require(context.makeImage())
    view.update(image: first, prefersHDR: true, interpolationMode: .smooth)
    let firstUploadCount = layer.uploads
    #expect(firstUploadCount == 1)
    for index in 0..<600 {
      view.frame.origin = CGPoint(x: index, y: -index)
      view.update(image: first, prefersHDR: true, interpolationMode: .smooth)
    }
    #expect(layer.uploads == firstUploadCount)
    view.update(image: first, prefersHDR: false, interpolationMode: .pixelated)
    #expect(layer.uploads == firstUploadCount)
    #expect(layer.minificationFilter == .nearest && layer.magnificationFilter == .nearest)
    if #available(macOS 26.0, *) {
      #expect(layer.preferredDynamicRange == .standard)
    } else {
      #expect(!layer.wantsExtendedDynamicRangeContent)
    }

    context.setFillColor(NSColor.systemRed.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
    let second = try #require(context.makeImage())
    view.update(image: second, prefersHDR: true, interpolationMode: .smooth)
    #expect(layer.uploads == firstUploadCount + 1)
    #expect((layer.contents as AnyObject?) === second)
    #expect(layer.minificationFilter == .trilinear && layer.magnificationFilter == .linear)
    if #available(macOS 26.0, *) { #expect(layer.preferredDynamicRange == .high) }
    else { #expect(layer.wantsExtendedDynamicRangeContent) }
  }
}
