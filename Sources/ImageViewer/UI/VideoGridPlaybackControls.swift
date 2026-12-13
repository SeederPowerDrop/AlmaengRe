import SwiftUI

/// A dedicated playback row sits above navigation and zoom.
struct VideoGridPlaybackControls: View {
  @ObservedObject var state: VideoGridPlaybackState
  let visibleAssets: [ImageAsset]
  @Binding var repeatsVideo: Bool
  var allowsRepeat = true

  private var videos: [ImageAsset] { visibleAssets.filter(\.isPlaybackMedia) }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 10) {
        playAllButton
        playSelectedButton
        pauseButton
        repeatButton
      }
      .fixedSize(horizontal: true, vertical: false)
      VStack(spacing: 6) {
        HStack(spacing: 10) { playAllButton; playSelectedButton }
        HStack(spacing: 10) { pauseButton; repeatButton }
      }
      .fixedSize(horizontal: true, vertical: false)
      VStack(spacing: 6) {
        playAllButton
        playSelectedButton
        pauseButton
        repeatButton
      }
      .fixedSize(horizontal: true, vertical: false)
    }
    .viewerFrame(maxWidth: .infinity)
    .viewerPadding(.horizontal, 16)
    .viewerPadding(.vertical, 5)
    .background(ViewerTheme.chromeGradient)
    .accessibilityElement(children: .contain)
    .onChange(of: visibleAssets, initial: true) { _, assets in state.updateVisibleAssets(assets) }
  }

  @ViewBuilder private var repeatButton: some View {
    if videos.contains(where: { !$0.isAudio }) {
      VideoRepeatButton(isEnabled: $repeatsVideo).disabled(!allowsRepeat)
    }
  }

  private var playAllButton: some View {
    Button { state.playAll() } label: {
      actionLabel(playAllKey, systemImage: state.followsPages
        ? "checkmark.circle.fill" : "play.rectangle.on.rectangle.fill")
    }
    .buttonStyle(ViewerActionButtonStyle(prominent: true, compact: true))
    .disabled(videos.isEmpty && !state.followsPages)
    .help(MediaPlaybackL10n.text(playAllKey + ".help"))
    .accessibilityAddTraits(state.followsPages ? .isSelected : [])
    .accessibilityIdentifier("video.grid.playAll")
  }

  private var playAllKey: String {
    state.followsPages ? "grid.pageAutoplayOn"
      : state.canEnablePageAutoplay ? "grid.playNextPages" : "grid.playAll"
  }

  private var playSelectedButton: some View {
    Button { state.playSelected() } label: {
      Label(MediaPlaybackL10n.format("grid.playSelected", state.selectedIDs.count), systemImage: "checkmark.rectangle.stack")
        .fixedSize()
    }
    .buttonStyle(ViewerActionButtonStyle(compact: true))
    .disabled(state.selectedIDs.isEmpty)
    .accessibilityIdentifier("video.grid.playSelected")
  }

  private var pauseButton: some View {
    Button { state.pauseAll() } label: {
      actionLabel("grid.pauseAll", systemImage: "pause.fill")
    }
    .buttonStyle(ViewerActionButtonStyle(compact: true))
    .disabled(videos.isEmpty && !state.followsPages)
    .accessibilityIdentifier("video.grid.pauseAll")
  }

  private func actionLabel(_ key: String, systemImage: String) -> some View {
    Label(MediaPlaybackL10n.text(key), systemImage: systemImage)
      .fixedSize()
  }
}
