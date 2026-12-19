import SwiftUI

/// A browser over the captured selection, not a second library selection.
struct SelectedFilesPreview: View {
  let operation: BatchFileOperation
  let destinationNames: [URL: String]
  let thumbnailPipeline: ThumbnailPipeline
  let pipeline: ImagePipeline
  @Binding var mode: SelectedFilesPreviewMode
  @Binding var sort: SelectedFilesPreviewSort
  @Binding var ascending: Bool
  @StateObject private var catalog: SelectedFilesPreviewCatalog
  @State private var focusedID: URL?
  @State private var showsInformation = false
  @Environment(\.locale) private var locale

  init(assets: [ImageAsset], operation: BatchFileOperation, destinationNames: [URL: String],
    thumbnailPipeline: ThumbnailPipeline, pipeline: ImagePipeline,
    mode: Binding<SelectedFilesPreviewMode>, sort: Binding<SelectedFilesPreviewSort>, ascending: Binding<Bool>) {
    self.operation = operation; self.destinationNames = destinationNames
    self.thumbnailPipeline = thumbnailPipeline; self.pipeline = pipeline
    _mode = mode; _sort = sort; _ascending = ascending
    _catalog = StateObject(wrappedValue: SelectedFilesPreviewCatalog(assets: assets))
    _focusedID = State(initialValue: assets.first?.id)
  }

  private var focusedAsset: ImageAsset? { focusedID.flatMap { catalog.assetsByID[$0] } }

