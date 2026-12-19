import AppKit
import SwiftUI

private struct ViewerPrefetchRequest: Hashable {
  let assets: [ImageAsset]
  let previewPixels: Int
}

/// Only normal multi-image browsing may retain the last grid across a page turn.
/// Keep the snapshot bounded by the number of visible slots.
struct ViewerGridPage: Equatable, Sendable {
  let store: ObjectIdentifier
  let collection: UUID
  let start: Int
  let assets: [ImageAsset]

  func canRetain(_ previous: Self) -> Bool {
    store == previous.store && collection == previous.collection
      && start != previous.start && assets.count == previous.assets.count
  }
}

private struct ViewerGridInputs: Equatable, Sendable {
  let page: ViewerGridPage
  let layout: ViewerFrameLayoutConfiguration
  let hdr, repeatsVideo: Bool
  let interpolation: ImageInterpolationMode
  let filename: FilenameDisplaySize
  let message: String?
  let panMode: PanInteractionMode
  let displayScale: CGFloat
  let language: String
}

/// A frame can finish while its grid is still on screen but selection has
/// advanced. Keep only the file versions, never decoded pixels or leases.
@MainActor
final class HeldGridFrames {
  private var versions: [Int: AppStore.PresentedAssetVersion] = [:]

  func note(_ displayed: ImageAsset?, slot: Int) {
    versions[slot] = displayed.map(AppStore.PresentedAssetVersion.init)
  }

  func finish(in store: AppStore, previous: ViewerGridPage?) {
    defer { versions.removeAll(keepingCapacity: true) }
    guard !versions.isEmpty, let previous, previous.store == ObjectIdentifier(store),
      previous.collection == store.assetOrderRevision, previous.start == store.pageStartIndex else { return }
    let visible = store.visibleAssets
    for (slot, version) in versions where visible.indices.contains(slot)
      && previous.assets.indices.contains(slot)
      && AppStore.PresentedAssetVersion(previous.assets[slot]) == version
      && AppStore.PresentedAssetVersion(visible[slot]) == version {
      store.recordPresentedAsset(visible[slot], slot: slot, requestedAsset: visible[slot])
    }
  }
}

struct ViewerCanvas: View {
  @ObservedObject var store: AppStore
  @ObservedObject var shortcuts: ShortcutStore
  @ObservedObject private var panState: ViewerPanState
  @ObservedObject private var frameLayout: ViewerFrameLayoutStore
  @ObservedObject private var videoPlayback: VideoGridPlaybackState

  @Environment(\.displayScale) private var displayScale
  @GestureState private var liveMagnification: CGFloat = 1
  @GestureState private var isDragging = false
  @State private var lastDragTranslation: CGSize = .zero
  @State private var hasDragTranslation = false
  @State private var heldFrames = HeldGridFrames()
  @State private var boundPage: ViewerGridPage?
  @State private var controlsVisible = true
  @State private var controlsDismissed = false

  init(store: AppStore, shortcuts: ShortcutStore) {
    self.store = store
    self.shortcuts = shortcuts
    panState = store.viewerPan
    frameLayout = store.frameLayout
    videoPlayback = store.videoGridPlayback
  }

  private var browsingPage: ViewerGridPage? {
    let assets = store.visibleAssets
    guard assets.count > 1,
      !store.isFocusMode, !frameLayout.isEditing,
      !store.isPhotoMarking, !store.isSlideshowPlaying, !videoPlayback.followsPages,
      videoPlayback.playingIDs.isEmpty, store.allowsVideoPlayback,
      store.currentIndex == store.pageStartIndex, store.selectedURLs.count == 1,
      let current = store.currentAsset, store.selectedURLs.contains(current.url),
      store.baseScaleMode == .fit, store.zoom == 1, liveMagnification == 1,
      !isDragging, panState.offset == .zero, store.comparisonLayout == .off,
      assets.allSatisfy({ store.adjustments(for: $0).isIdentity })
    else { return nil }
    return ViewerGridPage(store: ObjectIdentifier(store), collection: store.assetOrderRevision,
      start: store.pageStartIndex, assets: assets)
  }

