import SwiftUI

struct EditedImageSaveRequest: Identifiable {
  let id = UUID()
  let asset: ImageAsset
  let adjustments: ImageAdjustments
  let version: BatchFileOperationSourceSnapshot?
  let originalFormat: ExportFormat?

  init(asset: ImageAsset, adjustments: ImageAdjustments) {
    self.asset = asset
    self.adjustments = adjustments
    version = try? .capture(asset.url)
    originalFormat = version != nil && !asset.isReadOnly ? ExportFormat.overwriteFormat(for: asset.url) : nil
  }
}

struct EditedImageSaveSheet: View {
  let request: EditedImageSaveRequest
  let save: (Bool, ExportFormat, Double) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var overwrite = false
  @State private var format: ExportFormat
  @State private var quality: Double

  init(request: EditedImageSaveRequest, format: ExportFormat, quality: Double,
    save: @escaping (Bool, ExportFormat, Double) -> Void) {
    self.request = request
    self.save = save
    _format = State(initialValue: ExportFormat.available.contains(format) ? format : ExportFormat.available.first ?? .png)
    _quality = State(initialValue: quality)
  }

  var body: some View {
    let selected = overwrite ? request.originalFormat ?? format : format
    VStack(alignment: .leading, spacing: 14) {
      Text(L10n.text("edited.save.title")).font(.headline)
      Text(verbatim: request.asset.filename).lineLimit(2).truncationMode(.middle)
      Picker(L10n.text("저장"), selection: $overwrite) {
        Text(L10n.text("edited.save.copy")).tag(false)
        Text(L10n.text("edited.save.replace")).tag(true).disabled(request.originalFormat == nil)
      }.pickerStyle(.radioGroup).labelsHidden()
      if request.originalFormat == nil {
        Text(L10n.text("edited.save.copyOnly")).font(.callout).foregroundStyle(.secondary)
      }
      if overwrite {
        LabeledContent(L10n.text("형식"), value: selected.title)
      } else {
        Picker(L10n.text("형식"), selection: $format) {
          ForEach(ExportFormat.available) { Text(verbatim: $0.title).tag($0) }
        }
      }
      if selected.usesLossyQuality {
        HStack {
          Text(L10n.text("품질"))
          Slider(value: $quality, in: 0.1...1).accessibilityLabel(L10n.text("품질"))
          Text(quality, format: .percent.precision(.fractionLength(0))).monospacedDigit()
        }
      }
      HStack {
        Spacer()
        Button(L10n.text("취소")) { dismiss() }.keyboardShortcut(.cancelAction)
        Button(overwrite ? L10n.text("edited.save.replace") : L10n.text("edited.save.copy")) {
          save(overwrite, selected, quality)
        }.keyboardShortcut(.defaultAction)
      }
    }.padding(22).frame(minWidth: 400, idealWidth: 460)
  }
}
