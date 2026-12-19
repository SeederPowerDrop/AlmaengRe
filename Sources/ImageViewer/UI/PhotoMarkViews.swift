import AppKit
import SwiftUI

/// No keyboard shortcuts are attached to these buttons: the window's existing
/// event monitor owns plain-key routing and leaves text entry alone.
struct PhotoMarkPanel: View {
  @ObservedObject var store: AppStore
  @ObservedObject var marks: PhotoMarkStore
  @ObservedObject var shortcuts: ShortcutStore

  @State private var showsHelp = false

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      ViewThatFits(in: .horizontal) {
        header(includesComparisonTarget: true)
        VStack(alignment: .leading, spacing: 5) {
          header(includesComparisonTarget: false)
          if store.presentationMode == .folderComparison { targetPicker }
        }
      }
      ViewThatFits(in: .horizontal) {
        keyboard(columns: 6).viewerFrame(minWidth: 620)
        keyboard(columns: 4)
      }
      if let error = marks.errorMessage {
        Text(error)
          .font(ViewerUIMetrics.font(.caption))
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
      }
    }
    .viewerPadding(.horizontal, 12)
    .viewerPadding(.vertical, 6)
    .viewerFrame(maxWidth: .infinity, alignment: .leading)
    .background(ViewerTheme.panelGradient)
  }

  private func header(includesComparisonTarget: Bool) -> some View {
    HStack(spacing: 8) {
      Label(PhotoMarkL10n.text("panel.title"), systemImage: "tag.fill")
        .fontWeight(.semibold)
        .foregroundStyle(ViewerTheme.accent)
        .fixedSize()
      if !marks.isReady && marks.errorMessage == nil {
        ProgressView().controlSize(.mini)
          .accessibilityLabel(PhotoMarkL10n.text("panel.loading"))
      }
      Text(targetDescription)
        .fontWeight(hasBatchSelection ? .semibold : .regular)
        .foregroundStyle(hasBatchSelection ? ViewerTheme.accent : Color.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .viewerHelp(targetDescription)
        .accessibilityIdentifier("photoMark.targetSummary")
        .viewerFrame(maxWidth: .infinity, alignment: .leading)
      if includesComparisonTarget && store.presentationMode == .folderComparison { targetPicker }
      options
      closeButton
    }
    .font(ViewerUIMetrics.font(.caption))
  }

  private var options: some View {
    Menu {
      Button { store.presentPhotoMarkEditor() } label: {
        Label(PhotoMarkL10n.text("labels.edit"), systemImage: "pencil")
      }
      .disabled(!store.canEditPhotoMarkLabels)
      Button { store.showsPhotoMarkTrackingReport = true } label: {
        Label(BatchActionsL10n.text("report.menu"), systemImage: "doc.text.magnifyingglass")
      }
      .disabled(!store.canEditPhotoMarkLabels)
      Button { showsHelp = true } label: {
        Label(PhotoMarkL10n.text("panel.controls"), systemImage: "questionmark.circle")
      }
    } label: {
      Image(systemName: "ellipsis.circle")
        .accessibilityLabel(PhotoMarkL10n.text("panel.options"))
    }
    .menuIndicator(.hidden)
    .menuStyle(.borderlessButton)
    .fixedSize()
    .viewerHelp(PhotoMarkL10n.text("panel.options"))
    .accessibilityIdentifier("photoMark.panel.options")
    .popover(isPresented: $showsHelp, arrowEdge: .top) {
      VStack(alignment: .leading, spacing: 8) {
        Text(PhotoMarkL10n.text("panel.controls")).font(.headline)
        Text(store.presentationMode == .viewer && store.imagesPerPage > 1
          ? ViewerNavigationHintText.markingPanelHint(shortcuts: shortcuts)
          : PhotoMarkL10n.text(store.presentationMode == .overview ? "panel.gridHint" : "panel.hint"))
        if store.presentationMode == .overview || (store.presentationMode == .viewer && store.imagesPerPage > 1) {
          Text(PhotoMarkL10n.text("panel.selectionHint"))
        }
        if hasActiveFilter {
          Text(PhotoMarkL10n.text("panel.filterStable"))
        }
      }
      .font(ViewerUIMetrics.font(.caption))
      .fixedSize(horizontal: false, vertical: true)
      .viewerPadding(12)
      .viewerFrame(width: 320, alignment: .leading)
    }
  }

  private var hasActiveFilter: Bool {
    if store.presentationMode == .folderComparison {
      return store.folderComparison.first.photoMarkFilter.isActive || store.folderComparison.second.photoMarkFilter.isActive
    }
    return store.photoMarkFilter.isActive
  }

  private var targetPicker: some View {
    HStack(spacing: 10) {
      Text(PhotoMarkL10n.text("target.title"))
        .font(ViewerUIMetrics.font(.caption).weight(.medium))
      Picker(PhotoMarkL10n.text("target.title"), selection: Binding(
        get: { store.folderComparison.photoMarkTarget },
        set: {
          store.folderComparison.photoMarkTarget = $0
          store.clearPhotoMarkTextFocus(in: NSApp?.keyWindow)
        }
      )) {
        ForEach(ComparisonPhotoMarkTarget.allCases) { target in
          Text(target.title).tag(target)
        }
      }
      .labelsHidden()
      .pickerStyle(.segmented)
      .viewerFrame(width: 270)
      .disabled(!store.canTogglePhotoMarking)
      .viewerHelp(PhotoMarkL10n.text("target.help"))
      .accessibilityIdentifier("comparison.photoMarkTarget")
    }
  }

  private func keyboard(columns: Int) -> some View {
    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 44), spacing: 5), count: columns), spacing: 4) {
      ForEach(PhotoMarkSlot.allCases, id: \.self) { slot in
        let state = store.photoMarkSelectionState(for: slot)
        let selected = state != .none
        let color = marks.color(for: slot)
        Button { store.togglePhotoMark(slot) } label: {
          HStack(spacing: 5) {
            PhotoMarkKeycap(key: slot.keyLabel, isSelected: selected, color: color, width: 18, height: 18)
            Text(displayName(for: slot, marks: marks))
              .font(ViewerUIMetrics.font(size: 11, weight: selected ? .semibold : .regular))
              .lineLimit(1)
              .minimumScaleFactor(0.75)
              .truncationMode(.tail)
              .viewerFrame(maxWidth: .infinity, alignment: .leading)
            if selected {
              Image(systemName: state == .mixed ? "minus" : "checkmark")
                .font(ViewerUIMetrics.font(size: 9, weight: .bold))
                .foregroundStyle(color.tint)
                .viewerFrame(width: 10)
            }
          }
          .viewerPadding(.horizontal, 5)
          .viewerFrame(height: 24)
          .foregroundStyle(Color.primary)
          .background {
            RoundedRectangle(cornerRadius: 6).fill(ViewerTheme.controlFill)
              .overlay {
                RoundedRectangle(cornerRadius: 6).fill(color.tint.opacity(selected ? 0.18 : 0.045))
              }
          }
          .overlay {
            RoundedRectangle(cornerRadius: 6)
              .strokeBorder(color.tint.opacity(selected ? 0.85 : 0.25), lineWidth: selected ? 1.5 : 1)
          }
          .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(!store.canMarkPhoto)
        .viewerHelp(PhotoMarkL10n.format(state == .all ? "mark.removeHelpFormat" : "mark.addHelpFormat",
          slot.keyLabel, displayName(for: slot, marks: marks)))
        .accessibilityLabel("\(slot.keyLabel) · \(displayName(for: slot, marks: marks))")
        .accessibilityValue("\(state == .mixed ? PhotoMarkL10n.text("target.mixed") : L10n.text(selected ? "선택됨" : "선택 안 됨")), \(color.title)")
        .accessibilityAddTraits(state == .all ? [.isSelected] : [])
        .accessibilityIdentifier("photoMark.panel.\(slot.rawValue)")
      }
    }
    .accessibilityHint(PhotoMarkL10n.text("panel.multipleHint"))
  }

  private var targetDescription: String {
    if store.presentationMode == .folderComparison {
      let comparison = store.folderComparison
      return comparison.photoMarkTarget.sides.map { side in
        "\(side.title(in: comparison.arrangement)) · \(comparison.pane(side).currentAsset?.filename ?? PhotoMarkL10n.text("panel.noPhoto"))"
      }.joined(separator: "  ·  ")
    }
    if hasBatchSelection {
      return PhotoMarkL10n.format("panel.selectionFormat", store.photoMarkAssets.count)
    }
    if (store.presentationMode == .viewer || store.presentationMode == .overview),
      !store.assets.isEmpty, store.photoMarkAssets.isEmpty {
      return PhotoMarkL10n.text("panel.noSelection")
    }
    return store.photoMarkAsset?.filename ?? PhotoMarkL10n.text("panel.noPhoto")
  }

  private var hasBatchSelection: Bool {
    store.presentationMode != .folderComparison && store.photoMarkAssets.count > 1
  }

  private var closeButton: some View {
    Button { store.togglePhotoMarking() } label: {
      Image(systemName: "xmark")
        .font(ViewerUIMetrics.font(size: 10, weight: .semibold))
        .viewerFrame(width: 22, height: 22)
        .background(ViewerTheme.controlFill, in: RoundedRectangle(cornerRadius: 6))
    }
    .buttonStyle(.plain)
    .foregroundStyle(.secondary)
    .viewerHelp(PhotoMarkL10n.text("panel.close"))
    .accessibilityLabel(PhotoMarkL10n.text("panel.close"))
  }
}

