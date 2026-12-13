import AppKit
import ImageIO
import Testing

@testable import ImageViewer

@Suite("원본·내보낸 사본 공유 준비", .serialized)
@MainActor
struct FileSharingTests {
  @Test("편집한 사진을 폴더에 드롭하면 이동 전에 저장 여부를 확인한다")
  func editedFolderDrop() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = fixture.store()
    try await open(store, fixture)
    store.select(index: 0)
    let photo = try #require(store.currentAsset)
    store.rotateClockwise()
    #expect(store.presentFolderDrop(assets: [photo], into: fixture.output))
    #expect(store.unsavedImageEdits?.asset == photo && store.fileOperationRequest == nil)
    store.resolveUnsavedImageEdits(.cancel)
    #expect(store.hasUnsavedImageEdits && store.batchSheet == nil)
    #expect(store.presentFolderDrop(assets: [photo], into: fixture.output))
    store.resolveUnsavedImageEdits(.discard)
    #expect(store.fileOperationRequest?.assets == [photo] && !store.hasUnsavedImageEdits)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
  }

  @Test("외부 드래그가 선택한 사진과 영상을 개별 원본 파일 URL로 전달한다")
  func externalDragWritesOrderedFileURLs() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = fixture.store()
    try await open(store, fixture)
    store.returnToOverview()
    let matchingVideoIndex = store.assets.firstIndex(where: \.isVideo)
    let videoIndex = try #require(matchingVideoIndex)
    store.select(index: 0)
    store.selectForBatch(index: videoIndex, modifiers: .command)
    let selected = store.selectedAssets.map(\.url)
    try #require(selected.count == 2)
    let payload = try #require(store.prepareExternalFileDrag())
    store.clearSelection()
    let writers = payload.draggingItems(center: .zero, artwork: NSImage(size: NSSize(width: 40, height: 40)))
      .compactMap { $0.item as? NSURL }
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try #require(pasteboard.writeObjects(writers))
    let received = pasteboard.readObjects(forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true])?.compactMap { ($0 as? URL)?.standardizedFileURL }
    #expect(received == selected.map(\.standardizedFileURL))
    #expect(store.prepareExternalFileDrag() == nil)

    var archived = store.assets[0]
    archived.archiveOrigin = ArchiveImageOrigin(archiveURL: fixture.folder.appendingPathComponent("images.zip"),
      entryPath: "image.png")
    #expect(throws: (any Error).self) { try ExternalFileDragPayload(assets: [archived, store.assets[videoIndex]]) }

    store.select(index: 0)
    store.selectForBatch(index: videoIndex, modifiers: .command)
    try FileManager.default.removeItem(at: store.assets[videoIndex].url)
    #expect(store.prepareExternalFileDrag() == nil)
    #expect(store.alert?.message == BatchActionsL10n.text("drag.unavailable"))
    #expect(store.selectedAssets.map(\.url) == selected)
  }

  @Test("폴더 드롭은 선택과 목적지를 고정하고 확인 후 이름을 바꿔 원본을 이동한다")
  func folderDropMovesFrozenSelectionWithNewNames() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = fixture.store()
    try await open(store, fixture)
    store.returnToOverview()
    store.select(index: 0)
    store.selectForBatch(index: 1, modifiers: .command)
    let drag = try #require(store.prepareExternalFileDrag())
    store.clearSelection()
    #expect(store.presentFolderDrop(assets: drag.assets, into: fixture.output))
    let request = try #require(store.fileOperationRequest)
    #expect(request.assets == drag.assets && request.droppedFolder == fixture.output)
    #expect(request.operation == .copy && request.allows(.move) && !request.allows(.trash))
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
    let options = BatchTransferOptions(newName: "Album", prefix: "Trip-", suffix: "-Edit", extensionMode: .uppercase)
    let plan = try BatchFileOperationPlanner.plan(assets: request.assets, operation: .move,
      destinationFolder: request.droppedFolder, options: options)
    let firstName = "Trip-Album-Edit.PNG"
    #expect(plan.entries.first?.destinationURL?.lastPathComponent == firstName)
    let conflict = fixture.output.appendingPathComponent(firstName)
    try Data([42]).write(to: conflict)
    let result = await store.performFileOperation(plan)
    #expect(result.failures.isEmpty && result.completed.count == 2)
    #expect(try Data(contentsOf: conflict) == Data([42]))
    for entry in result.completed {
      let destination = try #require(entry.destinationURL)
      #expect(destination.lastPathComponent.hasPrefix("Trip-Album-Edit "))
      #expect(destination.pathExtension == "PNG")
      #expect(try Data(contentsOf: destination) == fixture.png)
      #expect(!FileManager.default.fileExists(atPath: entry.sourceURL.path))
    }
    #expect(store.allAssets.map(\.filename) == ["c.mp4"])
  }

  @Test("확장자만 바꿔 다른 형식으로 위장하지 않고 변환 복사는 실제 JPEG를 기록한다")
  func folderDropConversionPreservesOriginal() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = fixture.store()
    try await open(store, fixture)
    let photo = try #require(store.assets.first { !$0.isPlaybackMedia })
    let video = try #require(store.assets.first { $0.isVideo })
    #expect(store.presentFolderDrop(assets: [photo], into: fixture.output))
    let misleadingExtension = BatchTransferOptions(extensionMode: .custom, customExtension: "jpg")
    #expect(throws: BatchFileOperationError.self) {
      try BatchFileOperationPlanner.plan(assets: [photo], operation: .copy,
        destinationFolder: fixture.output, options: misleadingExtension)
    }
    let conversion = BatchTransferOptions(newName: "Converted", conversion: .jpeg)
    #expect(throws: BatchFileOperationError.self) {
      try BatchFileOperationPlanner.plan(assets: [photo, video], operation: .copy,
        destinationFolder: fixture.output, options: conversion)
    }
    let plan = try BatchFileOperationPlanner.plan(assets: [photo], operation: .copy,
      destinationFolder: fixture.output, options: conversion)
    let result = await store.performFileOperation(plan)
    #expect(result.failures.isEmpty)
    let destination = try #require(result.completed.first?.destinationURL)
    let imageSource = try #require(CGImageSourceCreateWithURL(destination as CFURL, nil))
    #expect(destination.deletingPathExtension().lastPathComponent == "Converted")
    #expect(CGImageSourceGetType(imageSource) as String? == "public.jpeg")
    #expect(try Data(contentsOf: photo.url) == fixture.png)
  }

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
