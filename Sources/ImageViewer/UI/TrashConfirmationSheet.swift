import SwiftUI

struct TrashConfirmationSheet: View {
  @ObservedObject var store: AppStore
  let request: BatchFileOperationRequest
  @Environment(\.dismiss) private var dismiss
  @State private var skipFurtherConfirmations = false

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label(FileOperationsL10n.text("trash.title"), systemImage: "trash")
        .font(ViewerUIMetrics.font(.title2).bold())
      Text(FileOperationsL10n.format("trash.confirm", request.assets.count))
        .font(ViewerUIMetrics.font(.headline))
        .fixedSize(horizontal: false, vertical: true)
      Text(FileOperationsL10n.text("trash.help"))
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 6) {
          ForEach(request.assets) { asset in
            Text(asset.filename).lineLimit(1).truncationMode(.middle).viewerHelp(asset.filename)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }.frame(height: 90)
      Toggle(isOn: $skipFurtherConfirmations) {
        Text(FileOperationsL10n.text("trash.skipThisRun"))
          .fixedSize(horizontal: false, vertical: true)
      }
      .toggleStyle(.checkbox)
      .accessibilityIdentifier("trash.skipThisRun")
      Text(FileOperationsL10n.text("trash.skipThisRun.help"))
        .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Divider()
      ViewThatFits(in: .horizontal) {
        HStack { Spacer(); cancelButton; trashButton }
        VStack(alignment: .trailing) { trashButton; cancelButton }
          .frame(maxWidth: .infinity, alignment: .trailing)
      }
    }
    .viewerPadding(20)
    .viewerFrame(width: 520)
    .accessibilityIdentifier("trash.confirmation")
  }

  private var cancelButton: some View {
    Button(FileOperationsL10n.text("action.cancel"), role: .cancel) { dismiss() }
      .keyboardShortcut(.cancelAction)
  }

  private var trashButton: some View {
    Button(FileOperationsL10n.text("trash.apply"), role: .destructive) {
      store.confirmTrash(requestID: request.id, skipFurtherConfirmations: skipFurtherConfirmations)
    }
    .keyboardShortcut(.defaultAction)
    .accessibilityIdentifier("trash.confirm")
  }
}
