import AppKit
import SwiftUI

/// Review and operate on the captured selection, even if the library later refreshes.
struct BatchFileOperationSheet: View {
  @ObservedObject var store: AppStore
  let request: BatchFileOperationRequest
  @Environment(\.dismiss) private var dismiss
  @Environment(\.locale) private var locale

  @State private var destinationFolder: URL?
  @State private var operation: BatchFileOperation
  @State private var transferOptions = BatchTransferOptions()
  @State private var showsTransferDetails = false
  @State private var securityScopedFolder: URL?
  @State private var plan: BatchFileOperationPlan?
  @State private var plannedRequest: PreviewRequest?
  @State private var previewGeneration = UUID()
  @State private var isPlanning = false
  @State private var planningError: String?
  @State private var progress = 0
  @State private var result: BatchFileOperationResult?
  @State private var operationTask: Task<Void, Never>?
  @State private var cancellationRequested = false
  @State private var destinationNames: [URL: String] = [:]
  @AppStorage("ImageViewer.FileOperationPreview.Mode.v1") private var previewMode = SelectedFilesPreviewMode.gallery
  @AppStorage("ImageViewer.FileOperationPreview.Sort.v1") private var previewSort = SelectedFilesPreviewSort.name
  @AppStorage("ImageViewer.FileOperationPreview.Ascending.v1") private var previewAscending = true

  init(store: AppStore, request: BatchFileOperationRequest) {
    self.store = store
    self.request = request
    _destinationFolder = State(initialValue: request.droppedFolder)
    _operation = State(initialValue: request.operation)
  }

  private struct PreviewRequest: Equatable, Sendable {
    let folder: URL?
    let operation: BatchFileOperation
    let options: BatchTransferOptions
  }

  private var previewRequest: PreviewRequest {
    var options = transferOptions
    if operation != .copy { options.conversion = nil }
    return PreviewRequest(folder: destinationFolder, operation: operation, options: options)
  }

  private var isRunning: Bool { operationTask != nil }
  private var operationKey: String {
    switch operation {
    case .copy: "copy"
    case .move: "move"
    case .trash: "trash"
    }
  }
  private var symbol: String {
    switch operation {
    case .copy: "doc.on.doc"
    case .move: "folder"
    case .trash: "trash"
    }
  }

