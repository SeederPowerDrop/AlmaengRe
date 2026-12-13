import Foundation
import ImageIO

/// Some S22 Ultra DNGs carry a small NV21 preview that ImageIO skips. The
/// SubIFD reports a 24-bit strip length, but the file ends after 12 bits per
/// pixel. Only accept that specific layout, never a partial sensor image.
enum SamsungDNGPreview {
  static let width = 320
  private static let height = 240
  private static let pixelCount = width * height
  private static let length = pixelCount * 3 / 2
  private static let headerLength = 1_024

  static func image(url: URL, properties: [CFString: Any]?) throws -> CGImage? {
    // Use the properties already obtained for the normal ImageIO attempt.
    // Other RAW formats and phones incur no extra file access.
    guard url.pathExtension.lowercased() == "dng", url.isFileURL,
      let tiff = properties?[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
      tiff[kCGImagePropertyTIFFMake] as? String == "samsung",
      tiff[kCGImagePropertyTIFFModel] as? String == "SM-S908N",
      let orientation = properties?[kCGImagePropertyOrientation] as? Int,
      [1, 3, 6, 8].contains(orientation) else { return nil }
    try Task.checkCancellation()
    guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? file.close() }
    guard let header = try? file.read(upToCount: headerLength), header.count == headerLength,
      let offset = previewOffset(header, orientation: orientation),
      let size = try? file.seekToEnd(), size == UInt64(offset + length) else { return nil }
    try Task.checkCancellation()
    do {
      try file.seek(toOffset: UInt64(offset))
      guard let data = try file.read(upToCount: length), data.count == length,
        data.contains(where: { $0 != 0 && $0 != 255 }) else { return nil }
      try Task.checkCancellation()
      return decode(data, orientation: orientation)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      return nil
    }
  }

  // Only scalar SHORT/LONG tags in the bounded little-endian header. No
  // recursion, file-sized allocations or seeks to unvalidated TIFF offsets.
  private static func previewOffset(_ header: Data, orientation: Int) -> Int? {
    header.withUnsafeBytes { bytes in
      func word(_ i: Int) -> Int {
        Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt16.self)))
      }
      func long(_ i: Int) -> Int {
        Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt32.self)))
      }
      func directory(_ start: Int) -> [Int: Int]? {
        guard start >= 8, start <= bytes.count - 2 else { return nil }
        let count = word(start)
        guard count > 0, start + 2 + count * 12 + 4 <= bytes.count else { return nil }
        var tags: [Int: Int] = [:]
        for index in 0..<count {
          let entry = start + 2 + index * 12
          guard long(entry + 4) == 1 else { continue }
          let type = word(entry + 2)
          guard type == 3 || type == 4 else { continue }
          let tag = word(entry)
          guard tags[tag] == nil else { return nil }
          tags[tag] = type == 3 ? word(entry + 8) : long(entry + 8)
        }
        return tags
      }
      guard long(0) == 0x002A4949, let raw = directory(long(4)),
        raw[254] == 0, raw[262] == 32803, raw[274] == orientation,
        let subIFD = raw[330], let preview = directory(subIFD),
        preview[254] == 1, preview[256] == width, preview[257] == height,
        preview[258] == 12, preview[259] == 1, preview[262] == 6,
        preview[277] == 3, preview[278] == height, preview[284] == 1,
        preview[279] == pixelCount * 3, let offset = preview[273],
        offset >= headerLength else { return nil }
      return offset
    }
  }

  private static func decode(_ data: Data, orientation: Int) -> CGImage? {
    let rotated = orientation == 6 || orientation == 8
    let w = rotated ? height : width, h = rotated ? width : height
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
        bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue), let output = context.data else { return nil }
    let rgba = output.assumingMemoryBound(to: UInt8.self)
    data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
      for y in 0..<height {
        for x in 0..<width {
          let source = y * width + x
          let chroma = pixelCount + (y / 2) * width + (x & ~1)
          let v = Int(bytes[chroma]) - 128, u = Int(bytes[chroma + 1]) - 128
          let luma = (Int(bytes[source]) << 8) + 128
          let destination: Int
          switch orientation {
          case 3: destination = pixelCount - 1 - source
          case 6: destination = x * height + (height - 1 - y)
          case 8: destination = (width - 1 - x) * height + y
          default: destination = source
          }
          // Full-range Y'CbCr, with Cr before Cb for each 2x2 luma block.
          let p = destination * 4
          rgba[p] = UInt8(clamping: (luma + 359 * v) >> 8)
          rgba[p + 1] = UInt8(clamping: (luma - 88 * u - 183 * v) >> 8)
          rgba[p + 2] = UInt8(clamping: (luma + 454 * u) >> 8)
          rgba[p + 3] = 255
        }
      }
    }
    return context.makeImage()
  }
}
