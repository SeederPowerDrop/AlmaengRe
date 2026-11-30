import Foundation
import Combine

enum SelectedFilesPreviewMode: String, CaseIterable, Identifiable {
  case gallery, list, details
  var id: Self { self }
  var title: String { FileOperationsL10n.text("preview." + rawValue) }
  var symbol: String {
    switch self { case .gallery: "square.grid.2x2"; case .list: "list.bullet"; case .details: "list.bullet.rectangle" }
  }
}

enum SelectedFilesPreviewSort: String, CaseIterable, Identifiable, Sendable {
  case name, modified, created, size, kind
  var id: Self { self }
  var title: String { FileOperationsL10n.text("preview." + rawValue) }
}

struct SelectedFilesPreviewOrdering: Equatable {
  var field: SelectedFilesPreviewSort
  var ascending: Bool
}

/// Display order never mutates the frozen operation request or its destination
/// name plan. Sorting uses the captured file fields, with no per-row disk reads.
@MainActor
final class SelectedFilesPreviewCatalog: ObservableObject {
  let assets: [ImageAsset]
  let assetsByID: [URL: ImageAsset]
  @Published private(set) var orderedAssets: [ImageAsset]
  private var generation = UUID()

  init(assets: [ImageAsset]) {
    self.assets = assets
    assetsByID = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    orderedAssets = assets
  }

  func sort(_ ordering: SelectedFilesPreviewOrdering) async {
    let token = UUID()
    generation = token
    let assets = assets
    let worker = Task.detached(priority: .userInitiated) {
      try Self.sorted(assets, by: ordering.field, ascending: ordering.ascending)
    }
    do {
      let result = try await withTaskCancellationHandler { try await worker.value }
        onCancel: { worker.cancel() }
      guard !Task.isCancelled, token == generation else { return }
      orderedAssets = result
    } catch { /* A dismissed sheet or newer ordering supersedes this work. */ }
  }

  nonisolated static func sorted(_ assets: [ImageAsset], by field: SelectedFilesPreviewSort,
    ascending: Bool) throws -> [ImageAsset] {
    try assets.sorted { a, b in
      try Task.checkCancellation()
      var order: ComparisonResult
      switch field {
      case .name: order = a.filename.localizedStandardCompare(b.filename)
      case .kind: order = a.fileExtension.localizedStandardCompare(b.fileExtension)
      case .size:
        if (a.byteCount == nil) != (b.byteCount == nil) { return a.byteCount != nil }
        order = compare(a.byteCount ?? 0, b.byteCount ?? 0)
      case .modified, .created:
        let lhs = field == .modified ? a.modificationDate : a.creationDate
        let rhs = field == .modified ? b.modificationDate : b.creationDate
        if (lhs == nil) != (rhs == nil) { return lhs != nil }
        order = compare(lhs ?? .distantPast, rhs ?? .distantPast)
      }
      if order == .orderedSame { order = a.filename.localizedStandardCompare(b.filename) }
      if order == .orderedSame { order = a.id.absoluteString.compare(b.id.absoluteString) }
      return ascending ? order == .orderedAscending : order == .orderedDescending
    }
  }

  nonisolated private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
    a == b ? .orderedSame : a < b ? .orderedAscending : .orderedDescending
  }
}