  var body: some View {
    let target = browsingPage
    let retained = boundPage.flatMap { target?.canRetain($0) == true ? $0 : nil }
    let inputs = (retained ?? target).map {
      ViewerGridInputs(page: $0, layout: frameLayout.configuration(for: $0.assets.count),
        hdr: store.prefersHDR, repeatsVideo: store.repeatsVideoPlayback,
        interpolation: store.imageInterpolationMode,
        filename: store.filenameDisplaySize, message: store.statusMessage, panMode: store.panInteractionMode,
        displayScale: displayScale, language: L10n.languageIdentifier)
    }
    VStack(spacing: 0) {
      if store.selectionViewingContext != nil {
        SelectionViewingBanner(store: store)
      }
      if frameLayout.isEditing && store.visibleAssets.count > 1 {
        ViewerFrameEditingBar(layout: frameLayout, count: store.visibleAssets.count)
      }
      if store.isFocusMode {
        FocusModeExitBar { store.exitFocusMode() }
      }
      ViewerControlSurface(inputs: inputs) {
        imageArea(visible: inputs?.page.assets ?? store.visibleAssets)
      }
        .equatable()
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(retained == nil)
        .accessibilityHidden(retained != nil)
        .task(id: target) {
          // Publish the position and sidebar selection first. Cancel superseded
          // turns before constructing tiles or requesting their video posters.
          if retained != nil {
            // Leave the current SwiftUI update before binding new tiles. A
            // refresh-rate sleep here also delays RAM hits by a whole frame.
            await withCheckedContinuation { continuation in
              DispatchQueue.main.async { continuation.resume() }
            }
          }
          guard !Task.isCancelled else { return }
          // If the turn was reversed, the old loader stays mounted and will
          // not announce an already delivered frame again.
          heldFrames.finish(in: store, previous: boundPage)
          if boundPage != target { boundPage = target }
        }
      if !store.isFocusMode {
        Divider()
        if retained?.assets.contains(where: \.isPlaybackMedia) ?? showsVideoControls {
          videoControls(for: retained?.assets ?? store.visibleAssets)
            .disabled(retained != nil)
          Divider()
        }
        BottomControlBar(store: store, shortcuts: shortcuts)
      }
    }
    .onChange(of: store.isFocusMode) { _, _ in
      controlsDismissed = false
      controlsVisible = true
    }
    .onChange(of: frameLayout.isEditing) { _, editing in
      if editing { store.pauseSlideshow() }
    }
    .onAppear {
      store.beginTrackingViewerPresentation()
      updatePlaybackPage()
    }
    .onChange(of: store.visibleAssets) { _, _ in updatePlaybackPage() }
    .onChange(of: store.automaticallyPlaysSingleMedia) { _, _ in updatePlaybackPage() }
    .onChange(of: store.imagesPerPage) { _, _ in updatePlaybackPage() }
    .onChange(of: store.isSlideshowPlaying) { _, _ in
      updatePlaybackPage()
      if !store.isSlideshowPlaying { videoPlayback.cancelPendingSingleAutoplay() }
    }
    .onChange(of: store.allowsVideoPlayback, initial: true) { _, allowed in
      if !allowed { videoPlayback.cancelPendingSingleAutoplay() }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
      videoPlayback.cancelPendingSingleAutoplay()
    }
    .onDisappear {
      store.endTrackingViewerPresentation()
      store.videoGridPlayback.reset()
    }
  }

  private var showsVideoControls: Bool {
    // Keep the active toggle reachable on photo-only and partial final pages.
    store.visibleAssets.contains(where: \.isPlaybackMedia) || videoPlayback.followsPages
  }

