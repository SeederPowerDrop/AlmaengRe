import Foundation
import Testing

@testable import ImageViewer

@Suite("대량 목록의 선택 조회")
struct AssetURLIndexTests {
  @Test("필터 변경 뒤 남은 선택과 첫 위치가 목록 전체를 대조한 결과와 일치한다")
  func restoresSelectionAcrossLibrarySizes() {
    for count in [0, 1, 17, 311, 2_057] {
      let assets = (0..<count).map { index in
        ImageAsset(url: URL(fileURLWithPath: "/fixture/\(index / 2).jpg"),
          byteCount: nil, modificationDate: nil)
      }.reversed()
      let ordered = Array(assets)
      let allURLs = Set(ordered.map(\.url))
      let missing = URL(fileURLWithPath: "/fixture/missing.jpg")
      let sparse = Set(ordered.prefix(3).map(\.url))
      for selection in [Set<URL>(), [missing], sparse, sparse.union([missing]), allURLs] {
        let expected = allURLs.intersection(selection)
        let restored = AssetURLIndex.retainedSelection(selection, in: ordered)
        #expect(restored.urls == expected)
        #expect(restored.anchor == ordered.firstIndex { expected.contains($0.url) })
      }
    }
  }

  @Test("드문 선택과 넓은 선택 모두 원래 목록의 순서와 중복 항목을 보존한다")
  func preservesCollectionOrderAndDuplicates() {
    let assets = (0..<1_000).map { index in
      ImageAsset(url: URL(fileURLWithPath: "/index-test/\(index / 2).jpg"),
        byteCount: Int64(index), modificationDate: nil)
    }
    let index = AssetURLIndex(assets)
    let missing = URL(fileURLWithPath: "/index-test/missing.jpg")
    let sparse: Set<URL> = [assets[900].url, missing, assets[8].url]
    #expect(index.assets(matching: sparse, in: assets).map(\.byteCount) == [8, 9, 900, 901])
    #expect(index.firstIndex(for: assets[901].url) == 900)
    #expect(index.firstIndex(for: missing) == nil)
    let broad = Set(assets.map(\.url)).union([missing])
    #expect(index.assets(matching: broad, in: assets) == assets)
    #expect(index.assets(matching: [], in: assets).isEmpty)
  }
}
