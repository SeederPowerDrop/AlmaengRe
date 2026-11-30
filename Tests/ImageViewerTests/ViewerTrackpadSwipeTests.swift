import AppKit
import Testing

@testable import ImageViewer

@Suite("단일보기 트랙패드 정보 제스처")
@MainActor
struct ViewerTrackpadSwipeTests {
  @Test("다중보기 스마트 탭은 배율·이동만 맞추고 파일 선택·페이지·프레임 배치를 보존한다")
  func smartMagnifyFitsMultipleImages() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("MultiSmartFit-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII="))
    for index in 1...10 { try png.write(to: root.appendingPathComponent(String(format: "%02d.png", index))) }
    try Data([0]).write(to: root.appendingPathComponent("00-clip.mp4"))
    let suite = "MultiSmartFit.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppStore(defaults: defaults, monitorsSystemResources: false,
      photoMarkDatabaseURL: root.appendingPathComponent("marks.sqlite"), thumbnailDiskCache: nil)
    store.open(urls: [root])
    for _ in 0..<500 where store.isLoading { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!store.isLoading && store.assets.count == 11)
    try #require(store.assets.first?.isVideo == true)
    store.select(index: 1)
    store.selectAllAssets()
    let monitor = InputEventMonitor.Coordinator(onKeyDown: { _ in false },
      onPointerPan: { _, _ in false }, onHorizontalSwipe: { _ in },
      onSmartMagnify: { store.fitViewerImageWithSmartMagnify() })
    defer { monitor.stopMonitoring() }
    for count in [2, 4, 10] {
      store.setImagesPerPage(count)
      store.frameLayout.swap(0, with: count - 1, count: count)
      let layout = store.frameLayout.configuration(for: count)
      let selection = store.selectedURLs
      let files = store.visibleAssets.map(\.id)
      let page = store.pageStartIndex
      let current = store.currentAsset?.id
      let revision = store.libraryRevision
      for zoom in [CGFloat(0.5), 2.5] {
        store.zoom = zoom
        store.panOffset = CGSize(width: 45, height: -30)
        #expect(monitor.handleSmartMagnify())
        #expect(store.zoom == 1 && store.panOffset == .zero && store.baseScaleMode == .fit)
        #expect(store.imagesPerPage == count && store.pageStartIndex == page)
        #expect(store.selectedURLs == selection && store.currentAsset?.id == current)
        #expect(store.visibleAssets.map(\.id) == files && store.libraryRevision == revision)
        #expect(store.frameLayout.configuration(for: count) == layout)
        #expect(!monitor.handleSmartMagnify())
      }
      store.zoom = 2
      store.frameLayout.isEditing = true
      #expect(!monitor.handleSmartMagnify() && store.zoom == 2)
      store.frameLayout.isEditing = false
      store.batchSheet = .export
      #expect(!monitor.handleSmartMagnify() && store.zoom == 2)
      store.batchSheet = nil
    }
    // A video can hold keyboard focus while photos in the same page are zoomed.
    store.setImagesPerPage(2)
    store.select(index: 0)
    try #require(store.visibleAssets.contains { !$0.isPlaybackMedia })
    store.zoom = 2
    #expect(monitor.handleSmartMagnify() && store.zoom == 1)
    store.setImagesPerPage(1)
    store.zoom = 2
    #expect(!monitor.handleSmartMagnify() && store.zoom == 2)
  }

  @Test("위로 쓸기는 스크롤 반전 설정과 무관하게 한 번만 정보를 연다", arguments: [false, true])
  func physicalUp(inverted: Bool) {
    var state = ViewerTrackpadSwipeState()
    let y: CGFloat = inverted ? -40 : 40
    #expect(state.update(delta: CGSize(width: 2, height: y), phase: .began,
      momentumPhase: [], inverted: inverted, allowsVertical: true) == nil)
    #expect(state.update(delta: CGSize(width: 2, height: y), phase: .changed,
      momentumPhase: [], inverted: inverted, allowsVertical: true) == .showInformation)
    #expect(state.update(delta: CGSize(width: 0, height: y * 3), phase: .changed,
      momentumPhase: [], inverted: inverted, allowsVertical: true) == nil)
    _ = state.update(delta: .zero, phase: .ended, momentumPhase: [], inverted: inverted, allowsVertical: true)
    #expect(state.update(delta: CGSize(width: 0, height: y * 3), phase: [],
      momentumPhase: .began, inverted: inverted, allowsVertical: true) == nil)
    #expect(state.update(delta: CGSize(width: 0, height: -y * 3), phase: .began,
      momentumPhase: [], inverted: inverted, allowsVertical: true) == .hideInformation)
  }

  @Test("수평 넘기기·취소·짧은 움직임은 정보 패널을 열지 않는다")
  func axisAndCancellation() {
    var state = ViewerTrackpadSwipeState()
    #expect(state.update(delta: CGSize(width: -80, height: 3), phase: .began,
      momentumPhase: [], inverted: false, allowsVertical: true) == .horizontal(-80))
    #expect(state.update(delta: CGSize(width: 0, height: 120), phase: .changed,
      momentumPhase: [], inverted: false, allowsVertical: true) == nil)
    #expect(state.update(delta: CGSize(width: 0, height: 30), phase: .began,
      momentumPhase: [], inverted: false, allowsVertical: true) == nil)
    #expect(state.update(delta: CGSize(width: 0, height: 80), phase: .cancelled,
      momentumPhase: [], inverted: false, allowsVertical: true) == nil)
    #expect(state.update(delta: CGSize(width: 0, height: 80), phase: .began,
      momentumPhase: [], inverted: false, allowsVertical: false) == nil)
    #expect(state.update(delta: CGSize(width: 0, height: 80), phase: [],
      momentumPhase: [], inverted: false, allowsVertical: true) == nil)
  }

  @Test("확대한 사진 이동·일반 마우스 휠·수정키는 정보 제스처보다 우선한다")
  func inputRouting() {
    var pans = 0, opened = 0, closed = 0
    var panEnabled = true
    let monitor = InputEventMonitor.Coordinator(onKeyDown: { _ in false },
      onPointerPan: { _, _ in pans += 1; return panEnabled }, onHorizontalSwipe: { _ in },
      canShowInformation: { true }, onShowInformation: { opened += 1 },
      onHideInformation: { closed += 1; return true })
    defer { monitor.stopMonitoring() }
    #expect(monitor.handleScroll(delta: CGSize(width: 0, height: 90), phase: .began,
      momentumPhase: [], precise: true, inverted: false))
    #expect(pans == 1 && opened == 0)
    panEnabled = false
    #expect(!monitor.handleScroll(delta: CGSize(width: 0, height: 90), phase: .began,
      momentumPhase: [], precise: false, inverted: false))
    #expect(!monitor.handleScroll(delta: CGSize(width: 0, height: 90), phase: .began,
      momentumPhase: [], precise: true, inverted: false, modifiers: .command))
    #expect(opened == 0)
    #expect(monitor.handleScroll(delta: CGSize(width: 0, height: 90), phase: .began,
      momentumPhase: [], precise: true, inverted: false))
    #expect(opened == 1)
    #expect(monitor.handleScroll(delta: CGSize(width: 0, height: -90), phase: .began,
      momentumPhase: [], precise: true, inverted: false))
    #expect(closed == 1)
    #expect(!monitor.handleScroll(delta: CGSize(width: 0, height: -90), phase: [],
      momentumPhase: .changed, precise: true, inverted: false))
    #expect(closed == 1)
  }

  @Test("정보 열기는 단일보기에서만 동작하며 반복해도 닫히지 않는다")
  func informationPanelGuards() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("SwipeInfo-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII="))
    for name in ["a.png", "b.png"] { try png.write(to: root.appendingPathComponent(name)) }
    let suite = "ViewerTrackpadSwipe.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppStore(defaults: defaults, monitorsSystemResources: false,
      photoMarkDatabaseURL: root.appendingPathComponent("marks.sqlite"), thumbnailDiskCache: nil)
    #expect(!store.canShowViewerInformationWithSwipe)
    store.open(urls: [root])
    for _ in 0..<500 where store.isLoading { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!store.isLoading && store.assets.count == 2)
    store.setImagesPerPage(1)
    store.showViewerInformationWithSwipe()
    #expect(store.inspectorPanel == .information)
    store.showViewerInformationWithSwipe()
    #expect(store.inspectorPanel == .information)
    #expect(store.hideViewerInformationWithSwipe() && store.inspectorPanel == nil)
    #expect(!store.hideViewerInformationWithSwipe())
    store.inspectorPanel = .editing
    #expect(!store.hideViewerInformationWithSwipe() && store.inspectorPanel == .editing)
    store.showViewerInformationWithSwipe()
    #expect(store.inspectorPanel == .information)
    store.setImagesPerPage(2)
    #expect(!store.canShowViewerInformationWithSwipe)
    store.setImagesPerPage(1)
    store.presentationMode = .overview
    #expect(!store.canShowViewerInformationWithSwipe)
    store.presentationMode = .viewer
    store.batchSheet = .export
    #expect(!store.canShowViewerInformationWithSwipe)
    store.batchSheet = nil
    let monitor = InputEventMonitor.Coordinator(onKeyDown: { _ in false },
      onPointerPan: { _, _ in false }, onHorizontalSwipe: { _ in },
      onSmartMagnify: { store.fitViewerImageWithSmartMagnify() })
    defer { monitor.stopMonitoring() }
    for scale in [BaseScaleMode.fit, .actualPixels] {
      store.setScaleMode(scale)
      store.zoom = scale == .fit ? 0.5 : 2
      store.panOffset = CGSize(width: 20, height: 30)
      #expect(!monitor.handleSmartMagnify(modifiers: .command))
      #expect(monitor.handleSmartMagnify())
      #expect(store.zoom == 1 && store.baseScaleMode == .fit && store.panOffset == .zero)
      #expect(!monitor.handleSmartMagnify())
    }
    store.zoom = 2
    store.batchSheet = .export
    #expect(!monitor.handleSmartMagnify() && store.zoom == 2)
    store.batchSheet = nil
    store.presentationMode = .overview
    #expect(!monitor.handleSmartMagnify())
    store.presentationMode = .viewer
    store.isFocusMode = true
    #expect(!store.canShowViewerInformationWithSwipe)
    #expect(monitor.handleSmartMagnify() && store.zoom == 1)
  }
}