  @ViewBuilder private func videoControls(for assets: [ImageAsset]) -> some View {
    if store.imagesPerPage == 1, let asset = store.currentAsset, asset.isPlaybackMedia {
      SingleMediaPlaybackControls(state: videoPlayback, asset: asset,
        autoplay: $store.automaticallyPlaysSingleMedia, repeatsVideo: $store.repeatsVideoPlayback,
        isEnabled: store.allowsVideoPlayback && !store.isSlideshowPlaying)
    } else {
      VideoGridPlaybackControls(state: store.videoGridPlayback, visibleAssets: assets,
        repeatsVideo: $store.repeatsVideoPlayback, allowsRepeat: !store.isSlideshowPlaying)
        .disabled(!store.allowsVideoPlayback)
    }
  }

  private func updatePlaybackPage() {
    videoPlayback.updateVisibleAssets(store.visibleAssets,
      singleAutoplay: store.imagesPerPage == 1 && !store.isSlideshowPlaying
        ? store.automaticallyPlaysSingleMedia : nil)
    if !store.allowsVideoPlayback { videoPlayback.cancelPendingSingleAutoplay() }
  }

  private func recordFrame(_ displayed: ImageAsset?, slot: Int, requested: ImageAsset) {
    if let boundPage, boundPage.start != store.pageStartIndex,
      boundPage.assets.indices.contains(slot), boundPage.assets[slot] == requested {
      heldFrames.note(displayed, slot: slot)
    }
    store.recordPresentedAsset(displayed, slot: slot, requestedAsset: requested)
  }

  private func focusImageCanvas() {
    // Clicking a photo ends search-field editing so subsequent Space/arrows
    // control the photo instead of an offscreen or previously active field.
    guard let window = NSApp.keyWindow, window.firstResponder is NSTextView else { return }
    window.makeFirstResponder(nil)
  }

  private func selectAsset(_ asset: ImageAsset, modifiers: NSEvent.ModifierFlags) {
    focusImageCanvas()
    guard let index = store.assets.firstIndex(where: { $0.id == asset.id }) else { return }
    // Clicking an already sole-selected item preserves the zoom and pan. A
    // modifier click, or a plain click within a group, still changes selection.
    if modifiers.intersection([.command, .shift]).isEmpty,
      store.currentAsset?.id == asset.id, store.selectedURLs == [asset.url] { return }
    store.selectForBatch(index: index, modifiers: modifiers)
  }

