import SwiftUI

/// A single contextual action group; an empty stack keeps the footer slider's
/// structural identity stable as selection crosses the two-file threshold.
struct OverviewSelectionActions: View {
  @ObservedObject var store: AppStore

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if store.showsOverviewSelectionActions {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 12) {
            BatchActionsMenu(store: store)
            BatchQuickActionsView(store: store)
          }
          HStack(spacing: 8) {
            BatchActionsMenu(store: store, compact: true)
            BatchQuickActionsView(store: store, layout: .icons)
          }
          VStack(alignment: .leading, spacing: 6) {
            BatchActionsMenu(store: store)
            ViewThatFits(in: .horizontal) {
              BatchQuickActionsView(store: store, layout: .icons)
              BatchQuickActionsView(store: store, layout: .twoRows)
            }
          }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("overview.selectionActions")
      }
    }
  }
}

struct SelectionViewingBanner: View {
  @ObservedObject var store: AppStore

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 12) {
        title
        Spacer(minLength: 8)
        returnButton
      }
      VStack(alignment: .leading, spacing: 8) {
        title
        returnButton
      }
    }
    .font(ViewerUIMetrics.font(size: 12))
    .controlSize(.small)
    .viewerPadding(.horizontal, 12)
    .viewerPadding(.vertical, 8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(ViewerTheme.panelGradient)
  }

  private var title: some View {
    Label(BatchActionsL10n.format("selection.view.active", store.assets.count),
      systemImage: "checkmark.circle.fill")
      .fixedSize(horizontal: false, vertical: true)
  }

  private var returnButton: some View {
    Button { store.returnToOverview() } label: {
      Label(BatchActionsL10n.text("selection.view.return"), systemImage: "square.grid.3x3")
    }
    .buttonStyle(ViewerActionButtonStyle())
    .viewerHelp(BatchActionsL10n.text("selection.view.help"))
  }
}

struct SelectionViewingMenuItems: View {
  @ObservedObject var store: AppStore
  var body: some View {
    Button { store.viewSelectedFiles(together: true) } label: {
      Label(BatchActionsL10n.text("selection.view.multiple"), systemImage: "square.grid.2x2")
    }
    .disabled(!store.canViewSelectedFiles || !store.showsOverviewSelectionActions)
  }
}
