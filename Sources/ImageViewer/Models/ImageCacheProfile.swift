import Foundation

/// A retained-pixel budget, independent of CPU concurrency and image quality.
enum ImageCacheProfile: String, CaseIterable, Identifiable, Sendable {
  case light, standard, raw
  var id: Self { self }
  var title: String { L10n.text("cache.profile.\(rawValue)") }
  var detail: String { L10n.text("cache.profile.detail.\(rawValue)") }
  var engineTag: UInt32 {
    switch self {
    case .standard: 0
    case .light: 1
    case .raw: 2
    }
  }
}