  var body: some View {
    let _ = locale.identifier
    VStack(alignment: .leading, spacing: 10) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) { heading; Spacer(minLength: 8); controls }
        VStack(alignment: .leading, spacing: 8) { heading; controls }
      }
      Group {
        switch mode {
        case .gallery: gallery
        case .list: fileList
        case .details: details
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .clipped()
      .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.18)))
      if let asset = focusedAsset {
        HStack(spacing: 10) {
          thumbnail(asset, pixels: 128).frame(width: 52, height: 44)
          VStack(alignment: .leading, spacing: 3) {
            Text(asset.filename).lineLimit(1).truncationMode(.middle)
            Text(verbatim: "\(asset.fileExtension.uppercased()) · \(asset.formattedFileSize)")
              .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
          }
          Spacer(minLength: 8)
          informationButton
        }
        .accessibilityIdentifier("selectionPreview.focusedFile")
      }
    }
    .accessibilityIdentifier("selectionPreview.browser")
    .task(id: SelectedFilesPreviewOrdering(field: sort, ascending: ascending)) {
      await catalog.sort(SelectedFilesPreviewOrdering(field: sort, ascending: ascending))
    }
    .popover(isPresented: $showsInformation) {
      if let asset = focusedAsset {
        SelectedFilePreviewInformation(asset: asset, pipeline: pipeline,
          thumbnailPipeline: thumbnailPipeline).id(asset.id)
          .onExitCommand { showsInformation = false }
      }
    }
  }

  private var heading: some View {
    Text(FileOperationsL10n.text("preview.title")).font(ViewerUIMetrics.font(.headline)).fixedSize()
  }

  private var controls: some View {
    HStack(spacing: 10) {
      Picker(FileOperationsL10n.text("preview.view"), selection: $mode) {
        ForEach(SelectedFilesPreviewMode.allCases) { value in
          Image(systemName: value.symbol).tag(value).viewerHelp(value.title).accessibilityLabel(value.title)
        }
      }
      .pickerStyle(.segmented).labelsHidden().fixedSize()
      .accessibilityIdentifier("selectionPreview.mode")
      Menu {
        Picker(FileOperationsL10n.text("preview.sort"), selection: $sort) {
          ForEach(SelectedFilesPreviewSort.allCases) { value in Text(value.title).tag(value) }
        }
        .pickerStyle(.inline)
        Divider()
        Button(FileOperationsL10n.text(ascending ? "preview.descending" : "preview.ascending")) {
          ascending.toggle()
        }
      } label: {
        Label(sort.title, systemImage: ascending ? "arrow.up" : "arrow.down")
      }
      .fixedSize().accessibilityIdentifier("selectionPreview.sort")
      .viewerHelp(FileOperationsL10n.text("preview.sort"))
    }
  }

  private var informationButton: some View {
    Button { showsInformation = true } label: {
      Image(systemName: "info.circle").accessibilityLabel(FileOperationsL10n.text("preview.information"))
    }
    .viewerHelp(FileOperationsL10n.text("preview.information"))
    .accessibilityIdentifier("selectionPreview.information")
  }

  private var gallery: some View {
    ScrollView {
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 138, maximum: 210), spacing: 10)], spacing: 10) {
        ForEach(catalog.orderedAssets) { asset in
          Button { focusedID = asset.id } label: {
            VStack(alignment: .leading, spacing: 6) {
              thumbnail(asset, pixels: 384).frame(height: 112)
              Text(asset.filename).lineLimit(1).truncationMode(.middle)
              Text(asset.formattedFileSize).font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
              if let target = targetName(asset) {
                Text(target).font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
                  .lineLimit(1).truncationMode(.middle)
                  .viewerHelp(FileOperationsL10n.text("preview.destination") + ": " + target)
              }
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(focusedID == asset.id ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.05),
              in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(
              focusedID == asset.id ? Color.accentColor : Color.clear, lineWidth: 2))
          }
          .buttonStyle(.plain).viewerHelp(asset.url.path)
          .accessibilityIdentifier("selectionPreview.asset." + asset.id.absoluteString)
          .simultaneousGesture(TapGesture(count: 2).onEnded { focusedID = asset.id; showsInformation = true })
        }
      }.padding(10)
    }
  }

  private var fileList: some View {
    List(catalog.orderedAssets, selection: $focusedID) { asset in
      HStack(spacing: 10) {
        thumbnail(asset, pixels: 128).frame(width: 50, height: 40)
        VStack(alignment: .leading, spacing: 3) {
          Text(asset.filename).lineLimit(1).truncationMode(.middle)
          if let target = targetName(asset) {
            Text(target).font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
              .lineLimit(1).truncationMode(.middle)
          }
        }
        Spacer(minLength: 8)
        Text(asset.formattedFileSize).foregroundStyle(.secondary).monospacedDigit()
      }
      .tag(asset.id).viewerHelp(asset.url.path)
    }
    .listStyle(.inset)
  }

  private var details: some View {
    GeometryReader { geometry in
      // AppKit adds cell spacing to the declared column widths. Reserve that
      // space so both ends of the table remain visible in narrow RTL/LTR sheets.
      let available = max(0, geometry.size.width - 104)
      Table(catalog.orderedAssets, selection: $focusedID) {
        TableColumn(FileOperationsL10n.text("preview.name")) { (asset: ImageAsset) in
          HStack(spacing: 7) {
            thumbnail(asset, pixels: 128).frame(width: 30, height: 28)
            Text(asset.filename).lineLimit(1).truncationMode(.middle).viewerHelp(asset.url.path)
          }
        }.width(available * 0.30)
        TableColumn(FileOperationsL10n.text("preview.kind")) { asset in Text(asset.fileExtension.uppercased()) }
          .width(available * 0.10)
        TableColumn(FileOperationsL10n.text("preview.modified")) { asset in
          if let date = asset.modificationDate {
            Text(verbatim: date.formatted(date: .numeric, time: .omitted))
              .viewerHelp(date.formatted(date: .abbreviated, time: .shortened))
          }
          else { Text(verbatim: "—") }
        }.width(available * 0.20)
        TableColumn(FileOperationsL10n.text("preview.size")) { asset in Text(asset.formattedFileSize).monospacedDigit() }
          .width(available * 0.14)
        TableColumn(FileOperationsL10n.text("preview.destination")) { asset in
          Text(targetName(asset) ?? "—").lineLimit(1).truncationMode(.middle)
            .viewerHelp(targetName(asset) ?? "—")
        }.width(available * 0.26)
      }
    }
  }

  private func targetName(_ asset: ImageAsset) -> String? {
    operation == .trash ? FileOperationsL10n.text("trash.apply")
      : destinationNames[asset.url.standardizedFileURL]
  }

  private func thumbnail(_ asset: ImageAsset, pixels: Int) -> some View {
    ThumbnailImageView(asset: asset, thumbnailPipeline: thumbnailPipeline, pipeline: pipeline,
      maxPixelSize: pixels, prefersCompactPreview: true)
      .clipShape(RoundedRectangle(cornerRadius: 4)).accessibilityHidden(true)
  }
}

