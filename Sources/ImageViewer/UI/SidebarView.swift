import AppKit
import SwiftUI

/// 폴더의 이미지를 창 가장자리에 세로 또는 가로로 보여 주는 썸네일 패널입니다.
struct SidebarView: View {
  @Environment(\.layoutDirection) private var layoutDirection
  @ObservedObject var store: AppStore
  let placement: ThumbnailPanelPlacement
  var panelWidth: CGFloat = 220
  @StateObject private var visibilityGate: OverviewRefinementGate
  @State private var appliedScrollRequest: SidebarScrollRequest?
  @StateObject private var scrollGeometry = SidebarNativeScrollGeometry()
  private let observesNativeWindowVisibility: Bool
  private let onBitmapStateApplied: (@MainActor (ThumbnailBitmapStateEvent) -> Void)?

  init(store: AppStore, placement: ThumbnailPanelPlacement, panelWidth: CGFloat = 220,
    visibilityGate: OverviewRefinementGate = OverviewRefinementGate(),
    observesNativeWindowVisibility: Bool = true,
    onBitmapStateApplied: (@MainActor (ThumbnailBitmapStateEvent) -> Void)? = nil) {
    self.store = store
    self.placement = placement
    self.panelWidth = panelWidth
    _visibilityGate = StateObject(wrappedValue: visibilityGate)
    self.observesNativeWindowVisibility = observesNativeWindowVisibility
    self.onBitmapStateApplied = onBitmapStateApplied
  }

  private var focusScrollRequest: SidebarScrollRequest {
    SidebarScrollRequest(focus: OverviewFocusScrollRequest(collectionRevision: store.assetOrderRevision,
      assetID: store.currentAsset?.id), placement: placement, isRightToLeft: layoutDirection == .rightToLeft)
  }

  // A focus change only updates the two row highlights and the scroll task.
  // Keep the lazy stack, its native bridge and the folder header mounted.
  private struct PanelInputs: Equatable {
    let store: ObjectIdentifier
    let library, order: UUID
    let folder, language: String
    let placement: ThumbnailPanelPlacement
    let width: CGFloat
    let selectionCount: Int
    let rtl: Bool
  }

  var body: some View {
    let inputs = PanelInputs(store: ObjectIdentifier(store), library: store.libraryRevision,
      order: store.assetOrderRevision, folder: store.activeFolderName,
      language: L10n.languageIdentifier, placement: placement, width: panelWidth,
      selectionCount: store.selectedURLs.count, rtl: layoutDirection == .rightToLeft)
    ViewerControlSurface(inputs: inputs) { panel }.equatable()
  }

