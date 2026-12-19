import SwiftUI

/// 몽땅보기와 좁은 썸네일 패널에서 같은 선택 작업을 제공합니다.
struct BatchActionsMenu: View {
  @ObservedObject var store: AppStore
  var compact = false

  // The sidebar menu's actions read the live selection when invoked.
  // Paging through photos usually changes none of the controls' eligibility.
  private struct ViewerInputs: Equatable {
    let store: ObjectIdentifier
    let language: String
    let count: Int
    let busy, empty, available, marking, readOnly, export: Bool
  }

  var body: some View {
    let inputs = compact && store.presentationMode == .viewer ? ViewerInputs(
      store: ObjectIdentifier(store), language: L10n.languageIdentifier, count: store.selectedURLs.count,
      busy: store.isBatchBusy, empty: store.assets.isEmpty, available: store.canStartBatchOperation,
      marking: store.canTogglePhotoMarking, readOnly: store.selectedAssets.contains(where: \.isReadOnly),
      export: store.canExportBatchImages()) : nil
    ViewerControlSurface(inputs: inputs) { menu }.equatable()
  }

  private var menu: some View {
    Menu {
      if store.presentationMode == .overview {
        SelectionViewingMenuItems(store: store)
        Divider()
      }
      Button { store.presentSelectionClassification() } label: {
        Label(BatchActionsL10n.text("classify.menu"), systemImage: "tag")
      }
      .disabled(!store.canStartBatchOperation || !store.canTogglePhotoMarking)
      Divider()
      FileOperationMenuItems(store: store)
      Divider()

      Button {
        store.presentBatchRename()
      } label: {
        Label(L10n.text("이름 일괄 변경…"), systemImage: "pencil.line")
      }
      .disabled(!store.canStartBatchOperation || store.selectedAssets.contains(where: \.isReadOnly))

      Button {
        store.presentBatchExport()
      } label: {
        Label(BatchActionsL10n.text("export.menu"), systemImage: "photo.on.rectangle.angled")
      }
      .disabled(!store.canExportBatchImages() || ExportFormat.available.isEmpty)

      Button { store.presentWatermark() } label: {
        Label(WatermarkL10n.text("menu"), systemImage: "signature")
      }.disabled(!store.canExportBatchImages() || ExportFormat.available.isEmpty)

      Button { store.shareSelectedFiles() } label: {
        Label(BatchActionsL10n.text("share.menu"), systemImage: "square.and.arrow.up")
      }
      .disabled(!store.canStartBatchOperation)

      Divider()

      Button(L10n.text("모두 선택")) {
        store.selectAllAssets()
      }
      .disabled(store.assets.isEmpty || store.isBatchBusy)

      Button(L10n.text("선택 해제")) {
        store.clearSelection()
      }
      .disabled(store.selectedURLs.isEmpty || store.isBatchBusy)
    } label: {
      if compact {
        Image(systemName: "ellipsis.circle")
      } else {
        Label(L10n.format("%d개 선택", store.selectedURLs.count), systemImage: "checkmark.circle")
          .monospacedDigit()
      }
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .accessibilityLabel(L10n.text("선택한 사진 작업"))
    .accessibilityValue(L10n.format("%d개 선택", store.selectedURLs.count))
    .viewerHelp(store.presentationMode == .overview
      ? BatchActionsL10n.text("selection.overviewHelp")
      : L10n.text("⌘ 클릭으로 추가 선택, ⇧ 클릭으로 범위 선택"))
  }
}

/// Keep file management in one compact menu alongside the image tools.
struct BatchQuickActionsView: View {
  enum Layout { case labels, icons, twoRows }

  @ObservedObject var store: AppStore
  var layout: Layout = .labels

  private enum Action: String, CaseIterable {
    case multiple, rename, copy, classify, export, watermark, share

    var symbol: String {
      switch self {
      case .multiple: "square.grid.2x2"
      case .copy: "doc.on.doc"
      case .classify: "tag"
      case .rename: "pencil.line"
      case .export: "photo.on.rectangle.angled"
      case .watermark: "signature"
      case .share: "square.and.arrow.up"
      }
    }

