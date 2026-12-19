import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A nil asset scope exports all saved classifications. A supplied scope keeps
/// the current folder, filters and order, captured before asynchronous writing.
struct PhotoMarkCSVExportButton: View {
  @ObservedObject var marks: PhotoMarkStore
  var assets: [ImageAsset]? = nil
  @Binding var isExporting: Bool
  @State private var exportStatus: String?
  @State private var exportError = ""
  @State private var showsExportError = false

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Button(action: exportCSV) {
        Label(PhotoMarkReportL10n.text(assets == nil ? "export.title" : "export.currentTitle"),
          systemImage: "square.and.arrow.up")
      }
      .fixedSize(horizontal: true, vertical: false)
      .disabled(!marks.isReady || marks.classifiedFileCount == 0 || isExporting
        || marks.isRefreshingTracking || assets?.isEmpty == true)
      .viewerHelp(PhotoMarkReportL10n.text(assets == nil ? "export.detail" : "export.currentHelp"))
      .accessibilityIdentifier(assets == nil ? "classification.report.exportCSV" : "classification.current.exportCSV")
      if let exportStatus {
        Label(exportStatus, systemImage: "checkmark.circle")
          .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("classification.report.exportSuccess")
      }
    }
    .alert(PhotoMarkReportL10n.text("export.failure"), isPresented: $showsExportError) {
      Button(L10n.text("확인"), role: .cancel) {}
    } message: { Text(exportError) }
  }

  private func exportCSV() {
    guard !isExporting, marks.isReady else { return }
    let panel = NSSavePanel()
    panel.title = PhotoMarkReportL10n.text(assets == nil ? "export.title" : "export.currentTitle")
    panel.allowedContentTypes = [.commaSeparatedText]
    panel.canCreateDirectories = true
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    panel.nameFieldStringValue = PhotoMarkReportL10n.text("export.filename")
      + "-" + formatter.string(from: Date()) + ".csv"
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    let scope = assets
    isExporting = true
    exportStatus = nil
    Task {
      defer { isExporting = false }
      do {
        let count = try await marks.exportClassifications(to: destination, assets: scope)
        exportStatus = PhotoMarkReportL10n.format("export.successFormat", count)
      } catch {
        exportError = error.localizedDescription
        showsExportError = true
      }
    }
  }
}