  private var panel: some View {
    Group {
      if placement.isHorizontal {
        horizontalPanel
      } else {
        verticalPanel
      }
    }
    .background(ViewerTheme.sidebar)
    .background(alignment: .topLeading) {
      // One panel-level native bridge also sees fully covered inactive windows.
      // Individual rows retain their bitmap and existing quality path on return.
      if observesNativeWindowVisibility {
        OverviewScrollMotionObserver(gate: visibilityGate)
          .frame(width: 0, height: 0)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
    }
    .onChange(of: placement) { _, _ in appliedScrollRequest = nil }
    .onDisappear {
      appliedScrollRequest = nil
      visibilityGate.stop()
      scrollGeometry.stop()
    }
  }

  private var verticalPanel: some View {
    VStack(spacing: 0) {
      folderHeader
        .viewerPadding(.horizontal, 14)
        .viewerPadding(.vertical, 15)
        .background(ViewerTheme.chromeGradient)

      Divider()

      ScrollViewReader { proxy in
        ScrollView(.vertical) {
          thumbnailCells(width: 64, height: 52)
          .background { nativeScrollAnchor() }
          .viewerPadding(8)
        }
        .background {
          SidebarFocusFollower(store: store, placement: placement) { await revealCurrent(with: proxy) }
        }
      }
    }
    .frame(width: panelWidth)
  }

  private var horizontalPanel: some View {
    HStack(spacing: 0) {
      folderHeader
        .frame(width: 160, alignment: .leading)
        .viewerPadding(.horizontal, 14)
        .frame(maxHeight: .infinity)
        .background(ViewerTheme.chromeGradient)

      Divider()

      ScrollViewReader { proxy in
        ScrollView(.horizontal) {
          thumbnailCells(width: 88, height: 58)
          .background { nativeScrollAnchor() }
          .viewerPadding(.horizontal, 10)
          .viewerPadding(.vertical, 8)
        }
        .background {
          SidebarFocusFollower(store: store, placement: placement) { await revealCurrent(with: proxy) }
        }
      }
    }
    .frame(height: 112)
  }

  private var folderHeader: some View {
    HStack(alignment: .top, spacing: 9) {
      Image(systemName: "folder")
        .font(ViewerUIMetrics.font(size: 17, weight: .medium))
        .foregroundStyle(ViewerTheme.accent.opacity(0.85))
        .viewerPadding(.top, 1)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 4) {
        Text(store.activeFolderName)
          .font(ViewerUIMetrics.font(size: 12, weight: .semibold))
          .lineLimit(1)
          .truncationMode(.middle)
          .viewerHelp(store.activeFolderName)
        Text(MotionMediaL10n.format("items.count", store.assets.count))
          .font(ViewerUIMetrics.font(size: 11))
          .foregroundStyle(.secondary)
          .monospacedDigit()
        if store.selectedURLs.count > 1 {
          Text(L10n.format("%d개 선택", store.selectedURLs.count))
            .font(ViewerUIMetrics.font(size: 11, weight: .medium))
            .foregroundStyle(ViewerTheme.accent)
            .monospacedDigit()
            .viewerPadding(.horizontal, 6)
            .viewerPadding(.vertical, 2)
            .background(ViewerTheme.selection, in: RoundedRectangle(cornerRadius: 4))
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      BatchActionsMenu(store: store, compact: true)
        .controlSize(.small)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func thumbnailCells(width: CGFloat, height: CGFloat) -> some View {
    SidebarThumbnailCells(store: store, assets: store.assets, revision: store.libraryRevision,
      collectionRevision: store.assetOrderRevision, placement: placement, width: width, height: height,
      visibilityGate: visibilityGate, scrollGeometry: scrollGeometry, onBitmapStateApplied: onBitmapStateApplied)
      .equatable()
  }

  private func revealCurrent(with proxy: ScrollViewProxy) async {
    let request = focusScrollRequest
    await Task.yield()
    guard !Task.isCancelled, focusScrollRequest == request,
      appliedScrollRequest != request, let target = request.focus.assetID else { return }
    if store.assets.count >= 512 {
      // Never enter SwiftUI's whole-list URL lookup for a large panel. Two
      // event-loop turns also let reordered rows acquire their final frames.
      // Moving the native clip view forces immediate layout of new rows.
      // Let visible tiles start first and coalesce key repeats. The task is
      // cancelled on a new focus, so an old page cannot scroll the new one.
      let followingPage = store.presentationMode == .viewer && store.visibleAssets.count > 1
      if followingPage {
        do { try await Task.sleep(for: scrollGeometry.pageRevealDelay()) } catch { return }
      }
      var moved = false
      for pass in 0..<24 {
        do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        guard !Task.isCancelled, focusScrollRequest == request,
          store.assets.indices.contains(store.currentIndex), store.assets[store.currentIndex].id == target else { return }
        if let exact = scrollGeometry.reveal(index: store.currentIndex, count: store.assets.count,
          revision: request.focus.collectionRevision, horizontal: placement.isHorizontal,
          isRightToLeft: request.isRightToLeft) {
          if followingPage && !moved { scrollGeometry.didRevealPage() }
          moved = true
          if exact && pass > 0 { appliedScrollRequest = request; return }
        }
      }
      if moved { appliedScrollRequest = request }
      return
    }
    let animated = appliedScrollRequest?.focus.collectionRevision == request.focus.collectionRevision
      && appliedScrollRequest?.placement == request.placement
    appliedScrollRequest = request
    if animated {
      withAnimation(.easeOut(duration: 0.15)) {
        proxy.scrollTo(target, anchor: .center)
      }
    } else {
      var transaction = Transaction(animation: nil)
      transaction.disablesAnimations = true
      withTransaction(transaction) { proxy.scrollTo(target, anchor: .center) }
    }
  }

  private func nativeScrollAnchor(index: Int? = nil) -> some View {
    SidebarNativeScrollAnchor(geometry: scrollGeometry, revision: store.assetOrderRevision, index: index)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}


/// Keep list identity discovery independent from focus, selection and decoder
/// notifications. Realized rows still observe the live store and visibility gate.
private struct SidebarThumbnailCells: View, Equatable {
  let store: AppStore
  let assets: [ImageAsset]
  let revision: UUID
  let collectionRevision: UUID
  let placement: ThumbnailPanelPlacement
  let width: CGFloat
  let height: CGFloat
  let visibilityGate: OverviewRefinementGate
  let scrollGeometry: SidebarNativeScrollGeometry
  let onBitmapStateApplied: (@MainActor (ThumbnailBitmapStateEvent) -> Void)?

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.store === rhs.store && lhs.revision == rhs.revision && lhs.collectionRevision == rhs.collectionRevision
      && lhs.placement == rhs.placement && lhs.width == rhs.width && lhs.height == rhs.height
      && lhs.visibilityGate === rhs.visibilityGate && lhs.scrollGeometry === rhs.scrollGeometry
  }

  var body: some View {
    // Keep the lazy container inside the equality boundary. Wrapping only its
    // ForEach would turn that list into one opaque, eagerly realized child.
    Group {
      if placement.isHorizontal {
        LazyHStack(spacing: 6) { cells }
      } else {
        LazyVStack(spacing: 4) { cells }
      }
    }
  }

  private var cells: some View {
    ForEach(OverviewIndexedAssetIDs(assets)) { entry in
      SidebarThumbnailRow(store: store, visibilityGate: visibilityGate, index: entry.offset, asset: assets[entry.offset],
        collectionRevision: collectionRevision, placement: placement, width: width, height: height,
        scrollGeometry: scrollGeometry, onBitmapStateApplied: onBitmapStateApplied)
    }
  }
}

private struct SidebarThumbnailRow: View {
  @ObservedObject var store: AppStore
  @ObservedObject var visibilityGate: OverviewRefinementGate
  let index: Int
  let asset: ImageAsset
  let collectionRevision: UUID
  let placement: ThumbnailPanelPlacement
  let width: CGFloat
  let height: CGFloat
  let scrollGeometry: SidebarNativeScrollGeometry
  let onBitmapStateApplied: (@MainActor (ThumbnailBitmapStateEvent) -> Void)?

  var body: some View {
    let selected = store.selectedURLs.contains(asset.url)
    SidebarRowContent(store: store, index: index, asset: asset, collectionRevision: collectionRevision,
      placement: placement, width: width, height: height, scrollGeometry: scrollGeometry,
      onBitmapStateApplied: onBitmapStateApplied, isSelected: selected, isCurrent: store.currentIndex == index,
      marksSelection: selected && store.selectedURLs.count > 1, usesNativeScroll: store.assets.count >= 512,
      isSuppressed: visibilityGate.isWindowSuppressed)
      .equatable()
  }
}

/// Most realized rows keep their selection, text and pixels on a page turn.
/// The observer above projects only the state used to draw this row.
private struct SidebarRowContent: View, Equatable {
  let store: AppStore
  let index: Int
  let asset: ImageAsset
  let collectionRevision: UUID
  let placement: ThumbnailPanelPlacement
  let width: CGFloat
  let height: CGFloat
  let scrollGeometry: SidebarNativeScrollGeometry
  let onBitmapStateApplied: (@MainActor (ThumbnailBitmapStateEvent) -> Void)?
  let isSelected: Bool
  let isCurrent: Bool
  let marksSelection: Bool
  let usesNativeScroll: Bool
  let isSuppressed: Bool

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.store === rhs.store && lhs.index == rhs.index && lhs.asset == rhs.asset
      && lhs.collectionRevision == rhs.collectionRevision && lhs.placement == rhs.placement
      && lhs.width == rhs.width && lhs.height == rhs.height && lhs.scrollGeometry === rhs.scrollGeometry
      && lhs.isSelected == rhs.isSelected && lhs.isCurrent == rhs.isCurrent
      && lhs.marksSelection == rhs.marksSelection && lhs.usesNativeScroll == rhs.usesNativeScroll
      && lhs.isSuppressed == rhs.isSuppressed
  }

  var body: some View {
    Button {
      store.selectForBatch(index: index, modifiers: NSEvent.modifierFlags)
    } label: {
      Group {
        if placement.isHorizontal {
          VStack(alignment: .leading, spacing: 6) {
            thumbnail(asset: asset, width: width, height: height, isSelected: isSelected)
            Text(asset.filename)
              .font(ViewerUIMetrics.font(size: 10, weight: isCurrent ? .medium : .regular))
              .lineLimit(1)
              .truncationMode(.middle)
              .frame(width: width, alignment: .leading)
          }
        } else {
          HStack(spacing: 10) {
            thumbnail(asset: asset, width: width, height: height, isSelected: isSelected)
            VStack(alignment: .leading, spacing: 5) {
              Text(asset.filename)
                .font(ViewerUIMetrics.font(size: 11, weight: isCurrent ? .semibold : .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
              Text(verbatim: "\(asset.fileExtension.uppercased()) · \(asset.formattedFileSize)")
                .font(ViewerUIMetrics.font(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
              Text(verbatim: "\(index + 1)")
                .font(ViewerUIMetrics.font(size: 10).monospacedDigit())
                .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }
      .viewerPadding(7)
      .modifier(SidebarThumbnailRowSurface(isSelected: isSelected, isCurrent: isCurrent))
      .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(.plain)
    .contextMenu {
      BatchAssetContextMenu(store: store, url: asset.url)
    }
    .accessibilityLabel(asset.filename)
    .accessibilityValue(L10n.text(isSelected ? "선택됨" : "선택 안 됨"))
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .viewerHelp(asset.filename)
    .background {
      if isCurrent, usesNativeScroll {
        nativeScrollAnchor(index: index)
      }
    }
  }

  private func thumbnail(
    asset: ImageAsset, width: CGFloat, height: CGFloat, isSelected: Bool
  ) -> some View {
    ThumbnailImageView(
      asset: asset,
      thumbnailPipeline: store.thumbnailPipeline,
      pipeline: store.pipeline,
      maxPixelSize: 192,
      defersLoading: isSuppressed,
      onBitmapStateApplied: onBitmapStateApplied
    )
    .frame(width: width, height: height)
    .background(ViewerTheme.panel, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 5, style: .continuous)
        .strokeBorder(ViewerTheme.controlBorder, lineWidth: 0.5)
        .allowsHitTesting(false)
    }
    .overlay(alignment: .topTrailing) {
      if marksSelection {
        Image(systemName: "checkmark.circle.fill")
          .font(ViewerUIMetrics.font(size: 13))
          .symbolRenderingMode(.palette)
          .foregroundStyle(.white, ViewerTheme.accent)
          .viewerPadding(3)
          .accessibilityHidden(true)
      }
    }
  }


  private func nativeScrollAnchor(index: Int) -> some View {
    SidebarNativeScrollAnchor(geometry: scrollGeometry, revision: collectionRevision, index: index)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

private struct SidebarFocusFollower: View {
  @ObservedObject var store: AppStore
  @Environment(\.layoutDirection) private var direction
  let placement: ThumbnailPanelPlacement
  let follow: @MainActor () async -> Void

  var body: some View {
    let request = SidebarScrollRequest(focus: OverviewFocusScrollRequest(
      collectionRevision: store.assetOrderRevision, assetID: store.currentAsset?.id),
      placement: placement, isRightToLeft: direction == .rightToLeft)
    Color.clear.frame(width: 0, height: 0)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .task(id: request) { await follow() }
  }
}

private struct SidebarScrollRequest: Equatable {
  let focus: OverviewFocusScrollRequest
  let placement: ThumbnailPanelPlacement
  let isRightToLeft: Bool
}

/// 행의 호버 상태는 셀 안에 두어 커서 이동으로 전체 사진 목록을 갱신하지 않습니다.
private struct SidebarThumbnailRowSurface: ViewModifier {
  let isSelected: Bool
  let isCurrent: Bool
  @State private var isHovered = false

  func body(content: Content) -> some View {
    content
      .background {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(ViewerTheme.panelGradient)
          .opacity(isSelected || isCurrent ? 1 : isHovered ? 0.6 : 0)
          .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .fill(isSelected || isCurrent ? ViewerTheme.selection : Color.clear)
          }
      }
      .overlay {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(
            isCurrent ? ViewerTheme.selectionBorder
              : isSelected ? ViewerTheme.selectionBorder.opacity(0.45)
              : ViewerTheme.controlBorder.opacity(isHovered ? 0.7 : 0), lineWidth: 1)
          .allowsHitTesting(false)
      }
      .onHover { isHovered = $0 }
  }
}
