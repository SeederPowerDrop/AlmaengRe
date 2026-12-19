import SwiftUI

struct SingleMediaPlaybackControls: View {
  @ObservedObject var state: VideoGridPlaybackState
  let asset: ImageAsset
  @Binding var autoplay: Bool
  @Binding var repeatsVideo: Bool
  var isEnabled = true
  var onSoundInteraction: () -> Void = {}

  private var playing: Bool { state.playingIDs.contains(asset.id) }
  private var soundMode: MediaSoundMode { state.soundMode(for: asset.id) }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 12) { autoplayToggle; playbackButton; soundButton; repeatButton }
        .fixedSize(horizontal: true, vertical: false)
      VStack(spacing: 6) {
        HStack(spacing: 12) { autoplayToggle; repeatButton }
        HStack(spacing: 12) { playbackButton; soundButton }
      }
      .fixedSize(horizontal: true, vertical: false)
      VStack(spacing: 6) { autoplayToggle; playbackButton; soundButton; repeatButton }
        .fixedSize(horizontal: true, vertical: false)
    }
    .viewerFrame(maxWidth: .infinity)
    .viewerPadding(.horizontal, 16).viewerPadding(.vertical, 5)
    .background(ViewerTheme.chromeGradient)
    .disabled(!isEnabled)
    .accessibilityIdentifier("media.single.controls")
  }

  @ViewBuilder private var repeatButton: some View {
    if !asset.isAudio { VideoRepeatButton(isEnabled: $repeatsVideo) }
  }

  private var autoplayToggle: some View {
    Toggle(MediaPlaybackL10n.text("single.autoplay"), isOn: $autoplay)
      .toggleStyle(.switch).fixedSize()
      .viewerHelp(MediaPlaybackL10n.text("single.autoplay.help"))
      .accessibilityIdentifier("media.single.autoplay")
  }

  private var playbackButton: some View {
    Button { state.togglePlayback(asset.id) } label: {
      Label(MediaPlaybackL10n.text(playing ? "grid.pause" : "grid.play"),
        systemImage: playing ? "pause.fill" : "play.fill")
        .font(ViewerUIMetrics.font(size: 12, weight: .semibold))
        .viewerFrame(minHeight: 24).fixedSize()
    }
    .buttonStyle(ViewerActionButtonStyle(prominent: true, compact: true))
    .accessibilityIdentifier("media.single.play")
  }

  private var soundButton: some View {
    Button {
      onSoundInteraction()
      state.cycleSound(asset.id)
    } label: {
      Label(MediaPlaybackL10n.text(soundMode.buttonTitleKey), systemImage: soundMode.symbol)
        .font(ViewerUIMetrics.font(size: 12, weight: .semibold))
        .viewerFrame(minHeight: 24).fixedSize()
    }
    .buttonStyle(ViewerActionButtonStyle(prominent: soundMode == .session, compact: true))
    .viewerHelp(MediaPlaybackL10n.text("single.sound.help"))
    .accessibilityValue(MediaPlaybackL10n.text(soundMode.valueKey))
    .accessibilityAddTraits(soundMode == .session ? .isSelected : [])
    .accessibilityIdentifier("media.single.sound")
  }
}

struct VideoRepeatButton: View {
  @Binding var isEnabled: Bool

  var body: some View {
    Button { isEnabled.toggle() } label: {
      Label(MediaPlaybackL10n.text("video.repeat"), systemImage: isEnabled ? "repeat.1" : "repeat")
        .fixedSize()
    }
    .buttonStyle(ViewerActionButtonStyle(prominent: isEnabled, compact: true))
    .viewerHelp(MediaPlaybackL10n.text("video.repeat.help"))
    .accessibilityAddTraits(isEnabled ? .isSelected : [])
    .accessibilityIdentifier("media.video.repeat")
  }
}

private extension MediaSoundMode {
  var buttonTitleKey: String {
    switch self {
    case .muted: "single.unmute"
    case .currentFile: "single.keepSound"
    case .session: "single.sessionSound"
    }
  }
  var valueKey: String {
    switch self {
    case .muted: "single.sound.muted"
    case .currentFile: "single.sound.current"
    case .session: "single.sessionSound"
    }
  }
  var symbol: String {
    switch self {
    case .muted: "speaker.slash.fill"
    case .currentFile: "speaker.wave.2.fill"
    case .session: "speaker.wave.2.circle.fill"
    }
  }
}

/// Settings and the main viewer share the same persisted preference.
struct SingleMediaPlaybackOptions: View {
  @Binding var autoplay: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(MediaPlaybackL10n.text("single.setting"))
        .fixedSize(horizontal: false, vertical: true)
      Picker(MediaPlaybackL10n.text("single.setting"), selection: $autoplay) {
        Text(MediaPlaybackL10n.text("single.automatic")).tag(true)
        Text(MediaPlaybackL10n.text("single.manual")).tag(false)
      }
      .labelsHidden()
      .frame(maxWidth: .infinity)
      .accessibilityIdentifier("settings.mediaPlayback")
      Text(MediaPlaybackL10n.text("single.autoplay.help"))
        .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}
