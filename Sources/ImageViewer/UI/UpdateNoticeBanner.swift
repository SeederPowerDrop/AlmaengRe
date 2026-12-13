import SwiftUI

struct UpdateNoticeBanner: View {
  let version: String
  let dismiss: () -> Void

  var body: some View {
    let summaryKey = "update.summary.\(version)"
    let summary = L10n.text(summaryKey)
    HStack(alignment: .center, spacing: 12) {
      Image(systemName: "checkmark.circle.fill")
        .font(ViewerUIMetrics.font(size: 17, weight: .semibold))
        .foregroundStyle(ViewerTheme.accent)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(verbatim: L10n.format("update.complete", version))
          .font(ViewerUIMetrics.font(size: 13, weight: .semibold))
          .accessibilityAddTraits(.isHeader)
        if summary != summaryKey {
          Text(verbatim: summary)
            .font(ViewerUIMetrics.font(.caption))
            .foregroundStyle(.secondary)
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      Button(L10n.text("확인"), action: dismiss)
        .buttonStyle(ViewerActionButtonStyle(compact: true))
        .fixedSize()
        .accessibilityIdentifier("update.dismiss")
    }
    .viewerPadding(.horizontal, 16)
    .viewerPadding(.vertical, 9)
    .background(ViewerTheme.panel)
    .overlay(alignment: .bottom) { Divider().allowsHitTesting(false) }
    .environment(\.layoutDirection, L10n.languageIdentifier == "ar" ? .rightToLeft : .leftToRight)
  }
}
