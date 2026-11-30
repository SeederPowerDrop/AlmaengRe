import AppKit
import ImageIO
import Testing

@testable import ImageViewer

@Suite("원본·내보낸 사본 공유 준비", .serialized)
@MainActor
struct FileSharingTests {
  @Test("기본 공유 메뉴는 대상 스냅샷을 유지하고 별도의 앱 공유 창을 열지 않는다")
  func freezesSelectionAndExportsOnlyThoseFiles() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = fixture.store()
    try await open(store, fixture)
    store.returnToOverview()
    store.select(index: 0)
    store.selectForBatch(index: 1, modifiers: .command)
    let expected = store.selectedAssets
    let captured = try #require(store.prepareFileSharing())
    #expect(store.batchSheet == nil && captured == expected)
    store.selectAllAssets()
    store.clearSelection()
    #expect(captured == expected && store.selectedURLs.isEmpty)
    store.presentBatchExport(urls: Set(captured.map(\.url)))
    #expect(store.batchSheet == .export && store.batchAssets == expected)
    let plan = try BatchImageExporter.plan(urls: store.batchAssets.map(\.url),
      destinationFolder: fixture.output, format: .png)
    let result = await store.convertSelectedFiles(items: plan, format: .png, quality: 1, progress: { _, _ in })
    #expect(result.completed.count == 2 && result.failures.isEmpty && !result.wasCancelled)
    let outputs = try FileShareValidation.readableURLs(result.completed.map(\.destinationURL))
    #expect(outputs.count == 2 && Set(outputs).isDisjoint(with: Set(expected.map(\.url))))
    #expect(outputs.allSatisfy { CGImageSourceCreateWithURL($0 as CFURL, nil) != nil })
    for asset in expected { #expect(try Data(contentsOf: asset.url) == fixture.png) }
    #expect(!FileSharingService.shared.isSharing, "Preparing exports must never transmit files")
  }

  @Test("단일 파일·혼합 미디어도 원본 공유할 수 있고 사진 변환은 사진만 허용한다")
  func explicitFileAndMixedMedia() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = fixture.store()
    try await open(store, fixture)
    let video = try #require(store.assets.first { $0.isVideo })
    #expect(store.prepareFileSharing(urls: [video.url]) == [video])
    #expect(store.batchSheet == nil && !store.canExportBatchImages(urls: [video.url]))
    store.selectAllAssets()
    #expect(store.prepareFileSharing()?.count == 3 && !store.canExportBatchImages())
    let still = try #require(store.assets.first { !$0.isPlaybackMedia })
    #expect(store.prepareFileSharing(urls: [still.url]) == [still])
    store.presentBatchExport(urls: [still.url])
    #expect(store.prepareFileSharing() == nil, "A modal export must not launch another share")
    store.batchSheet = nil
    store.clearSelection()
    #expect(store.prepareFileSharing() == nil)
    #expect(!FileSharingService.shared.isSharing)
  }

  @Test("변환 메뉴는 기존 사진 변환과 단일 영상 편집을 선택 대상에 맞춰 연다")
  func conversionUsesExistingWorkflows() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = fixture.store()
    #expect(!store.canPresentMediaConversion)
    try await open(store, fixture)
    let still = try #require(store.assets.first { !$0.isPlaybackMedia })
    let video = try #require(store.assets.first { $0.isVideo })
    store.select(asset: still)
    #expect(store.canPresentMediaConversion && !store.canConvertSelectedMotionMedia)
    store.presentBatchExport()
    #expect(store.batchSheet == .export && store.batchAssets == [still])
    #expect(!store.canPresentMediaConversion)
    store.batchSheet = nil
    store.select(asset: video)
    #expect(store.canPresentMediaConversion && store.canConvertSelectedMotionMedia)
    store.presentSelectedMotionConversion()
    #expect(store.motionMediaAsset == video && store.batchSheet == nil)
    store.motionMediaAsset = nil
    store.selectAllAssets()
    #expect(!store.canPresentMediaConversion && !store.canConvertSelectedMotionMedia)
    store.presentSelectedMotionConversion()
    #expect(store.motionMediaAsset == nil)
    store.clearSelection()
    #expect(!store.canPresentMediaConversion)
  }

  @Test("파일 검증은 중복을 제거하고 없어진 파일·폴더·웹 주소·빈 입력을 거부한다")
  func validatesActualReadableFiles() throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let a = fixture.folder.appendingPathComponent("a.png")
    let b = fixture.folder.appendingPathComponent("b.png")
    #expect(try FileShareValidation.readableURLs([a,b,a]) == [a,b])
    #expect(throws: (any Error).self) { try FileShareValidation.readableURLs([]) }
    #expect(throws: (any Error).self) { try FileShareValidation.readableURLs([fixture.folder]) }
    #expect(throws: (any Error).self) { try FileShareValidation.readableURLs([URL(string: "https://example.com/file.png")!]) }
    #expect(throws: (any Error).self) { try FileShareValidation.readableURLs([a, fixture.folder.appendingPathComponent("missing.png")]) }
  }

  private func open(_ store: AppStore, _ fixture: Fixture) async throws {
    store.open(urls: [fixture.folder])
    for _ in 0..<500 where store.isLoading { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!store.isLoading && store.assets.count == 3)
  }

  private struct Fixture {
    let suite = "FileSharingTests.\(UUID())"
    let defaults: UserDefaults
    let root: URL
    var folder: URL { root.appendingPathComponent("sources", isDirectory: true) }
    var output: URL { root.appendingPathComponent("exports", isDirectory: true) }
    let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII=")!
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
      for folder in [folder, output] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
      for name in ["a.png", "b.png"] { try png.write(to: folder.appendingPathComponent(name)) }
      try Data([0]).write(to: folder.appendingPathComponent("c.mp4"))
    }
    @MainActor func store() -> AppStore {
      AppStore(defaults: defaults, monitorsSystemResources: false, thumbnailDiskCache: nil)
    }
    func clean() { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
  }
}