/// Unlike a card's Tags menu, this checkbox only chooses the files that the
/// shared classification panel and its keyboard shortcuts will act on.
struct PhotoMarkSelectionToggle: View {
  let asset: ImageAsset
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: isSelected ? "checkmark.square.fill" : "square")
        .font(ViewerUIMetrics.font(size: 15, weight: .medium))
        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
        .viewerFrame(width: 24, height: 24)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .viewerHelp(PhotoMarkL10n.text("selection.help"))
    .accessibilityLabel(PhotoMarkL10n.format("selection.accessibilityFormat", asset.filename))
    .accessibilityValue(L10n.text(isSelected ? "선택됨" : "선택 안 됨"))
    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    .accessibilityIdentifier("photoMark.select.\(asset.sessionID)")
  }
}

struct PhotoMarkEditor: View {
  @ObservedObject var marks: PhotoMarkStore
  var isEmbedded = false
  @Environment(\.dismiss) private var dismiss
  @State private var draft: PhotoMarkLabelDraft

  init(marks: PhotoMarkStore, isEmbedded: Bool = false) {
    self.marks = marks
    self.isEmbedded = isEmbedded
    let names = Dictionary(uniqueKeysWithValues:
      PhotoMarkSlot.allCases.map { ($0, marks.label(for: $0)) })
    let colors = Dictionary(uniqueKeysWithValues:
      PhotoMarkSlot.allCases.map { ($0, marks.color(for: $0)) })
    _draft = State(initialValue: PhotoMarkLabelDraft(labels: names, colors: colors))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 9) {
        Image(systemName: "tag")
          .font(ViewerUIMetrics.font(size: 15, weight: .medium))
          .foregroundStyle(ViewerTheme.accent)
          .viewerFrame(width: 30, height: 30)
          .background(ViewerTheme.selection, in: RoundedRectangle(cornerRadius: 8))
          .accessibilityHidden(true)
        Text(PhotoMarkL10n.text("labels.title"))
          .font(ViewerUIMetrics.font(.title3).weight(.semibold))
      }
      Text(PhotoMarkL10n.text("labels.hint"))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 4), spacing: 14) {
        ForEach(PhotoMarkSlot.allCases, id: \.self) { slot in
          VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
              PhotoMarkKeycap(key: slot.keyLabel, isSelected: false,
                color: draft.colors[slot] ?? slot.defaultColor, width: 28, height: 25)
                .viewerHelp(PhotoMarkL10n.format("labels.keyHelpFormat", slot.keyLabel))
              Spacer(minLength: 0)
              Picker(PhotoMarkL10n.format("colors.keyFormat", slot.keyLabel), selection: Binding(
                get: { draft.colors[slot] ?? slot.defaultColor },
                set: { draft.colors[slot] = $0 }
              )) {
                ForEach(PhotoMarkColor.allCases, id: \.self) { color in
                  PhotoMarkMenuLabel(name: color.title, color: color).tag(color)
                }
              }
              .labelsHidden()
              .pickerStyle(.menu)
              .controlSize(.small)
              .viewerFrame(maxWidth: 100)
              .viewerHelp(PhotoMarkL10n.text("colors.help"))
            }
            TextField(PhotoMarkL10n.text("labels.placeholder"), text: Binding(
              get: { draft.labels[slot] ?? "" },
              set: { draft.labels[slot] = String($0.prefix(40)) }
            ))
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel(PhotoMarkL10n.format("labels.keyFormat", slot.keyLabel))
            .viewerHelp(PhotoMarkL10n.format("labels.keyHelpFormat", slot.keyLabel))
          }
        }
      }
      VStack(alignment: .leading, spacing: 5) {
        Text(PhotoMarkL10n.text("labels.previewTitle"))
          .font(ViewerUIMetrics.font(.caption).weight(.semibold))
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 4),
          alignment: .leading, spacing: 5) {
          ForEach(PhotoMarkSlot.allCases, id: \.self) { slot in
            let name = draft.labels[slot] ?? ""
            let preview = PhotoMarkL10n.format("labels.previewFormat", slot.keyLabel,
              name.isEmpty ? PhotoMarkL10n.text("labels.unnamed") : name)
            HStack(spacing: 5) {
              Circle().fill((draft.colors[slot] ?? slot.defaultColor).tint)
                .viewerFrame(width: 7, height: 7)
                .accessibilityHidden(true)
              Text(preview)
                .font(ViewerUIMetrics.font(.caption))
                .lineLimit(1)
                .truncationMode(.tail)
            }
            .viewerHelp(preview)
          }
        }
      }
      .viewerPadding(10)
      .viewerFrame(maxWidth: .infinity, alignment: .leading)
      .background(ViewerTheme.controlFill, in: RoundedRectangle(cornerRadius: 8))
      .overlay {
        RoundedRectangle(cornerRadius: 8)
          .strokeBorder(ViewerTheme.controlBorder, lineWidth: 1)
      }
      Text(PhotoMarkL10n.text("labels.safety"))
        .font(ViewerUIMetrics.font(.caption))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      HStack {
        Spacer()
        Button(PhotoMarkL10n.text(isEmbedded ? "labels.revert" : "cancel")) {
          if isEmbedded { reloadLabels() } else { dismiss() }
        }
          .keyboardShortcut(.cancelAction)
          .viewerHelp(PhotoMarkL10n.text(isEmbedded ? "labels.revertHelp" : "labels.cancelHelp"))
          .disabled(isEmbedded && !draft.hasChanges)
        Button(PhotoMarkL10n.text("save")) {
          marks.setDefinitions(labels: draft.applyingChanges(to: currentLabels),
            colors: draft.applyingColorChanges(to: currentColors))
          reloadLabels()
          if !isEmbedded { dismiss() }
        }
        .keyboardShortcut(.defaultAction)
        .viewerHelp(PhotoMarkL10n.text("labels.saveHelp"))
        .disabled(!marks.isReady || !draft.hasChanges)
      }
    }
    .viewerPadding(isEmbedded ? 16 : 24)
    .viewerFrame(width: isEmbedded ? nil : 620)
    .onChange(of: marks.labels) { _, _ in
      draft.refresh(with: currentLabels, colors: currentColors)
    }
    .onChange(of: marks.colors) { _, _ in
      draft.refresh(with: currentLabels, colors: currentColors)
    }
  }

  private var currentLabels: [PhotoMarkSlot: String] {
    Dictionary(uniqueKeysWithValues:
      PhotoMarkSlot.allCases.map { ($0, marks.label(for: $0)) })
  }

  private func reloadLabels() {
    draft = PhotoMarkLabelDraft(labels: currentLabels, colors: currentColors)
  }

  private var currentColors: [PhotoMarkSlot: PhotoMarkColor] {
    Dictionary(uniqueKeysWithValues:
      PhotoMarkSlot.allCases.map { ($0, marks.color(for: $0)) })
  }
}

