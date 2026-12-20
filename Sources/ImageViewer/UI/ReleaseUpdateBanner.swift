import SwiftUI

struct ReleaseUpdateBanner: View {
  let status: AppUpdateCenter.Status
  let install: (ReleaseUpdate) -> Void
  let dismiss: () -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 12) {
        message.fixedSize()
        Spacer(minLength: 0)
        buttons.fixedSize()
      }
      VStack(alignment: .leading, spacing: 8) {
        message.fixedSize(horizontal: false, vertical: true)
        buttons
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .font(ViewerUIMetrics.font(size: 13, weight: .semibold))
    .viewerPadding(.horizontal, 16)
    .viewerPadding(.vertical, 9)
    .background(ViewerTheme.panel)
    .overlay(alignment: .bottom) { Divider() }
    .environment(\.layoutDirection, L10n.languageIdentifier == "ar" ? .rightToLeft : .leftToRight)
  }

  @ViewBuilder private var message: some View {
    switch status {
    case .available(let update, let busy):
      VStack(alignment: .leading, spacing: 3) {
        Text(verbatim: L10n.format("update.available", update.version))
        if busy || update.image != nil {
          Text(verbatim: L10n.text(busy ? "update.busy" : "update.restart"))
            .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
        }
      }
    case .checking: progress("update.checking")
    case .downloading: progress("update.download")
    case .current: Text(verbatim: L10n.text("update.current"))
    case .checkFailed: Text(verbatim: L10n.text("update.checkFailed"))
    case .installFailed: Text(verbatim: L10n.text("update.installFailed"))
    case .idle: EmptyView()
    }
  }

  private func progress(_ key: String) -> some View {
    HStack { ProgressView().controlSize(.small); Text(verbatim: L10n.text(key)) }
  }

  private var buttons: some View {
    HStack(spacing: 10) {
      if case .available(let update, _) = status {
        Link("GitHub", destination: update.notes)
        Button(L10n.text("update.later"), action: dismiss)
        if update.image != nil {
          Button(L10n.text("update.install")) { install(update) }
            .buttonStyle(ViewerActionButtonStyle(prominent: true, compact: true))
            .accessibilityIdentifier("update.install")
        }
      } else {
        if status == .installFailed || status == .checkFailed {
          Link("GitHub", destination: URL(string: ReleaseUpdate.repository + "/latest")!)
        }
        Button(L10n.text(status == .downloading || status == .checking ? "취소" : "확인"), action: dismiss)
      }
    }
    .buttonStyle(ViewerActionButtonStyle(compact: true))
  }
}
