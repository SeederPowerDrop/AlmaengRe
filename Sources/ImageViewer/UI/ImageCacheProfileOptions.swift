import SwiftUI

struct ImageCacheProfileOptions: View {
  @Binding var profile: ImageCacheProfile
  let loadingMode: ImageLoadingMode
  var physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Picker(L10n.text("cache.profile.title"), selection: $profile) {
        ForEach(ImageCacheProfile.allCases) { value in
          Text(verbatim: value.title).tag(value)
        }
      }
      .pickerStyle(.menu)
      .accessibilityIdentifier("settings.cache.profile")
      Text(verbatim: profile.detail)
      Text(verbatim: budgetText)
        .accessibilityIdentifier("settings.cache.profile.budget")
      Text(verbatim: L10n.text("cache.profile.help"))
        .font(ViewerUIMetrics.font(.caption))
        .foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var budgetText: String {
    let limits = AdaptiveLoadingPolicy.limits(mode: loadingMode,
      snapshot: ImageResourceSnapshot(physicalMemory: physicalMemory,
        activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount,
        appleSilicon: ImageLoadingPolicy.usesAppleSilicon),
      storage: .internalSSD, cacheProfile: profile)
    return L10n.format("cache.profile.budget",
      ByteCountFormatter.string(fromByteCount: Int64(limits.renderCacheBytes), countStyle: .memory),
      ByteCountFormatter.string(fromByteCount: Int64(limits.thumbnailCacheBytes), countStyle: .memory))
  }
}