  private func imageArea(visible: [ImageAsset]) -> some View {
    GeometryReader { geometry in
      let configuration = frameLayout.configuration(for: visible.count)
      let frames = configuration.geometry(in: geometry.size)
      let columnCount = configuration.rows.map { $0.slots.count }.max() ?? 1
      let renderPixels = frames.frames.map {
        requestedRenderPixels(tileSize: $0.rect.size, itemCount: visible.count)
      }.max() ?? 768
      let prefetchRequest = ViewerPrefetchRequest(
        assets: visible, previewPixels: ImageLoadingPolicy.previewPixels(for: renderPixels))
      let canPan = store.canPan
      let usesPrimaryDrag = store.panInteractionMode == .primaryDrag
      let showsTileBoundary = ViewerTileChrome.showsBoundary(itemCount: visible.count)

      ZStack {
        ViewerTheme.canvas

        ViewerFrameWorkspace(layout: frameLayout, count: visible.count) { slot, tileSize in
            let asset = visible[slot]
            let renderPixels = requestedRenderPixels(tileSize: tileSize, itemCount: visible.count)
            Group {
            if asset.isPlaybackMedia {
              VideoViewerTile(asset: asset, itemCount: visible.count,
                thumbnailPipeline: store.thumbnailPipeline, posterPixelSize: renderPixels,
                allowsPlayback: store.allowsVideoPlayback,
                onOpenTools: { store.presentMotionMedia(asset) },
                onOpenFullScreen: { seconds, isMuted in
                  store.openVideoFullScreen(asset, at: seconds, isMuted: isMuted)
                },
                onReady: { store.slideshowAssetPresented($0) },
                onDisplayedAssetChange: {
                  recordFrame($0, slot: slot, requested: asset)
                },
                photoMarkStore: store,
                onToggleSelection: { selectAsset(asset, modifiers: .command) },
                gridPlayback: store.videoGridPlayback,
                tracksSinglePlayback: store.imagesPerPage == 1 && !store.isSlideshowPlaying,
                onSelect: {
                  selectAsset(asset, modifiers: NSEvent.modifierFlags)
                },
                slideshowPlaybackID: store.slideshowVideoPlaybackID,
                repeatsVideo: store.repeatsVideoPlayback && !store.isSlideshowPlaying,
                onSlideshowFinished: { store.slideshowVideoFinished($0, playbackID: $1) },
                onSlideshowFailed: { store.slideshowVideoFailed($0, playbackID: $1) })
            } else {
            ViewerImageTile(
              asset: asset,
              itemCount: visible.count,
              thumbnailPipeline: store.thumbnailPipeline,
              pipeline: store.pipeline,
              adjustments: store.adjustments(for: asset),
              prefersHDR: store.prefersHDR,
              interpolationMode: store.imageInterpolationMode,
              comparisonLayout: store.comparisonLayout,
              filenameDisplaySize: store.filenameDisplaySize,
              baseScaleMode: store.baseScaleMode,
              committedZoom: store.zoom,
              effectiveZoom: store.zoom * liveMagnification,
              effectivePan: panState.offset,
              showsTileBoundary: showsTileBoundary,
              highlightsSelection: ViewerTileChrome.highlightsSelection(
                isCurrent: store.selectedURLs.contains(asset.url),
                itemCount: visible.count
              ),
              onPresentationReady: { store.slideshowAssetPresented($0) },
              onDisplayedAssetChange: { displayedAsset in
                recordFrame(displayedAsset, slot: slot, requested: asset)
                if let displayedAsset { store.recordRecentlyViewed(displayedAsset) }
              },
              onPanGeometryChange: { store.updateViewerPanGeometry($1, for: $0) },
              isPanReference: asset.id == store.currentAsset?.id,
              onShowControls: store.isFocusMode && controlsDismissed && asset.id == visible.first?.id
                ? {
                  withAnimation(.easeOut(duration: 0.16)) {
                    controlsDismissed = false
                    controlsVisible = true
                  }
                } : nil,
              onOpenMotionTools: { store.presentMotionMedia($0) },
              photoMarkStore: store,
              onToggleSelection: { selectAsset(asset, modifiers: .command) }
            )
            }
            }
            .frame(width: tileSize.width, height: tileSize.height)
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).onEnded {
              focusImageCanvas()
              store.toggleImageFocus(on: asset)
            }, including: asset.isPlaybackMedia ? .subviews : .all)
            .gesture(TapGesture().onEnded {
              selectAsset(asset, modifiers: NSEvent.modifierFlags)
            }, including: asset.isPlaybackMedia ? .subviews : .all)
        }
        .id(store.assetOrderRevision)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

        VStack {
          Spacer()
          if store.isFocusMode && controlsVisible && !controlsDismissed {
            VStack(spacing: 8) {
              if showsVideoControls {
                videoControls(for: visible)
                  .clipShape(RoundedRectangle(cornerRadius: 12))
                  .overlay { RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.12)) }
              }
              BottomControlBar(store: store, shortcuts: shortcuts, onHideControls: {
                // Explicit dismissal survives hover and photo navigation until reopened.
                withAnimation(.easeOut(duration: 0.16)) { controlsDismissed = true }
              })
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.12)) }
            }
              .frame(maxWidth: 780)
              .transition(.opacity)
              .viewerPadding(16)
          }
        }

        if let message = store.statusMessage {
          Text(message)
            .viewerPadding(.horizontal, 14)
            .viewerPadding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .transition(.opacity)
        }
      }
      .contentShape(Rectangle())
      .onChange(of: columnCount, initial: true) { _, count in
        store.viewerColumnCount = count
      }
      .onChange(of: geometry.size, initial: true) { _, size in
        store.viewerViewportSize = size
      }
      .task(id: prefetchRequest) {
        store.updateViewerPrefetchSize(prefetchRequest.previewPixels)
      }
      // Disable canvas gestures for video without disabling the tile's buttons.
      // `.none` also suppresses pointer gestures throughout the subview hierarchy.
      .simultaneousGesture(magnificationGesture, including: visible.contains(where: \.isPlaybackMedia) ? .subviews : .all)
      .simultaneousGesture(dragGesture(canPan: canPan, usesPrimaryDrag: usesPrimaryDrag),
        including: visible.contains(where: \.isPlaybackMedia) ? .subviews : .all)
      .onChange(of: isDragging) { _, dragging in
        if !dragging { lastDragTranslation = .zero; hasDragTranslation = false }
      }
      .onHover { isInside in
        withAnimation(.easeOut(duration: 0.16)) {
          controlsVisible = isInside
        }
      }
    }
  }

  private func requestedRenderPixels(tileSize: CGSize, itemCount: Int) -> Int {
    let pixels = ImageLoadingPolicy.requestedPixels(
      tileSize: store.comparisonLayout.paneSize(in: tileSize), displayScale: displayScale,
      zoom: store.zoom, actualPixels: store.baseScaleMode == .actualPixels,
      itemCount: itemCount, physicalMemory: ProcessInfo.processInfo.physicalMemory)
    // Divider movement should not issue a new video-poster request for every pixel.
    return max(128, Int(ceil(Double(pixels) / 128)) * 128)
  }

  private var magnificationGesture: some Gesture {
    MagnificationGesture()
      .updating($liveMagnification) { value, state, _ in
        guard !frameLayout.isEditing else { return }
        state = value
      }
      .onEnded { value in
        guard !frameLayout.isEditing else { return }
        store.updateZoom(with: value)
      }
  }

  private func dragGesture(canPan: Bool, usesPrimaryDrag: Bool) -> some Gesture {
    DragGesture(minimumDistance: 2)
      .updating($isDragging) { _, state, _ in state = true }
      .onChanged { value in
        guard !frameLayout.isEditing else { return }
        let delta = CGSize(width: value.translation.width - lastDragTranslation.width,
          height: value.translation.height - lastDragTranslation.height)
        lastDragTranslation = value.translation
        hasDragTranslation = true
        // Commit bounded deltas while dragging, so reversing at an edge responds immediately.
        if canPan, usesPrimaryDrag { store.updatePan(by: delta) }
      }
      .onEnded { value in
        guard !frameLayout.isEditing else {
          lastDragTranslation = .zero
          hasDragTranslation = false
          return
        }
        if canPan, usesPrimaryDrag, hasDragTranslation {
          store.updatePan(by: CGSize(width: value.translation.width - lastDragTranslation.width,
            height: value.translation.height - lastDragTranslation.height))
        }
        lastDragTranslation = .zero
        hasDragTranslation = false
        if !canPan, abs(value.translation.width) > 80,
          abs(value.translation.width) > abs(value.translation.height) * 1.4
        {
          store.navigatePage(value.translation.width < 0 ? 1 : -1)
        }
      }
  }
}

/// A canvas-level exit stays reachable for photos, video, audio and empty slots,
/// including when the floating playback/navigation controls are hidden.
struct FocusModeExitBar: View {
  let onExit: () -> Void

  var body: some View {
    HStack(spacing: 0) {
      Button(action: onExit) {
        Label("집중 보기 종료", systemImage: "xmark")
          .font(ViewerUIMetrics.font(size: 12, weight: .semibold))
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .fixedSize(horizontal: true, vertical: false)
      .viewerHelp(L10n.text("집중 보기 종료 (Esc)"))
      .accessibilityLabel("집중 보기 종료 (Esc)")
      .accessibilityIdentifier("viewer.exitFocus")
      Spacer(minLength: 0)
    }
    .viewerPadding(.horizontal, 10)
    .viewerPadding(.vertical, 6)
    .frame(maxWidth: .infinity)
    .foregroundStyle(.white)
    .background(ViewerTheme.canvas)
    .environment(\.colorScheme, .dark)
  }
}