    var helpText: String {
      switch self {
      case .rename: ViewerTip.rename.text()
      case .export: ViewerTip.export.text()
      case .watermark: ViewerTip.watermark.text()
      case .share: ViewerTip.share.text()
      default: title
      }
    }

    var title: String {
      switch self {
      case .multiple: BatchActionsL10n.text("selection.view.multiple")
      case .copy: FileOperationsL10n.text("copy.apply")
      default: BatchActionsL10n.text("quick.\(rawValue)")
      }
    }
  }

  var body: some View {
    Group {
      if layout == .twoRows {
        Grid(horizontalSpacing: 6, verticalSpacing: 6) {
          GridRow { actionButton(.multiple); actionButton(.rename) }
          GridRow { actionButton(.copy); actionButton(.classify) }
          GridRow { actionButton(.export); actionButton(.watermark) }
          GridRow { actionButton(.share); fileManagementMenu }
        }
      } else {
        HStack(spacing: 6) {
          ForEach(Action.allCases, id: \.self) { actionButton($0) }
          fileManagementMenu
        }
      }
    }
    .buttonStyle(ViewerActionButtonStyle(compact: true))
    .fixedSize(horizontal: true, vertical: true)
  }

  private var fileManagementMenu: some View {
    Menu {
      FileOperationMenuItems(store: store)
    } label: {
      Group {
        if layout == .labels {
          Label(FileOperationsL10n.text("menu.title"), systemImage: "folder.badge.gearshape")
        } else {
          Image(systemName: "folder.badge.gearshape").viewerFrame(width: 16)
        }
      }
      .lineLimit(1)
      .viewerFrame(height: 28)
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
    .disabled(!store.canPerformFileOperation(.copy))
    .viewerHelp(FileOperationsL10n.text("menu.title"))
    .accessibilityLabel(FileOperationsL10n.text("menu.title"))
    .accessibilityIdentifier("batch.quick.files")
  }

  private func actionButton(_ action: Action) -> some View {
    Button {
      switch action {
      case .multiple: store.viewSelectedFiles(together: true)
      case .copy: store.presentFileOperation(.copy)
      case .classify: store.presentSelectionClassification()
      case .rename: store.presentBatchRename()
      case .export: store.presentBatchExport()
      case .watermark: store.presentWatermark()
      case .share: store.shareSelectedFiles()
      }
    } label: {
      Group {
        if layout == .labels {
          Label(action.title, systemImage: action.symbol)
        } else {
          Image(systemName: action.symbol)
            .viewerFrame(width: 16)
        }
      }
      .lineLimit(1)
      .viewerFrame(height: 28)
    }
    .disabled(isDisabled(action))
    .viewerHelp(action.helpText)
    .accessibilityLabel(action.title)
    .accessibilityIdentifier("batch.quick.\(action.rawValue)")
  }

  private func isDisabled(_ action: Action) -> Bool {
    switch action {
    case .multiple:
      !store.canViewSelectedFiles || !store.showsOverviewSelectionActions
    case .copy:
      !store.canPerformFileOperation(.copy)
    case .classify:
      !store.canStartBatchOperation || !store.canTogglePhotoMarking
    case .rename:
      !store.canStartBatchOperation || store.selectedAssets.contains(where: \.isReadOnly)
    case .export, .watermark:
      !store.canExportBatchImages() || ExportFormat.available.isEmpty
    case .share:
      !store.canStartBatchOperation
    }
  }
}

/// 이미 선택한 사진에서는 전체 선택을 유지하고, 다른 사진에서는 해당 사진을 대상으로 합니다.
struct BatchAssetContextMenu: View {
  @ObservedObject var store: AppStore
  let url: URL