struct PhotoMarkSettingsView: View {
  @ObservedObject var marks: PhotoMarkStore
  @ObservedObject var preferences: PhotoMarkPreferences

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        inheritanceSettings
        Divider().viewerPadding(.horizontal, 16)
        Text(PhotoMarkL10n.text("settings.hint"))
          .font(ViewerUIMetrics.font(.caption))
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .viewerPadding(.horizontal, 16)
          .viewerPadding(.top, 12)
        if let error = marks.errorMessage {
          Text(error)
            .foregroundStyle(.red)
            .textSelection(.enabled)
            .viewerPadding(16)
        } else if marks.isReady {
          PhotoMarkEditor(marks: marks, isEmbedded: true)
        } else {
          ProgressView(PhotoMarkL10n.text("panel.loading"))
            .viewerPadding(16)
        }
      }
      .viewerFrame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var inheritanceSettings: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(PhotoMarkL10n.text("inheritance.title"), systemImage: "doc.on.doc")
        .font(ViewerUIMetrics.font(.headline))
      Toggle(PhotoMarkL10n.text("inheritance.copy"), isOn: $preferences.inheritOnCopy)
        .accessibilityIdentifier("settings.photoMarks.inheritOnCopy")
      Toggle(PhotoMarkL10n.text("inheritance.export"), isOn: $preferences.inheritOnExport)
        .accessibilityIdentifier("settings.photoMarks.inheritOnExport")
      Text(PhotoMarkL10n.text("inheritance.defaults"))
        .font(ViewerUIMetrics.font(.caption))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Text(PhotoMarkL10n.text("inheritance.originals"))
        .font(ViewerUIMetrics.font(.caption))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .viewerPadding(16)
  }
}