  var body: some View {
    let _ = locale.identifier
    VStack(alignment: .leading, spacing: 16) {
      HStack(alignment: .firstTextBaseline) {
        Label(FileOperationsL10n.text(operationKey + ".title"), systemImage: symbol)
          .font(ViewerUIMetrics.font(.title2).bold())
        Spacer()
        Text(FileOperationsL10n.format("selected.count", request.assets.count))
          .foregroundStyle(.secondary).monospacedDigit()
      }

      if let result {
        resultView(result)
      } else {
        if request.droppedFolder != nil { transferForm }
        else {
          Text(FileOperationsL10n.text(operationKey + ".help"))
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          if operation != .trash { destinationPicker }
        }

        SelectedFilesPreview(assets: request.assets, operation: operation,
          destinationNames: destinationNames, thumbnailPipeline: store.thumbnailPipeline,
          pipeline: store.pipeline, mode: $previewMode, sort: $previewSort, ascending: $previewAscending)
          .disabled(isRunning)
          .overlay(alignment: .topTrailing) {
            if isPlanning { ProgressView().controlSize(.small).padding(.top, 38).padding(.trailing, 8) }
          }

        if let planningError {
          Label(planningError, systemImage: "exclamationmark.triangle")
            .font(ViewerUIMetrics.font(.callout)).foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
      }

      Divider()
      footer
    }
    .viewerPadding(20)
    .viewerFrame(minWidth: 620, idealWidth: 820, maxWidth: 1100, minHeight: 500, idealHeight: 640)
    .environment(\.layoutDirection, L10n.languageIdentifier == "ar" ? .rightToLeft : .leftToRight)
    .interactiveDismissDisabled(isRunning)
    .accessibilityIdentifier("fileOperation.sheet")
    .task(id: previewRequest) { await updatePreview(previewRequest) }
    .onDisappear {
      operationTask?.cancel()
      securityScopedFolder?.stopAccessingSecurityScopedResource()
    }
  }

  private var transferForm: some View {
    VStack(alignment: .leading, spacing: 10) {
      destinationPicker
      Picker(FileOperationsL10n.text("drop.operation"), selection: $operation) {
        Text(FileOperationsL10n.text("copy.apply")).tag(BatchFileOperation.copy)
        Text(FileOperationsL10n.text("move.apply")).tag(BatchFileOperation.move)
      }
      .pickerStyle(.segmented)
      .accessibilityIdentifier("folderDrop.operation")
      DisclosureGroup(FileOperationsL10n.text("drop.details"), isExpanded: $showsTransferDetails) {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 10) { nameField; prefixField; suffixField }
            .fixedSize(horizontal: true, vertical: false)
          VStack(spacing: 6) { nameField; prefixField; suffixField }
        }
        .padding(.top, 8)
        if operation == .copy && !request.assets.contains(where: \.isPlaybackMedia) && !ExportFormat.available.isEmpty {
          Picker(FileOperationsL10n.text("drop.format"), selection: $transferOptions.conversion) {
            Text(FileOperationsL10n.text("drop.keepFormat")).tag(nil as ExportFormat?)
            ForEach(ExportFormat.available) { format in Text(format.title).tag(Optional(format)) }
          }
          .accessibilityIdentifier("folderDrop.format")
        }
        if previewRequest.options.conversion == nil {
          Picker(L10n.text("확장자"), selection: $transferOptions.extensionMode) {
            ForEach(BatchRenameOptions.ExtensionMode.allCases) { mode in Text(mode.title).tag(mode) }
          }
          .accessibilityIdentifier("folderDrop.extension")
          if transferOptions.extensionMode == .custom {
            TextField(L10n.text("확장자"), text: $transferOptions.customExtension)
              .accessibilityIdentifier("folderDrop.customExtension")
          }
        } else {
          Text(FileOperationsL10n.text("drop.conversionHint"))
            .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .accessibilityIdentifier("folderDrop.details")
    }
    .disabled(isRunning)
  }

  private var nameField: some View {
    TextField(L10n.text("새 이름"), text: $transferOptions.newName)
      .frame(minWidth: 130, idealWidth: 200)
      .accessibilityIdentifier("folderDrop.name")
  }

  private var prefixField: some View {
    TextField(FileOperationsL10n.text("drop.prefix"), text: $transferOptions.prefix)
      .frame(minWidth: 110, idealWidth: 170)
      .accessibilityIdentifier("folderDrop.prefix")
  }

  private var suffixField: some View {
    TextField(FileOperationsL10n.text("drop.suffix"), text: $transferOptions.suffix)
      .frame(minWidth: 110, idealWidth: 170)
      .accessibilityIdentifier("folderDrop.suffix")
  }

  private var destinationPicker: some View {
    HStack(spacing: 12) {
      Image(systemName: "folder.fill").font(ViewerUIMetrics.font(.title2)).foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 4) {
        Text(FileOperationsL10n.text("destination.title")).font(ViewerUIMetrics.font(.headline))
        Text(destinationFolder?.path ?? FileOperationsL10n.text("destination.none"))
          .font(ViewerUIMetrics.font(.callout)).foregroundStyle(.secondary)
          .lineLimit(2).truncationMode(.middle)
          .viewerHelp(destinationFolder?.path ?? "")
          .accessibilityIdentifier("fileOperation.destination")
      }
      Spacer(minLength: 8)
      Button(FileOperationsL10n.text("destination.choose"), action: chooseDestination)
        .disabled(isRunning)
        .accessibilityIdentifier("fileOperation.chooseDestination")
    }
    .viewerPadding(12)
    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
  }