  var body: some View {
    Button {
      store.prepareBatchContextSelection(url: url) { $0.presentSelectionClassification() }
    } label: {
      Label(BatchActionsL10n.text("classify.menu"), systemImage: "tag")
    }
    .disabled(!store.canStartBatchOperation(urls: [url]) || !store.canTogglePhotoMarking)
    Divider()
    FileOperationMenuItems(store: store, contextURL: url)
    Divider()

    Button {
      store.prepareBatchContextSelection(url: url) { $0.presentBatchRename() }
    } label: {
      Label(L10n.text("이름 일괄 변경…"), systemImage: "pencil.line")
    }
    .disabled(!store.canStartBatchOperation(urls: [url]) || isReadOnlySelection)

    Button {
      store.prepareBatchContextSelection(url: url) { $0.presentBatchExport() }
    } label: {
      Label(BatchActionsL10n.text("export.menu"), systemImage: "photo.on.rectangle.angled")
    }
    .disabled(!store.canExportBatchImages(urls: store.selectedURLs.contains(url) ? store.selectedURLs : [url]))

    Button {
      store.prepareBatchContextSelection(url: url) { $0.presentWatermark() }
    } label: {
      Label(WatermarkL10n.text("menu"), systemImage: "signature")
    }.disabled(!store.canExportBatchImages(urls: store.selectedURLs.contains(url) ? store.selectedURLs : [url]))

    if store.currentAsset?.url == url && store.canOpenMotionMedia {
      Button(MotionMediaL10n.text("editor.open")) { store.presentMotionMedia() }
    }

    Button {
      store.prepareBatchContextSelection(url: url) { $0.shareSelectedFiles() }
    } label: {
      Label(BatchActionsL10n.text("share.menu"), systemImage: "square.and.arrow.up")
    }
    .disabled(!store.canStartBatchOperation(urls: [url]))
    Button {
      store.openSelectedFilesWithApplication(urls: store.selectedURLs.contains(url) ? store.selectedURLs : [url])
    } label: {
      Label(BatchActionsL10n.text("share.application"), systemImage: "arrow.up.forward.app")
    }
    .disabled(!store.canStartBatchOperation(urls: store.selectedURLs.contains(url) ? store.selectedURLs : [url]))
  }

  private var isReadOnlySelection: Bool {
    guard let asset = store.visibleAsset(at: url) else { return true }
    return asset.isReadOnly || (store.selectedURLs.contains(asset.url)
      && store.selectedAssets.contains(where: \.isReadOnly))
  }
}

/// A context action keeps an existing multi-selection when its item is already selected.
struct FileOperationMenuItems: View {
  @ObservedObject var store: AppStore
  var contextURL: URL? = nil

  var body: some View {
    action(.copy, key: "copy.menu", symbol: "doc.on.doc")
    action(.move, key: "move.menu", symbol: "folder")
    action(.trash, key: "trash.menu", symbol: "trash")
  }

  private var targetURLs: Set<URL>? {
    guard let contextURL else { return nil }
    return store.selectedURLs.contains(contextURL) ? store.selectedURLs : [contextURL]
  }

  private func action(_ operation: BatchFileOperation, key: String, symbol: String) -> some View {
    Button(role: operation == .trash ? .destructive : nil) {
      if let contextURL {
        store.prepareBatchContextSelection(url: contextURL) { $0.presentFileOperation(operation) }
      } else {
        store.presentFileOperation(operation)
      }
    } label: {
      Label(FileOperationsL10n.text(key), systemImage: symbol)
    }
    .disabled(!store.canPerformFileOperation(operation, urls: targetURLs))
  }
}

/// Map actions use the explicitly indicated area or pin, never a hidden thumbnail selection.
struct MapBatchActionsMenu: View {
  @ObservedObject var store: AppStore
  let urls: Set<URL>
  let title: String

  var body: some View {
    Menu {
      Button(L10n.text("이름 일괄 변경…")) { store.presentBatchRename(urls: urls) }
        .disabled(store.batchTargets(urls: urls).contains(where: \.isReadOnly))
      Button(BatchActionsL10n.text("export.menu")) { store.presentBatchExport(urls: urls) }
        .disabled(!store.canExportBatchImages(urls: urls) || ExportFormat.available.isEmpty)
      Button(WatermarkL10n.text("menu")) { store.presentWatermark(urls: urls) }
        .disabled(!store.canExportBatchImages(urls: urls) || ExportFormat.available.isEmpty)
      Button(BatchActionsL10n.text("share.menu")) { store.shareSelectedFiles(urls: urls) }
    } label: {
      Label(title, systemImage: "ellipsis.circle")
    }
    .disabled(!store.canStartBatchOperation(urls: urls))
  }
}