struct PhotoMarkFilterMenu: View {
  // The parent observes the store. Only the filter and its permissions affect
  // the closed menu; observing every photo selection here remeasures all
  // alternatives of the adaptive library bar.
  let store: AppStore
  @ObservedObject var marks: PhotoMarkStore
  let filter: PhotoMarkFilter
  let canEditLabels: Bool
  let actionsDisabled: Bool
  @State private var showsFilter = false

  private struct ButtonInputs: Equatable {
    let title: String
    let active: Bool
    let language: String
  }

  var body: some View {
    let inputs = ButtonInputs(title: menuTitle, active: filter.isActive,
      language: L10n.languageIdentifier)
    ViewerControlSurface(inputs: inputs) { filterButton(inputs) }
      .equatable()
      .popover(isPresented: $showsFilter, arrowEdge: .bottom) {
        PhotoMarkFilterEditor(filter: Binding(
          get: { [store] in store.photoMarkFilter },
          set: { [store] in store.photoMarkFilter = $0 }), marks: marks,
          title: PhotoMarkL10n.text("filter.title"), editLabels: {
            showsFilter = false
            store.presentPhotoMarkEditor()
          }, canEditLabels: canEditLabels)
      }
      .disabled(!marks.isReady || actionsDisabled)
  }

  private func filterButton(_ inputs: ButtonInputs) -> some View {
    Button { showsFilter.toggle() } label: {
      HStack(spacing: 5) {
        Label(inputs.title, systemImage: inputs.active ? "tag.fill" : "tag")
        Image(systemName: "chevron.down").font(ViewerUIMetrics.font(size: 9, weight: .semibold))
      }
      .lineLimit(1)
      .foregroundStyle(inputs.active ? ViewerTheme.accent : Color.primary)
    }
    .fixedSize()
    .viewerTip(.filter)
    .accessibilityIdentifier("photoMark.filter")
    .accessibilityValue(inputs.title)
  }

