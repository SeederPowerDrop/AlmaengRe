import AppKit
import Testing

@testable import ImageViewer

@Suite("Space 별도 미리보기", .serialized)
@MainActor
struct QuickPreviewTests {
  @Test("편집 중 미리보기를 넘겨도 원래 사진과 편집 상태를 유지한다", arguments: [false, true])
  func previewKeepsDraft(multiple: Bool) async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = try await fixture.open()
    store.presentationMode = .overview
    store.select(index: 0)
    if multiple { store.selectAllAssets() }
    let selected = store.selectedURLs
    store.rotateClockwise()
    store.openQuickPreview(presentWindow: false)
    let preview = try #require(store.quickPreviewController)
    preview.session.step(1)
    #expect(preview.session.index == 1)
    preview.requestClose()
    #expect(store.currentIndex == 0 && store.selectedURLs == selected)
    #expect(store.hasUnsavedImageEdits && !store.editingDialogPresented)
  }

  @Test("단일·다중보기의 상태와 몽땅보기의 복수 선택을 보존한다", arguments: [1, 4, 0])
  func independentNavigation(count: Int) async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = try await fixture.open()
    store.setImagesPerPage(max(1, count))
    if count == 0 { store.presentationMode = .overview }
    store.overviewColumnCount = 3; store.viewerColumnCount = 2
    store.selectForBatch(index: 0, modifiers: [])
    store.selectForBatch(index: 2, modifiers: .command)
    store.zoomIn()
    let selected = store.selectedURLs, index = store.currentIndex, start = store.pageStartIndex
    let mode = store.presentationMode, zoom = store.zoom, revision = store.libraryRevision
    store.openQuickPreview(presentWindow: false)
    let controller = try #require(store.quickPreviewController)
    defer { controller.requestClose() }
    #expect(controller.session.asset?.id == store.currentAsset?.id)
    #expect(!store.allowsVideoPlayback)
    #expect(!store.canPerformFileOperation(.trash) && !store.canExportBatchImages())
    #expect(controller.handleKey(try key(124)))
    #expect(controller.session.index == index + 1)
    if mode == .overview {
      #expect(store.currentAsset?.id == controller.session.asset?.id)
      #expect(store.selectedURLs == selected)
    }
    #expect(controller.handleKey(try key(126)))
    #expect(controller.session.index == max(0, index + 1 - controller.session.columns))
    #expect(store.selectedURLs == selected)
    if mode == .overview { #expect(store.currentIndex == controller.session.index) }
    else { #expect(store.currentIndex == index && store.pageStartIndex == start && store.zoom == zoom) }
    #expect(store.presentationMode == mode && store.libraryRevision == revision)
    #expect(store.imagesPerPage == max(1, count))
    #expect(controller.handleKey(try key(49)))
    #expect(store.quickPreviewController === controller)
    #expect(controller.handleKey(try key(49, type: .keyUp)))
    #expect(store.quickPreviewController == nil && controller.window?.contentView == nil)
    #expect(store.allowsVideoPlayback)
  }

  @Test("몽땅보기의 한 장 선택은 화살표와 미리보기 버튼을 따라가며 닫을 때 스크롤을 요청한다")
  func overviewFocusFollowsPreview() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = try await fixture.open()
    store.presentationMode = .overview
    store.overviewColumnCount = 3
    store.select(index: 0)
    let revision = store.overviewPreviewRevealRevision
    store.openQuickPreview(presentWindow: false)
    let preview = try #require(store.quickPreviewController)
    defer { preview.requestClose() }
    #expect(preview.handleKey(try key(125)))
    #expect(store.currentIndex == 3 && store.selectedURLs == [store.assets[3].url])
    preview.session.step(1)
    #expect(store.currentIndex == 4 && store.selectedURLs == [store.assets[4].url])
    #expect(store.overviewPreviewRevealRevision == revision)
    #expect(preview.handleKey(try key(53)))
    #expect(store.currentIndex == 4 && store.overviewPreviewRevealRevision == revision + 1)
  }

  @Test("행 이동·RTL·경계·반복 이동은 현재 목록 순서를 따른다")
  func gridDirectionsAndEdges() {
    let assets = (0..<8).map { ImageAsset(url: URL(fileURLWithPath: "/preview/\($0).png"), byteCount: 1, modificationDate: .distantPast) }
    let session = QuickPreviewSession(assets: assets, index: 2, columns: 3, rightToLeft: false, wraps: false)
    session.navigate(.down); #expect(session.index == 5)
    session.navigate(.down); #expect(session.index == 7)
    session.navigate(.down); #expect(session.index == 7)
    session.navigate(.right); #expect(session.index == 7)
    session.navigate(.up); #expect(session.index == 4)
    session.navigate(.left); #expect(session.index == 3)
    let rtl = QuickPreviewSession(assets: assets, index: 0, columns: 3, rightToLeft: true, wraps: true)
    rtl.navigate(.left); #expect(rtl.index == 1)
    rtl.navigate(.right); #expect(rtl.index == 0)
    rtl.navigate(.right); #expect(rtl.index == 7)
    rtl.step(-1); #expect(rtl.index == 6)
    let empty = QuickPreviewSession(assets: [], index: 9, columns: 0, rightToLeft: false, wraps: true)
    empty.navigate(.down); #expect(empty.asset == nil)
    var layout = ViewerFrameLayoutConfiguration(count: 4)
    layout.rows[0].slots = [2, 0]; layout.rows[1].slots = [3, 1]
    let swapped = QuickPreviewSession(assets: assets, index: 0, columns: 2, rightToLeft: false,
      wraps: false, viewerLayout: layout)
    swapped.navigate(.left); #expect(swapped.index == 2)
    swapped.navigate(.down); #expect(swapped.index == 3)
    swapped.navigate(.right); #expect(swapped.index == 1)
    swapped.navigate(.up); #expect(swapped.index == 0)
  }

  @Test("재배치한 페이지의 행 경계와 앞뒤 페이지를 시각 순서로 왕복한다", arguments: [false, true])
  func reorderedPageRoundTrip(wraps: Bool) {
    let assets = (0..<8).map { ImageAsset(url: URL(fileURLWithPath: "/preview/\($0).png"), byteCount: 1, modificationDate: nil) }
    var layout = ViewerFrameLayoutConfiguration(count: 4)
    layout.rows[0].slots = [2, 0]
    layout.rows[1].slots = [3, 1]
    for start in [0, 2, 4] {
      var order = Array(assets.indices)
      order.replaceSubrange(start..<(start + 4), with: [start + 2, start, start + 3, start + 1])
      let session = QuickPreviewSession(assets: assets, index: order[0], columns: 2,
        rightToLeft: false, wraps: wraps, viewerLayout: layout, sourcePageStart: start)
      for expected in order.dropFirst() {
        session.navigate(.right)
        #expect(session.index == expected)
      }
      session.navigate(.right)
      #expect(session.index == (wraps ? order.first : order.last))
      if wraps { session.navigate(.left); #expect(session.index == order.last) }
      for expected in order.dropLast().reversed() {
        session.navigate(.left)
        #expect(session.index == expected)
      }
      session.navigate(.left)
      #expect(session.index == (wraps ? order.last : order.first))
    }
  }

  @Test("작업 중에는 열지 않고 설정 OFF는 기존 Space를 복구한다")
  func preferencesAndGuards() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = try await fixture.open()
    #expect(store.spaceQuickPreviewEnabled)
    store.alert = ViewerAlert(title: "test", message: "test")
    #expect(!store.canOpenQuickPreview)
    store.openQuickPreview(presentWindow: false); #expect(store.quickPreviewController == nil)
    store.alert = nil
    store.presentationMode = .map; #expect(!store.canOpenQuickPreview)
    store.presentationMode = .overview
    for _ in 0..<300 where store.isLoading || store.isFiltering { try await Task.sleep(for: .milliseconds(10)) }
    try #require(store.canOpenQuickPreview)
    let drag = try #require(store.beginOverviewSelection(modifiers: []))
    #expect(!store.canOpenQuickPreview)
    store.finishOverviewSelection(drag)
    store.openQuickPreview(presentWindow: false)
    #expect(store.quickPreviewController != nil)
    store.spaceQuickPreviewEnabled = false
    #expect(store.quickPreviewController == nil)
    #expect(!fixture.store().spaceQuickPreviewEnabled)
    store.handleViewerSpaceTap()
    #expect(store.presentationMode == .viewer && store.imagesPerPage == 1)
    #expect(store.quickPreviewController == nil)
    store.handleViewerSpaceTap(); #expect(store.isFocusMode)
    store.spaceQuickPreviewEnabled = true
    #expect(fixture.store().spaceQuickPreviewEnabled)
  }

  @Test("반복 키로 한 번만 닫고 수정키를 보존하며 목록 변경 후 창을 정리한다")
  func cleanupAndKeyRepeats() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = try await fixture.open()
    store.openQuickPreview(presentWindow: false)
    let controller = try #require(store.quickPreviewController)
    #expect(!controller.handleKey(try key(124, modifiers: .command)))
    #expect(controller.handleKey(try key(49)))
    #expect(controller.handleKey(try key(49, repeatKey: true)))
    #expect(store.quickPreviewController === controller)
    #expect(controller.handleKey(try key(49, type: .keyUp)))
    #expect(!controller.handleKey(try key(49, type: .keyUp)))
    #expect(store.quickPreviewController == nil)
    store.openQuickPreview(presentWindow: false)
    let second = try #require(store.quickPreviewController)
    store.presentationMode = .map
    for _ in 0..<30 where store.quickPreviewController != nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(store.quickPreviewController == nil && second.window?.contentView == nil)
  }

  @Test("실제 별도 창에서 Space·방향키·닫기 버튼·설정 OFF를 확인한다",
    .enabled(if: ProcessInfo.processInfo.environment["IMAGEVIEWER_QUICK_PREVIEW_NATIVE"] == "1"))
  func nativePanelLifecycle() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = try await fixture.open()
    let previousPolicy = NSApp.activationPolicy()
    _ = NSApp.setActivationPolicy(.regular)
    defer { _ = NSApp.setActivationPolicy(previousPolicy) }
    store.handleViewerSpaceTap()
    let controller = try #require(store.quickPreviewController)
    defer { controller.requestClose() }
    #expect(controller.window?.isVisible == true)
    #expect(controller.window?.canBecomeKey == true && controller.window?.canBecomeMain == false)
    let initial = controller.session.index
    #expect(controller.handleKey(try key(124)))
    #expect(controller.session.index == initial + 1)
    #expect(controller.handleKey(try key(53)))
    #expect(store.quickPreviewController == nil)
    store.handleViewerSpaceTap()
    let second = try #require(store.quickPreviewController)
    second.window?.performClose(nil)
    #expect(store.quickPreviewController == nil && second.window?.contentView == nil)
    store.handleViewerSpaceTap()
    store.spaceQuickPreviewEnabled = false
    #expect(store.quickPreviewController == nil)
  }

  private func key(_ code: UInt16, type: NSEvent.EventType = .keyDown,
    modifiers: NSEvent.ModifierFlags = [], repeatKey: Bool = false) throws -> NSEvent {
    try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
      characters: code == 49 ? " " : "", charactersIgnoringModifiers: code == 49 ? " " : "",
      isARepeat: repeatKey, keyCode: code))
  }

  @MainActor
  private struct Fixture {
    let root: URL
    let defaults: UserDefaults
    let suite = "QuickPreview.\(UUID())"
    init() throws {
      _ = NSApplication.shared
      root = FileManager.default.temporaryDirectory.appendingPathComponent("QuickPreview-\(UUID())")
      defaults = UserDefaults(suiteName: suite)!
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII="))
      for index in 0..<10 { try png.write(to: root.appendingPathComponent("\(index).png")) }
    }
    func store() -> AppStore { AppStore(defaults: defaults, monitorsSystemResources: false, thumbnailDiskCache: nil) }
    func open() async throws -> AppStore {
      let store = store()
      store.open(urls: [root])
      for _ in 0..<300 where store.isLoading || store.isFiltering { try await Task.sleep(for: .milliseconds(10)) }
      try #require(store.assets.count == 10 && store.alert == nil)
      return store
    }
    func clean() { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
  }
}
