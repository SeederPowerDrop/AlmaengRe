import SwiftUI

@MainActor private final class FileSharePopoverReference: ObservableObject {
  weak var view: NSView?
}

private struct FileSharePopoverAnchor: NSViewRepresentable {
  let reference: FileSharePopoverReference
  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    reference.view = view
    return view
  }
  func updateNSView(_ nsView: NSView, context: Context) { reference.view = nsView }
}

struct FileTransferToolbarControls: View {
  @ObservedObject var store: AppStore
  @ObservedObject private var sharing = FileSharingService.shared
  @StateObject private var anchor = FileSharePopoverReference()

  var body: some View {
    // A Group lets ToolbarItemGroup retain independent native items and their
    // overflow menu actions. A single HStack merges them into one toolbar item.
    Group {
      Menu {
        MediaConversionMenuItems(store: store)
      } label: {
        Label(BatchActionsL10n.text("export.toolbar"), systemImage: "arrow.triangle.2.circlepath")
      }
      .labelStyle(.iconOnly)
      .help(BatchActionsL10n.text("export.toolbar"))
      .accessibilityIdentifier("toolbar.export")
      .disabled(!store.canPresentMediaConversion || sharing.isSharing)

      Button {
        DispatchQueue.main.async { store.shareSelectedFiles(from: anchor.view) }
      } label: {
        Label(BatchActionsL10n.text("share.toolbar"), systemImage: "square.and.arrow.up")
          .background(FileSharePopoverAnchor(reference: anchor).allowsHitTesting(false))
      }
      .labelStyle(.iconOnly)
      .help(BatchActionsL10n.text("share.toolbar"))
      .accessibilityIdentifier("toolbar.share")
      .disabled(!store.canStartBatchOperation || sharing.isSharing)
    }
  }
}

/// Reuse the existing photo and motion workflows from both entry points.
struct MediaConversionMenuItems: View {
  @ObservedObject var store: AppStore

  var body: some View {
    Button { store.presentBatchExport() } label: {
      Label(BatchActionsL10n.text("export.menu"), systemImage: "photo.on.rectangle.angled")
    }
    .disabled(!store.canExportBatchImages() || ExportFormat.available.isEmpty)
    Button { store.presentSelectedMotionConversion() } label: {
      Label(MotionMediaL10n.text("editor.open"), systemImage: "film.stack")
    }
    .disabled(!store.canConvertSelectedMotionMedia)
  }
}

/// The same destinations apply to completed export files; failures are excluded
/// by the caller, and persistent output files remain available to photo catalogs.
struct FileShareDestinationMenu: View {
  let urls: [URL]
  @ObservedObject private var sharing = FileSharingService.shared
  var body: some View {
    Menu(BatchActionsL10n.text("share.menu")) {
      Button(BatchActionsL10n.text("share.system")) { sharing.share(urls: urls) }
      Button(BatchActionsL10n.text("share.airdrop")) { sharing.airDrop(urls: urls) }
        .disabled(!sharing.canAirDrop(urls))
      Button(BatchActionsL10n.text("share.application")) { sharing.chooseApplication(urls: urls) }
      Divider()
      Button(BatchActionsL10n.text("share.reveal")) { sharing.reveal(urls: urls) }
    }
    .disabled(sharing.isSharing || urls.isEmpty)
    .fixedSize()
    .accessibilityIdentifier("share.exportedFiles")
  }
}
