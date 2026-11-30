import Foundation
import Testing

@testable import ImageViewer

@Suite("선택 파일 작업 미리보기 정렬")
struct SelectedFilesPreviewTests {
  private var assets: [ImageAsset] {
    [ImageAsset(url: URL(fileURLWithPath: "/missing-preview-source/photo10.dng"), byteCount: 300,
      modificationDate: Date(timeIntervalSince1970: 30), creationDate: Date(timeIntervalSince1970: 1)),
     ImageAsset(url: URL(fileURLWithPath: "/missing-preview-source/photo2.png"), byteCount: 100,
      modificationDate: Date(timeIntervalSince1970: 10), creationDate: Date(timeIntervalSince1970: 3)),
     ImageAsset(url: URL(fileURLWithPath: "/missing-preview-source/photo3.jpg"), byteCount: 200,
      modificationDate: Date(timeIntervalSince1970: 20), creationDate: Date(timeIntervalSince1970: 2)),
     ImageAsset(url: URL(fileURLWithPath: "/missing-preview-source/unknown.jpg"), byteCount: nil, modificationDate: nil)]
  }

  @Test("이름·날짜·용량·종류를 파일 읽기 없이 정렬하고 없는 값은 뒤에 둔다")
  func sortCapturedFields() throws {
    let source = assets
    #expect(try SelectedFilesPreviewCatalog.sorted(source, by: .name, ascending: true).map(\.filename)
      == ["photo2.png", "photo3.jpg", "photo10.dng", "unknown.jpg"])
    for field in [SelectedFilesPreviewSort.modified, .size] {
      #expect(try SelectedFilesPreviewCatalog.sorted(source, by: field, ascending: true).map(\.byteCount)
        == [100, 200, 300, nil])
      #expect(try SelectedFilesPreviewCatalog.sorted(source, by: field, ascending: false).map(\.byteCount)
        == [300, 200, 100, nil])
    }
    #expect(try SelectedFilesPreviewCatalog.sorted(source, by: .created, ascending: true).map(\.byteCount)
      == [300, 200, 100, nil])
    #expect(try SelectedFilesPreviewCatalog.sorted(source, by: .kind, ascending: true).map(\.fileExtension)
      == ["dng", "jpg", "jpg", "png"])
  }

  @Test("보기 정렬을 바꿔도 캡처한 작업 대상과 원래 순서는 보존된다")
  @MainActor func requestIsIndependentOfPreviewOrder() async {
    let request = BatchFileOperationRequest(operation: .move, assets: assets)
    let ids = request.assets.map(\.id)
    let model = SelectedFilesPreviewCatalog(assets: request.assets)
    await model.sort(SelectedFilesPreviewOrdering(field: .size, ascending: true))
    #expect(model.orderedAssets.first?.byteCount == 100)
    await model.sort(SelectedFilesPreviewOrdering(field: .modified, ascending: false))
    #expect(model.orderedAssets.first?.byteCount == 300)
    #expect(request.assets.map(\.id) == ids && model.assets.map(\.id) == ids)
    #expect(Set(model.orderedAssets.map(\.id)) == Set(ids))
    #expect(model.assetsByID[ids[1]] == request.assets[1])
  }

  @Test("새 미리보기 문구는 모든 언어에서 같은 키와 번역을 갖는다", arguments: L10n.supportedLocalizations)
  func translations(language: String) {
    #expect(FileOperationsL10n.keys(localeIdentifier: language) == FileOperationsL10n.keys(localeIdentifier: "ko"))
    for mode in SelectedFilesPreviewMode.allCases {
      #expect(FileOperationsL10n.text("preview." + mode.rawValue, localeIdentifier: language) != "preview." + mode.rawValue)
    }
    for field in SelectedFilesPreviewSort.allCases {
      #expect(FileOperationsL10n.text("preview." + field.rawValue, localeIdentifier: language) != "preview." + field.rawValue)
    }
  }
}
