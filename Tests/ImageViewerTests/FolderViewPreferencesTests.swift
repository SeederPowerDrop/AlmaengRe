import Foundation
import Testing

@testable import ImageViewer

@Suite("폴더별 정렬과 선택적 필터 복원", .serialized)
@MainActor
struct FolderViewPreferencesTests {
  @Test("폴더를 왕복하고 새 앱에서 열어도 각 정렬과 필터를 복원한다")
  func roundTripAndRelaunch() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = fixture.store()
    store.openFolderFromTree(fixture.a)
    try await wait(store)
    store.libraryQuery.sort = .nameDescending
    store.libraryQuery.fileExtensions = ["png"]
    store.libraryQuery.searchFilters.minimumBytes = 1
    store.photoMarkFilter = PhotoMarkFilter(unmarkedOnly: true)
    try await wait(store)
    store.openFolderFromTree(fixture.b)
    try await wait(store)
    #expect(store.libraryQuery.sort == .nameAscending)
    #expect(store.libraryQuery.fileExtensions.isEmpty && !store.libraryQuery.searchFilters.isActive)
    #expect(!store.photoMarkFilter.isActive)
    store.libraryQuery.sort = .sizeLargest
    try await wait(store)
    store.openFolderFromTree(fixture.a)
    try await wait(store)
    #expect(store.libraryQuery.sort == .nameDescending)
    #expect(store.assets.map(\.filename) == ["03.png", "02.png", "01.png"])
    #expect(store.libraryQuery.fileExtensions == ["png"])
    #expect(store.libraryQuery.searchFilters.minimumBytes == 1 && store.photoMarkFilter.unmarkedOnly)
    let fresh = fixture.store()
    fresh.open(urls: [fixture.b])
    try await wait(fresh)
    #expect(fresh.libraryQuery.sort == .sizeLargest)
    fresh.open(urls: [fixture.a])
    try await wait(fresh)
    #expect(fresh.libraryQuery.sort == .nameDescending && fresh.photoMarkFilter.unmarkedOnly)
  }

  @Test("필터 복원 스위치는 독립적이며 꺼도 저장된 필터와 정렬은 보존한다")
  func optionalFilters() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = fixture.store()
    store.open(urls: [fixture.a])
    try await wait(store)
    store.libraryQuery.sort = .nameDescending
    store.libraryQuery.formats = [.png]
    store.libraryQuery.mediaKind = .images
    store.libraryQuery.searchFilters.minimumBytes = 1
    store.photoMarkFilter = PhotoMarkFilter(unmarkedOnly: true)
    try await wait(store)
    store.restoresFolderFormats = false
    store.restoresFolderSearch = false
    store.restoresFolderMarks = false
    store.openFolderFromTree(fixture.b)
    try await wait(store)
    store.openFolderFromTree(fixture.a)
    try await wait(store)
    #expect(store.libraryQuery.sort == .nameDescending)
    #expect(store.libraryQuery.formats.isEmpty && store.libraryQuery.mediaKind == .all)
    #expect(!store.libraryQuery.searchFilters.isActive && !store.photoMarkFilter.isActive)
    store.restoresFolderFormats = true
    store.openFolderFromTree(fixture.a)
    try await wait(store)
    #expect(store.libraryQuery.formats == [.png] && store.libraryQuery.mediaKind == .images)
    #expect(!store.libraryQuery.searchFilters.isActive && !store.photoMarkFilter.isActive)
    store.restoresFolderSearch = true
    store.restoresFolderMarks = true
    store.showHome()
    store.open(urls: [fixture.a])
    try await wait(store)
    #expect(store.libraryQuery.searchFilters.minimumBytes == 1 && store.photoMarkFilter.unmarkedOnly)
    #expect(fixture.store().restoresFolderFormats)
  }

  @Test("최근 폴더도 저장한 정렬을 사용하고 열기 실패는 현재 설정을 보존한다")
  func recentAndFailedOpen() async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    let store = fixture.store()
    store.open(urls: [fixture.a])
    try await wait(store)
    store.libraryQuery.sort = .nameDescending
    try await wait(store)
    let recent = try #require(store.recentPhotos.folders.first)
    store.open(urls: [fixture.b])
    try await wait(store)
    await store.openRecentFolder(recent)
    #expect(store.libraryQuery.sort == .nameDescending)
    #expect(store.assets.first?.filename == "03.png")
    store.open(urls: [fixture.root.appendingPathComponent("missing")])
    try await wait(store)
    #expect(store.libraryQuery.sort == .nameDescending && store.currentFolderURL == fixture.a)
  }

  private func wait(_ store: AppStore) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while (store.isLoading || store.isFiltering), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(!store.isLoading && !store.isFiltering)
  }

  private struct Fixture {
    let suite = "FolderViewPreferencesTests.\(UUID())"
    let defaults: UserDefaults
    let root: URL
    var a: URL { root.appendingPathComponent("A", isDirectory: true) }
    var b: URL { root.appendingPathComponent("B", isDirectory: true) }
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
      let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII=")!
      for folder in [a, b] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["01.png", "02.png", "03.png"] { try png.write(to: folder.appendingPathComponent(name)) }
      }
    }
    @MainActor func store() -> AppStore { AppStore(defaults: defaults, monitorsSystemResources: false, thumbnailDiskCache: nil) }
    func clean() { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
  }
}
