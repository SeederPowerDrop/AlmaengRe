import Combine
import Foundation

/// A copy-on-write snapshot of the visible collection. The controller can
/// follow this navigation in the overview without replacing the collection.
@MainActor
final class QuickPreviewSession: ObservableObject {
  let assets: [ImageAsset]
  let columns: Int
  let rightToLeft: Bool
  let wraps: Bool
  private let viewerLayout: ViewerFrameLayoutConfiguration?
  private let sourcePageStart: Int
  private let viewport: CGSize?
  @Published private(set) var index: Int
  @Published var isActive = true

  init(assets: [ImageAsset], index: Int, columns: Int, rightToLeft: Bool, wraps: Bool,
    viewerLayout: ViewerFrameLayoutConfiguration? = nil, sourcePageStart: Int = 0, viewport: CGSize? = nil) {
    self.assets = assets
    self.index = min(max(0, index), max(0, assets.count - 1))
    self.columns = max(1, columns)
    self.rightToLeft = rightToLeft
    self.wraps = wraps
    self.viewerLayout = viewerLayout
    self.sourcePageStart = sourcePageStart
    self.viewport = viewport
  }

  var asset: ImageAsset? { assets.indices.contains(index) ? assets[index] : nil }

  /// Borrow existing previews first. The shared prefetch path supplies its quiet
  /// interval, cancellation, memory-pressure gate and low-priority decode budget.
  func prefetchNeighbors(using pipeline: ThumbnailPipeline) async {
    let plan = ViewerPrefetchPlan(assetCount: assets.count, pageStartIndex: index, imagesPerPage: 1)
    var missing: [ImageAsset] = []
    for index in plan.indices {
      guard !Task.isCancelled else { return }
      let asset = assets[index]
      if !asset.isPlaybackMedia,
        await pipeline.cachedMemoryPreview(for: asset, maxPixelSize: 512) == nil {
        missing.append(asset)
      }
    }
    guard !Task.isCancelled else { return }
    await pipeline.prefetch(assets: missing, maxPixelSize: 512, usesBrowsingPreview: true)
  }

  func step(_ offset: Int) {
    index = OverviewGridNavigation.target(from: index, offset: offset,
      count: assets.count, wraps: wraps)
  }

  func navigate(_ direction: ViewerSelectionDirection) {
    guard !assets.isEmpty else { return }
    switch direction {
    case .left, .right:
      let offset = ((direction == .right) != rightToLeft) ? 1 : -1
      guard let layout = viewerLayout else { step(offset); return }
      // Only the source page is rearranged. Navigate its visual positions in the
      // full collection so crossing a row or re-entering the page is reversible.
      let slots = layout.visualSlots
      let position = slots.firstIndex(of: index - sourcePageStart).map { sourcePageStart + $0 } ?? index
      let next = OverviewGridNavigation.target(from: position, offset: offset,
        count: assets.count, wraps: wraps)
      let localPosition = next - sourcePageStart
      index = slots.indices.contains(localPosition) ? sourcePageStart + slots[localPosition] : next
    case .up, .down:
      let rowOffset = direction == .up ? -1 : 1
      let slot = index - sourcePageStart
      if let layout = viewerLayout, (0..<layout.count).contains(slot) {
        index = sourcePageStart + layout.rowTarget(from: slot, direction: rowOffset, in: viewport)
      } else {
        index = GridRowNavigation.target(from: index, direction: rowOffset, count: assets.count, columns: columns)
      }
    }
  }
}
