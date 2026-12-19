import Foundation
import Testing

@testable import ImageViewer

@Suite("도움말 말풍선")
@MainActor
struct ViewerTipsTests {
  @Test("모든 언어에서 버튼 설명과 단축키를 두 줄 이내로 조합한다",
    arguments: L10n.supportedLocalizations)
  func localized(language: String) {
    let keys = ViewerTipKeys(bindings: Dictionary(uniqueKeysWithValues:
      ShortcutAction.allCases.map { ($0, $0.defaultBinding) }), quickPreview: true)
    for tip in ViewerTip.allCases {
      let label = tip.text(language: language)
      #expect(!label.isEmpty && label != tip.rawValue)
      let lines = keys.help(tip, language: language).components(separatedBy: "\n")
      #expect(lines.first == label && lines.count <= 2)
    }
  }

  @Test("분류가 점유한 키와 충돌한 키를 숨기고 직접 바꾼 키를 표시한다")
  func shortcuts() {
    var keys = ViewerTipKeys(bindings: [.toggleFocus: KeyBinding(key: "f")])
    #expect(keys.key(.toggleFocus) != nil)
    keys.marking = true
    for slot in PhotoMarkSlot.allCases {
      keys.bindings[.toggleFocus] = KeyBinding(key: slot.keyLabel.lowercased())
      #expect(keys.key(.toggleFocus) == nil)
    }
    let custom = KeyBinding(key: "q", modifiers: [.option])
    keys.bindings[.toggleFocus] = custom
    #expect(keys.help(.focus).contains(custom.displayText))
    keys.bindings[.zoomIn] = custom
    #expect(keys.key(.toggleFocus) == nil)
    #expect(!keys.help(.preview).contains("Space"))
    keys.quickPreview = true
    #expect(keys.help(.preview).contains("Space"))
  }

  @Test("기본으로 켜지고 앱을 다시 열어도 말풍선 설정이 유지된다")
  func preference() throws {
    let suite = "ViewerTipsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: root)
    }
    func makeStore() -> AppStore {
      AppStore(defaults: defaults, monitorsSystemResources: false,
        photoMarkDatabaseURL: root.appendingPathComponent("\(UUID()).sqlite"))
    }
    let first = makeStore()
    #expect(first.showsViewerTips)
    first.showsViewerTips = false
    let second = makeStore()
    #expect(!second.showsViewerTips)
    second.showsViewerTips = true
    #expect(makeStore().showsViewerTips)
  }
}