private struct SelectedFilePreviewInformation: View {
  let asset: ImageAsset
  let pipeline: ImagePipeline
  let thumbnailPipeline: ThumbnailPipeline
  @State private var metadata: ImageMetadata?
  @State private var finished = false
  @Environment(\.locale) private var locale

  var body: some View {
    let _ = locale.identifier
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        Text(FileOperationsL10n.text("preview.information")).font(ViewerUIMetrics.font(.headline))
        ThumbnailImageView(asset: asset, thumbnailPipeline: thumbnailPipeline, pipeline: pipeline,
          maxPixelSize: 512, prefersCompactPreview: true).frame(height: 170)
        Text(asset.filename).font(ViewerUIMetrics.font(.headline)).textSelection(.enabled)
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 9) {
          row("preview.kind", asset.fileExtension.uppercased())
          row("preview.size", asset.formattedFileSize)
          row("preview.created", date(asset.creationDate))
          row("preview.modified", date(asset.modificationDate))
          if let metadata {
            row("preview.dimensions", metadata.dimensionsDescription)
            row("preview.captured", metadata.capturedAt ?? "—")
            row("preview.camera", [metadata.cameraMake, metadata.cameraModel].compactMap { $0 }.joined(separator: " "))
            row("preview.lens", metadata.lensModel ?? "—")
            if let iso = metadata.iso { informationRow(L10n.text("감도"), "ISO \(iso)") }
            if let aperture = metadata.aperture {
              informationRow(L10n.text("조리개"), "ƒ/" + aperture.formatted(.number.precision(.fractionLength(1))))
            }
            if let exposure = metadata.exposureTime, exposure > 0 {
              informationRow(L10n.text("셔터"), exposure < 1
                ? "1/" + (1 / exposure).formatted(.number.precision(.fractionLength(0))) + " s"
                : exposure.formatted(.number.precision(.fractionLength(2))) + " s")
            }
            if let focalLength = metadata.focalLength {
              informationRow(L10n.text("초점 거리"), focalLength.formatted(.number.precision(.fractionLength(1))) + " mm")
            }
          }
        }
        if !finished { ProgressView().controlSize(.small) }
        else if metadata == nil {
          Text(FileOperationsL10n.text("preview.metadataUnavailable"))
            .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
        }
        Text(FileOperationsL10n.text("preview.path")).foregroundStyle(.secondary)
        Text(asset.url.path).font(ViewerUIMetrics.font(.caption)).textSelection(.enabled)
      }
      .padding(18).frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(width: 380, height: 520)
    .task(id: asset.id) {
      do {
        try await Task.sleep(for: .milliseconds(120))
        let value = try await pipeline.metadata(for: asset.url)
        guard !Task.isCancelled else { return }
        metadata = value; finished = true
      } catch { if !Task.isCancelled { finished = true } }
    }
  }

  private func date(_ value: Date?) -> String {
    value?.formatted(date: .abbreviated, time: .shortened) ?? "—"
  }
  private func row(_ key: String, _ value: String) -> some View {
    informationRow(FileOperationsL10n.text(key), value)
  }
  private func informationRow(_ title: String, _ value: String) -> some View {
    GridRow(alignment: .top) {
      Text(title).foregroundStyle(.secondary)
      Text(value.isEmpty ? "—" : value).textSelection(.enabled)
    }
  }
}
