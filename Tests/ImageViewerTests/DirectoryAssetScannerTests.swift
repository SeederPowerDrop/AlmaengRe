import Darwin
import Foundation
import Testing

@testable import ImageViewer

@Suite("대량 폴더의 macOS 일괄 정보 조회", .serialized)
struct DirectoryAssetScannerTests {
  @Test("기존 목록·정렬·바이트·날짜·분류 ID와 일치하고 링크·숨김·폴더를 구분한다",
    arguments: [false, true])
  func matchesLegacy(includesVideos: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BulkScan.\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for (index, name) in ["사진10.jpg", "사진2.jpg", "photo1.DNG", "empty.png", "movie.mp4",
      "audio.m4a", "notes.txt", ".hidden.jpg", "عربي.gif"].enumerated() {
      try Data(repeating: UInt8(index), count: index).write(to: folder.appendingPathComponent(name))
    }
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("directory.jpg"), withIntermediateDirectories: false)
    let target = folder.appendingPathComponent("사진2.jpg")
    try FileManager.default.linkItem(at: target, to: folder.appendingPathComponent("hardlink.jpg"))
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("symlink.jpg"), withDestinationURL: target)
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("directory-link.jpg"),
      withDestinationURL: folder.appendingPathComponent("directory.jpg"))
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("missing.jpg"),
      withDestinationURL: folder.appendingPathComponent("absent.jpg"))
    let fast = try #require(try DirectoryAssetScanner.scan(folder: folder, includesVideos: includesVideos))
    let legacy = try RustImageEngine.scan(folder: folder, includesVideos: includesVideos)
    #expect(fast.map(\.url) == legacy.map(\.url))
    #expect(!fast.contains { $0.filename.hasPrefix(".") || $0.filename.contains("directory") || $0.filename == "missing.jpg" })
    for (actual, expected) in zip(fast, legacy) {
      #expect(actual.byteCount == expected.byteCount)
      #expect(actual.modificationDate == expected.modificationDate)
      #expect(actual.creationDate == expected.creationDate)
      #expect(actual.photoMarkIdentity == PhotoMarkFileIdentity.read(actual.url)?.key)
    }
    let library = try await ImageLibrary().open(urls: [folder], includesVideos: includesVideos)
    #expect(library.assets == fast)
    let moved = folder.appendingPathComponent("renamed.jpg")
    let previous = try #require(fast.first { $0.url == target })
    try FileManager.default.moveItem(at: target, to: moved)
    let rescanned = try #require(try DirectoryAssetScanner.scan(folder: folder, includesVideos: includesVideos))
    #expect(rescanned.first { $0.url == moved }?.photoMarkIdentity == previous.photoMarkIdentity)
    try FileManager.default.removeItem(at: moved)
    try Data([1, 2, 3]).write(to: moved)
    let replaced = try #require(try DirectoryAssetScanner.scan(folder: folder, includesVideos: includesVideos))
    #expect(replaced.first { $0.url == moved }?.photoMarkIdentity != previous.photoMarkIdentity)
  }

  @Test("폴더 별칭의 선택 URL을 유지하고 빈 폴더와 취소를 처리한다")
  func aliasesEmptyAndCancellation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("BulkAlias.\(UUID())", isDirectory: true)
    let folder = root.appendingPathComponent("real", isDirectory: true)
    let alias = root.appendingPathComponent("alias", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(try DirectoryAssetScanner.scan(folder: folder, includesVideos: true)?.isEmpty == true)
    try Data([1]).write(to: folder.appendingPathComponent("photo.jpg"))
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
    let result = try #require(try DirectoryAssetScanner.scan(folder: alias, includesVideos: true))
    #expect(result.first?.url == alias.appendingPathComponent("photo.jpg"))
    #expect(result.first?.photoMarkIdentity == PhotoMarkFileIdentity.read(folder.appendingPathComponent("photo.jpg"))?.key)
    #expect(try DirectoryAssetScanner.scan(folder: root.appendingPathComponent("missing"), includesVideos: true) == nil)
    let task = Task.detached {
      while !Task.isCancelled { await Task.yield() }
      return try DirectoryAssetScanner.scan(folder: folder, includesVideos: true)
    }
    task.cancel()
    do { _ = try await task.value; Issue.record("Cancelled directory scans must not publish a list") }
    catch is CancellationError {} catch { throw error }
  }
}
