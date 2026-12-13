import Foundation
import ImageIO
import Testing
@testable import ImageViewer

@Suite("삼성 DNG 내장 미리보기")
struct SamsungDNGPreviewTests {
  private func fixture(orientation: Int = 1) -> Data {
    var bytes = Data(repeating: 0, count: 1_024)
    func write(_ value: Int, _ offset: Int, _ count: Int) {
      for index in 0..<count {
        bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8))
      }
    }
    func directory(_ offset: Int, _ tags: [(Int, Int)]) {
      write(tags.count, offset, 2)
      for (index, tag) in tags.enumerated() {
        let start = offset + 2 + index * 12
        write(tag.0, start, 2)
        write(tag.1 > 65_535 || tag.0 == 330 ? 4 : 3, start + 2, 2)
        write(1, start + 4, 4)
        write(tag.1, start + 8, 4)
      }
    }
    write(0x002A4949, 0, 4)
    write(8, 4, 4)
    directory(8, [(254, 0), (262, 32803), (274, orientation), (330, 128)])
    directory(128, [(254, 1), (256, 320), (257, 240), (258, 12), (259, 1),
      (262, 6), (273, 1_024), (277, 3), (278, 240), (279, 230_400), (284, 1)])
    var luma = Data(repeating: 100, count: 320 * 240)
    luma[0] = 180
    var chroma = Data(repeating: 128, count: 320 * 120)
    chroma[0] = 168
    chroma[1] = 88
    return bytes + luma + chroma
  }

  private func read(_ data: Data, orientation: Int = 1, model: String = "SM-S908N") throws -> CGImage? {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dng")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let tiff: [CFString: Any] = [kCGImagePropertyTIFFMake: "samsung", kCGImagePropertyTIFFModel: model]
    return try SamsungDNGPreview.image(url: url, properties: [
      kCGImagePropertyTIFFDictionary: tiff, kCGImagePropertyOrientation: orientation])
  }

  @Test("회전 방향과 2×2 블록의 색차 순서를 유지한다", arguments: [1, 3, 6, 8])
  func rotationAndChroma(orientation: Int) throws {
    let image = try #require(try read(fixture(orientation: orientation), orientation: orientation))
    #expect(image.width == (orientation >= 6 ? 240 : 320))
    #expect(image.height == (orientation >= 6 ? 320 : 240))
    let data = try #require(image.dataProvider?.data) as Data
    let first = try #require([1: 0, 3: 76_799, 6: 239, 8: 76_560][orientation])
    let offset = first * 4
    #expect(Array(data[offset..<(offset + 4)]) == [236, 165, 109, 255])
    let middle = (image.height / 2) * image.bytesPerRow + 4 * (image.width / 2)
    #expect(Array(data[middle..<(middle + 4)]) == [100, 100, 100, 255])
  }

  @Test("불완전한 파일과 일치하지 않는 태그는 기존 디코더에 맡긴다")
  func rejectsOtherLayouts() throws {
    let input = fixture()
    #expect(try read(input, model: "Unknown") == nil)
    #expect(try read(input, orientation: 6) == nil)
    #expect(try read(input.dropLast()) == nil)
    #expect(try read(input + Data([0])) == nil)
    #expect(try read(input.prefix(512)) == nil)
    #expect(try read(input.prefix(1_024) + Data(repeating: 0, count: 115_200)) == nil)
    // Corrupt the TIFF signature, directory pointer/count, SubIFD pointer,
    // compression, strip offset or declared length independently.
    for offset in [0, 7, 9, 57, 129, 186, 210, 246] {
      var corrupt = input
      corrupt[offset] = 255
      #expect(try read(corrupt) == nil)
    }
  }
}