  private func resultView(_ result: BatchFileOperationResult) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Label(FileOperationsL10n.text("result.title"),
        systemImage: result.wasCancelled ? "stop.circle" :
          (result.failures.isEmpty ? "checkmark.circle" : "exclamationmark.triangle"))
        .font(ViewerUIMetrics.font(.headline))
      Text(FileOperationsL10n.format("result.summary", result.completed.count, result.failures.count))
        .monospacedDigit()
      if result.wasCancelled {
        Text(FileOperationsL10n.text("result.cancelled"))
          .font(ViewerUIMetrics.font(.callout)).foregroundStyle(.secondary)
        Text(FileOperationsL10n.format("result.remaining",
          max(0, request.assets.count - result.completed.count - result.failures.count)))
          .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary).monospacedDigit()
      }
      List {
        ForEach(Array(result.failures.enumerated()), id: \.offset) { _, failure in
          VStack(alignment: .leading, spacing: 4) {
            Label(sourceName(for: failure.sourceURL), systemImage: "exclamationmark.circle")
              .lineLimit(1).truncationMode(.middle)
            Text(failure.message).font(ViewerUIMetrics.font(.caption)).textSelection(.enabled)
          }
          .foregroundStyle(.red).viewerPadding(.vertical, 3)
        }
        ForEach(result.completed) { entry in
          VStack(alignment: .leading, spacing: 3) {
            Label(entry.displayName, systemImage: "checkmark.circle.fill")
              .lineLimit(1).truncationMode(.middle)
            if operation != .trash, let destination = entry.destinationURL {
              Text(destination.path).font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }
          }
          .viewerPadding(.vertical, 3)
        }
      }
    }
    .viewerFrame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private var footer: some View {
    HStack(spacing: 12) {
      if isRunning {
        VStack(alignment: .leading, spacing: 5) {
          Text(cancellationRequested ? FileOperationsL10n.text("progress.stopping") :
            FileOperationsL10n.format("progress", progress, request.assets.count))
            .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
          ProgressView(value: Double(progress), total: Double(max(1, request.assets.count)))
        }
        Spacer(minLength: 12)
        Button(FileOperationsL10n.text("action.stop")) {
          cancellationRequested = true
          operationTask?.cancel()
        }
        .disabled(cancellationRequested)
        .accessibilityIdentifier("fileOperation.stop")
      } else if result != nil {
        Spacer()
        Button(FileOperationsL10n.text("action.close")) { dismiss() }
          .keyboardShortcut(.defaultAction)
          .accessibilityIdentifier("fileOperation.close")
      } else {
        Spacer()
        Button(FileOperationsL10n.text("action.cancel"), role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(FileOperationsL10n.text(previewRequest.options.conversion != nil ? "drop.convertCopy" : operationKey + ".apply"),
          role: operation == .trash ? .destructive : nil, action: apply)
          .keyboardShortcut(.defaultAction)
          .disabled(isPlanning || planningError != nil || plan == nil || plannedRequest != previewRequest)
          .accessibilityIdentifier("fileOperation.apply")
      }
    }
  }

  private func sourceName(for url: URL) -> String {
    request.assets.first(where: { $0.url == url })?.filename ?? url.lastPathComponent
  }

  private func chooseDestination() {
    let panel = NSOpenPanel()
    panel.title = FileOperationsL10n.text("destination.title")
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.directoryURL = destinationFolder
    guard panel.runModal() == .OK, let folder = panel.url else { return }
    securityScopedFolder?.stopAccessingSecurityScopedResource()
    securityScopedFolder = folder.startAccessingSecurityScopedResource() ? folder : nil
    destinationFolder = folder
  }

  private func updatePreview(_ input: PreviewRequest) async {
    guard result == nil, !isRunning else { return }
    let generation = UUID()
    previewGeneration = generation
    defer {
      if previewGeneration == generation { isPlanning = false }
    }
    plan = nil
    destinationNames = [:]
    plannedRequest = nil
    planningError = nil
    guard input.operation == .trash || input.folder != nil else { return }
    isPlanning = true
    let assets = request.assets
    do {
      let worker = Task.detached(priority: .userInitiated) {
        try BatchFileOperationPlanner.plan(assets: assets, operation: input.operation,
          destinationFolder: input.folder, options: input.options)
      }
      let preview = try await withTaskCancellationHandler {
        try await worker.value
      } onCancel: {
        worker.cancel()
      }
      guard !Task.isCancelled, previewGeneration == generation else { return }
      plan = preview
      destinationNames = Dictionary(preview.entries.compactMap { entry in
        entry.destinationURL.map { (entry.sourceURL, $0.lastPathComponent) }
      }, uniquingKeysWith: { first, _ in first })
      plannedRequest = input
    } catch {
      guard !Task.isCancelled, previewGeneration == generation else { return }
      planningError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
  }

  private func apply() {
    guard let plan, !isPlanning, !isRunning, result == nil, planningError == nil,
      plannedRequest == previewRequest else { return }
    progress = 0
    cancellationRequested = false
    operationTask = Task {
      result = await store.performFileOperation(plan) { completed, _ in
        Task { @MainActor in progress = completed }
      }
      operationTask = nil
    }
  }
}
