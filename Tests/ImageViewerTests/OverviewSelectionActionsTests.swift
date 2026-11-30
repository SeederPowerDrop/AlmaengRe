import AppKit
import SwiftUI
import Testing

@testable import ImageViewer

@Suite("다중 선택에서만 나타나는 몽땅보기 작업", .serialized)
@MainActor
struct OverviewSelectionActionsTests {
  @Test("0·1개 선택은 공간을 차지하지 않고 2개부터 작업 메뉴가 나타난다")
  func contextualVisibilityAndViewerReturn() async throws {
    _ = NSApplication.shared
    let suite = "OverviewSelectionActionsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
    let qoi = Data([0x71, 0x6f, 0x69, 0x66, 0, 0, 0, 1, 0, 0, 0, 1, 3, 0,
      0xfe, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
    for index in 1...3 { try qoi.write(to: folder.appendingPathComponent("photo\(index).qoi")) }
    let store = AppStore(defaults: defaults, monitorsSystemResources: false, thumbnailDiskCache: nil)
    store.open(urls: [folder])
    for _ in 0..<500 where store.isLoading { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!store.isLoading && store.assets.count == 3)
    store.returnToOverview()
    let host = NSHostingView(rootView: OverviewSelectionActions(store: store).frame(width: 660))
    for count in [0, 1, 2, 3, 1, 0, 2] {
      store.clearSelection()
      for index in 0..<count { store.selectForBatch(index: index, modifiers: .command) }
      try await Task.sleep(for: .milliseconds(30))
      host.layoutSubtreeIfNeeded()
      #expect(store.showsOverviewSelectionActions == (count > 1))
      #expect(count > 1 ? host.fittingSize.height > 20 : host.fittingSize.height == 0)
    }
    let selected = store.selectedURLs
    let visibleDrag = try #require(store.beginOverviewSelection(modifiers: []))
    store.updateOverviewSelection(visibleDrag, hits: [])
    #expect(store.showsOverviewSelectionActions && store.selectedURLs.isEmpty)
    store.finishOverviewSelection(visibleDrag)
    #expect(!store.showsOverviewSelectionActions)
    let hiddenDrag = try #require(store.beginOverviewSelection(modifiers: []))
    store.updateOverviewSelection(hiddenDrag, hits: selected)
    #expect(!store.showsOverviewSelectionActions && store.selectedURLs == selected)
    store.finishOverviewSelection(hiddenDrag)
    #expect(store.showsOverviewSelectionActions)
    store.viewSelectedFiles(together: true)
    #expect(!store.showsOverviewSelectionActions && store.presentationMode == .viewer)
    #expect(store.imagesPerPage == 2 && Set(store.visibleAssets.map(\.url)) == selected)
    store.returnToOverview()
    #expect(store.showsOverviewSelectionActions && store.selectedURLs == selected && store.assets.count == 3)
    store.libraryQuery.searchText = "photo1"
    for _ in 0..<500 where store.isFiltering { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!store.showsOverviewSelectionActions && store.selectedURLs.count == 1)
  }
}
