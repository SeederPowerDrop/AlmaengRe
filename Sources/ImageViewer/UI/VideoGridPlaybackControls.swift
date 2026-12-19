import SwiftUI

/// A dedicated playback row sits above navigation and zoom.
struct VideoGridPlaybackControls: View {
  @ObservedObject var state: VideoGridPlaybackState
  let visibleAssets: [ImageAsset]
  @Binding var repeatsVideo: Bool
  var allowsRepeat = true

  private var videos: [ImageAsset] { visibleAssets.filter(\.isPlaybackMedia) }

  var body: some View {
    PlaybackButtonLayout {
      playAllButton
      playSelectedButton
      pauseButton
      repeatButton
    }
    .viewerFrame(maxWidth: .infinity)
    .viewerPadding(.horizontal, 16)
    .viewerPadding(.vertical, 5)
    .background(ViewerTheme.chromeGradient)
    .accessibilityElement(children: .contain)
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
    .viewerHelp(MediaPlaybackL10n.text(playAllKey + ".help"))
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

/// Measure one set of buttons, including the optional video repeat toggle.
/// Preserve the wide row, paired rows and narrow stack without creating
/// multiple copies of each control every time a mixed page enters the grid.
private struct PlaybackButtonLayout: Layout {
  func makeCache(subviews: Subviews) -> [CGSize] {
    subviews.map { $0.sizeThatFits(.unspecified) }
  }

  private func rows(_ sizes: [CGSize], width: CGFloat) -> [(range: Range<Int>, size: CGSize)] {
    func row(_ range: Range<Int>) -> (range: Range<Int>, size: CGSize) {
      let buttons = sizes[range]
      let width = buttons.reduce(CGFloat.zero) { $0 + $1.width } + CGFloat(max(0, buttons.count - 1)) * 10
      return (range, CGSize(width: width, height: buttons.map(\.height).max() ?? 0))
    }
    let all = row(sizes.indices)
    if all.size.width <= width { return [all] }
    if sizes.count > 2 {
      let pairs = [row(0..<2), row(2..<sizes.count)]
      if pairs.allSatisfy({ $0.size.width <= width }) { return pairs }
    }
    return sizes.indices.map { row($0..<($0 + 1)) }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) -> CGSize {
    let lines = rows(cache, width: proposal.width ?? .infinity)
    return CGSize(width: lines.map { $0.size.width }.max() ?? 0,
      height: lines.reduce(CGFloat.zero) { $0 + $1.size.height } + CGFloat(max(0, lines.count - 1)) * 6)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
    var y = bounds.minY
    for line in rows(cache, width: bounds.width) {
      var x = bounds.midX - line.size.width / 2
      for index in line.range {
        subviews[index].place(at: CGPoint(x: x, y: y + line.size.height / 2),
          anchor: .leading, proposal: ProposedViewSize(cache[index]))
        x += cache[index].width + 10
      }
      y += line.size.height + 6
    }
  }
}