  private var menuTitle: String {
    if filter.unmarkedOnly { return PhotoMarkL10n.text("filter.unmarkedTitle") }
    if filter.isActive {
      return PhotoMarkL10n.format("filter.activeFormat", filter.conditionCount)
    }
    return PhotoMarkL10n.text("filter.title")
  }
}

/// Keep the applied classification visible while browsing, including focus mode
/// and empty results. Observe label edits without querying or decoding the library.
struct PhotoMarkFilterScopeView: View {
  @ObservedObject var store: AppStore
  @ObservedObject var marks: PhotoMarkStore
  @State private var isExporting = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) { heading; Spacer(minLength: 0); actions }
        VStack(alignment: .leading, spacing: 8) { heading; actions }
      }
      if store.photoMarkFilter.unmarkedOnly {
        Text(PhotoMarkL10n.text("filter.unmarked"))
      } else {
        condition(store.photoMarkFilter.slots, key: store.photoMarkFilter.matchesAll
          ? "filter.includeAllSummaryFormat" : "filter.includeAnySummaryFormat")
        condition(store.photoMarkFilter.excludedSlots, key: "filter.excludeSummaryFormat")
      }
      Text(store.libraryQuery.sort.title)
        .foregroundStyle(.secondary)
    }
    .font(ViewerUIMetrics.font(.caption))
    .fixedSize(horizontal: false, vertical: true)
    .viewerFrame(maxWidth: .infinity, alignment: .leading)
    .viewerPadding(.horizontal, 16)
    .viewerPadding(.vertical, 10)
    .background(ViewerTheme.accent.opacity(0.10))
    .accessibilityIdentifier("photoMark.filterScope")
  }

  private var heading: some View {
    Label(PhotoMarkL10n.text("filter.scopeTitle"), systemImage: "tag.fill")
      .fontWeight(.semibold)
      .foregroundStyle(ViewerTheme.accent)
      .fixedSize(horizontal: true, vertical: false)
  }

  private var actions: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 10) { filterActions }
      VStack(alignment: .leading, spacing: 8) { filterActions }
    }
  }

  @ViewBuilder private var filterActions: some View {
    PhotoMarkFilterMenu(store: store, marks: marks, filter: store.photoMarkFilter,
      canEditLabels: store.canEditPhotoMarkLabels,
      actionsDisabled: store.isBatchBusy || store.batchSheet != nil || store.isSavingMetadata || store.isExporting)
    PhotoMarkCSVExportButton(marks: marks, assets: store.assets, isExporting: $isExporting)
      .disabled(store.isLoading || store.isFiltering || store.isBatchBusy)
    Button(PhotoMarkL10n.text("filter.reset")) { store.photoMarkFilter = PhotoMarkFilter() }
      .fixedSize(horizontal: true, vertical: false)
      .accessibilityIdentifier("photoMark.filterScope.clear")
      .disabled(store.isBatchBusy || store.batchSheet != nil || store.isLoading
        || store.isSavingMetadata || store.isExporting)
  }

  @ViewBuilder private func condition(_ slots: Set<PhotoMarkSlot>, key: String) -> some View {
    if !slots.isEmpty {
      let names = PhotoMarkSlot.allCases.filter { slots.contains($0) }.map {
        "\($0.keyLabel) · \(displayName(for: $0, marks: marks))"
      }.joined(separator: ", ")
      Text(PhotoMarkL10n.format(key, names))
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

/// Both the library and comparison panes use the same include/exclude rules.
/// Changing tabs edits a condition; it never clears the other tab's selection.
struct PhotoMarkFilterEditor: View {
  @Binding var filter: PhotoMarkFilter
  @ObservedObject var marks: PhotoMarkStore
  let title: String
  var editLabels: (() -> Void)? = nil
  var canEditLabels = true
  @State private var editsExclusions: Bool

  init(filter: Binding<PhotoMarkFilter>, marks: PhotoMarkStore, title: String,
    editLabels: (() -> Void)? = nil, canEditLabels: Bool = true,
    editsExclusions: Bool = false) {
    _filter = filter
    self.marks = marks
    self.title = title
    self.editLabels = editLabels
    self.canEditLabels = canEditLabels
    _editsExclusions = State(initialValue: editsExclusions)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(title).font(ViewerUIMetrics.font(.headline))
      Text(PhotoMarkL10n.text("filter.scope"))
        .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Picker(PhotoMarkL10n.text("filter.conditions"), selection: $editsExclusions) {
        Text(PhotoMarkL10n.format("filter.includeCountFormat", filter.slots.count)).tag(false)
        Text(PhotoMarkL10n.format("filter.excludeCountFormat", filter.excludedSlots.count)).tag(true)
      }
      .pickerStyle(.segmented)
      .accessibilityIdentifier("photoMark.filter.conditionMode")
      Text(PhotoMarkL10n.text(editsExclusions ? "filter.excludeHelp" : "filter.includeHelp"))
        .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())],
        alignment: .leading, spacing: 10) {
        ForEach(PhotoMarkSlot.allCases, id: \.self) { slot in
          Toggle(isOn: Binding(get: {
            (editsExclusions ? filter.excludedSlots : filter.slots).contains(slot)
          }, set: { selected in
            if editsExclusions { filter.setExcluded(slot, enabled: selected) }
            else { filter.setIncluded(slot, enabled: selected) }
          })) {
            HStack(spacing: 6) {
              PhotoMarkKeycap(key: slot.keyLabel,
                isSelected: filter.slots.contains(slot) || filter.excludedSlots.contains(slot),
                color: marks.color(for: slot), width: 23, height: 22)
              Text(displayName(for: slot, marks: marks)).lineLimit(1).truncationMode(.tail)
              Spacer(minLength: 0)
              if (editsExclusions ? filter.slots : filter.excludedSlots).contains(slot) {
                Image(systemName: editsExclusions ? "plus.circle" : "minus.circle")
                  .foregroundStyle(editsExclusions ? ViewerTheme.accent : Color.secondary)
                  .accessibilityHidden(true)
              }
            }
          }
          .toggleStyle(.checkbox)
          .viewerHelp("\(slot.keyLabel) · \(displayName(for: slot, marks: marks))")
          .accessibilityLabel("\(slot.keyLabel) · \(displayName(for: slot, marks: marks))")
          .accessibilityValue(PhotoMarkL10n.text(filter.excludedSlots.contains(slot)
            ? "filter.excluded" : filter.slots.contains(slot) ? "filter.included" : "filter.ignored"))
          .accessibilityIdentifier("photoMark.filter.slot.\(slot.rawValue)")
        }
      }
      Divider()
      VStack(alignment: .leading, spacing: 6) {
        Text(PhotoMarkL10n.text("filter.includeRule"))
          .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        Picker(PhotoMarkL10n.text("filter.includeRule"), selection: $filter.matchesAll) {
          Text(PhotoMarkL10n.text("filter.any"))
            .fixedSize(horizontal: true, vertical: false).tag(false)
          Text(PhotoMarkL10n.text("filter.all"))
            .fixedSize(horizontal: true, vertical: false).tag(true)
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
        .disabled(filter.unmarkedOnly || filter.slots.isEmpty)
      }
      Toggle(PhotoMarkL10n.text("filter.unmarked"), isOn: Binding(
        get: { filter.unmarkedOnly }, set: { filter.setUnmarkedOnly($0) }))
        .toggleStyle(.checkbox)
      if filter.isActive && !filter.unmarkedOnly {
        VStack(alignment: .leading, spacing: 4) {
          conditionSummary(filter.slots, key: "filter.includeSummaryFormat")
          conditionSummary(filter.excludedSlots, key: "filter.excludeSummaryFormat")
        }
        .font(ViewerUIMetrics.font(.caption)).foregroundStyle(.secondary)
      }
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) { actions }
        VStack(alignment: .leading, spacing: 10) { actions }
      }
    }
    .viewerPadding(18)
    .viewerFrame(width: 430)
  }

  @ViewBuilder private var actions: some View {
    Button(PhotoMarkL10n.text("filter.reset")) { filter = PhotoMarkFilter() }
      .fixedSize(horizontal: true, vertical: false)
      .disabled(!filter.isActive)
    if let editLabels {
      Button(PhotoMarkL10n.text("labels.edit"), action: editLabels)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(!canEditLabels)
    }
  }

  @ViewBuilder private func conditionSummary(_ slots: Set<PhotoMarkSlot>, key: String) -> some View {
    if !slots.isEmpty {
      let names = PhotoMarkSlot.allCases.filter { slots.contains($0) }.map {
        "\($0.keyLabel) · \(displayName(for: $0, marks: marks))"
      }.joined(separator: ", ")
      let summary = PhotoMarkL10n.format(key, names)
      Text(summary).lineLimit(2).viewerHelp(summary).accessibilityLabel(summary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

struct PhotoMarkThumbnailBadges: View {
  @ObservedObject var marks: PhotoMarkStore
  let asset: ImageAsset

  private var assigned: [PhotoMarkSlot] {
    let selected = marks.marks(for: asset)
    return PhotoMarkSlot.allCases.filter { selected.contains($0) }
  }

  var body: some View {
    let assigned = self.assigned
    if !assigned.isEmpty {
      HStack(spacing: 3) {
        ForEach(Array(assigned.prefix(4)), id: \.self) { slot in
          Text(slot.keyLabel)
            .foregroundStyle(marks.color(for: slot).tint)
            .viewerFrame(minWidth: 14)
            .viewerPadding(.horizontal, 2)
            .viewerPadding(.vertical, 2)
            .background(marks.color(for: slot).tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
        }
        if assigned.count > 4 {
          Text(PhotoMarkL10n.format("badge.moreFormat", assigned.count - 4))
        }
      }
      .font(ViewerUIMetrics.font(size: 9, weight: .semibold, design: .monospaced))
      .foregroundStyle(.secondary)
      .viewerHelp(assigned.map { displayName(for: $0, marks: marks) }.joined(separator: ", "))
      .accessibilityHidden(true)
    }
  }
}

/// A quiet, raised key shape keeps the shortcut separate from its editable label.
private struct PhotoMarkKeycap: View {
  let key: String
  let isSelected: Bool
  let color: PhotoMarkColor
  var width: CGFloat = 21
  var height: CGFloat = 22

  var body: some View {
    Text(key)
      .font(ViewerUIMetrics.font(size: 12, weight: .semibold, design: .monospaced))
      .foregroundStyle(color.tint)
      .viewerFrame(width: width, height: height)
      .background {
        RoundedRectangle(cornerRadius: 4).fill(ViewerTheme.panelGradient)
          .overlay {
            RoundedRectangle(cornerRadius: 4).fill(color.tint.opacity(isSelected ? 0.16 : 0.08))
          }
      }
      .overlay {
        RoundedRectangle(cornerRadius: 4)
          .strokeBorder(color.tint.opacity(isSelected ? 0.65 : 0.25), lineWidth: 1)
      }
      .shadow(color: .black.opacity(0.06), radius: 0, x: 0, y: 1)
  }
}

@MainActor
private func displayName(for slot: PhotoMarkSlot, marks: PhotoMarkStore) -> String {
  let name = marks.label(for: slot)
  return name.isEmpty ? PhotoMarkL10n.text("labels.unnamed") : name
}
