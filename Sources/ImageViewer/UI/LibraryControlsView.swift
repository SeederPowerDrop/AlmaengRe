import SwiftUI

struct LibraryControlsView: View {
  @ObservedObject var store: AppStore

  var body: some View {
    let inputs = LibraryControlInputs(
      query: store.libraryQuery, extensions: store.availableFileExtensions,
      isFiltering: store.isFiltering,
      queryDisabled: store.isBatchBusy || store.batchSheet != nil || store.isSavingMetadata || store.isExporting,
      showsClearMap: store.presentationMode == .map && store.libraryQuery.geographicSelection != nil,
      marksDisabled: !store.photoMarks.isReady || store.isBatchBusy || store.isLoading,
      showsVideos: store.showsVideos, mediaDisabled: !store.canOpenFolderFromTree,
      markFilter: store.photoMarkFilter, canEditLabels: store.canEditPhotoMarkLabels,
      isMarking: store.isPhotoMarking, canMark: store.canTogglePhotoMarking,
      count: store.assets.count, total: store.allAssets.count, language: L10n.languageIdentifier)
    LibraryControlContent(store: store, inputs: inputs)
      .equatable()
  }
}

// Snapshot values before comparison. Both bindings would otherwise read the
// latest store and miss a real query change. Mark controls observe their own
// state, while changing the active photo can reuse the adaptive search rows.
private struct LibraryControlInputs: Equatable {
  let query: LibraryQuery
  let extensions: [String]
  let isFiltering: Bool
  let queryDisabled: Bool
  let showsClearMap: Bool
  let marksDisabled: Bool
  let showsVideos: Bool
  let mediaDisabled: Bool
  let markFilter: PhotoMarkFilter
  let canEditLabels: Bool
  let isMarking: Bool
  let canMark: Bool
  let count: Int
  let total: Int
  let language: String
}

private struct LibraryControlContent: View, Equatable {
  let store: AppStore
  let inputs: LibraryControlInputs

  // Projecting $store through the adaptive rows ties their controls to every
  // selection change. Create live bindings inside the equatable boundary so
  // edits still merge with the latest query, including during a popover.
  private var query: Binding<LibraryQuery> {
    Binding(get: { [store] in store.libraryQuery }, set: { [store] in store.libraryQuery = $0 })
  }

  private var showsVideos: Binding<Bool> {
    Binding(get: { [store] in store.showsVideos }, set: { [store] in store.showsVideos = $0 })
  }

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.store === rhs.store && lhs.inputs == rhs.inputs
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 12) {
        queryControls
          .fixedSize(horizontal: true, vertical: false)
        collectionControls
      }
      VStack(alignment: .leading, spacing: 10) {
        queryControls
        collectionControls
      }
    }
  }

  private var queryControls: some View {
    LibraryQueryControls(query: query, isWorking: inputs.isFiltering,
      availableExtensions: inputs.extensions)
      .disabled(inputs.queryDisabled)
  }

  private var collectionControls: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 12) {
        classificationControls
        mediaToggle
        classificationMode
        Spacer(minLength: 0)
        collectionCount
      }
      VStack(alignment: .leading, spacing: 8) {
        HStack { classificationControls; Spacer(minLength: 0) }
        HStack(spacing: 12) { mediaToggle; Spacer(minLength: 0); collectionCount }
        classificationMode
      }
    }
  }

  private var classificationControls: some View {
    HStack(spacing: 12) {
      if inputs.showsClearMap {
        Button { store.libraryQuery.geographicSelection = nil } label: {
          Label("지도 영역 해제", systemImage: "map.fill")
        }
        .fixedSize(horizontal: true, vertical: false)
        .buttonStyle(ViewerActionButtonStyle())
        .viewerHelp(L10n.text("위치 필터를 해제하고 폴더의 사진을 다시 표시합니다."))
        .disabled(inputs.queryDisabled)
      }
      PhotoMarkFilterMenu(store: store, marks: store.photoMarks, filter: inputs.markFilter,
        canEditLabels: inputs.canEditLabels, actionsDisabled: inputs.queryDisabled)
        .disabled(inputs.marksDisabled)
    }
    .fixedSize(horizontal: true, vertical: false)
  }

  private var classificationMode: some View {
    PhotoMarkModeContent(store: store, isMarking: inputs.isMarking, canMark: inputs.canMark)
      .viewerPadding(.leading, 12)
  }

  private var mediaToggle: some View {
    Toggle(isOn: showsVideos) {
      Label(MotionMediaL10n.text("showVideos"), systemImage: "play.rectangle")
    }
    .toggleStyle(.button)
    .fixedSize()
    .viewerHelp(MotionMediaL10n.text("showVideos.help"))
    .disabled(inputs.mediaDisabled)
  }

  @ViewBuilder private var collectionCount: some View {
    if inputs.total > 0 {
      Text(L10n.format("%d / %d개", inputs.count, inputs.total))
        .font(ViewerUIMetrics.font(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
        .viewerPadding(.horizontal, 8).viewerPadding(.vertical, 4)
        .background(ViewerTheme.controlFill.opacity(0.65), in: Capsule())
        .fixedSize()
        .accessibilityLabel("검색 결과 수")
    }
  }

}

/// Keep the geographic scope visible even with hidden chrome or an empty result.
struct MapSelectionScopeView: View {
  @ObservedObject var store: AppStore

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 16) {
        summary
        Spacer(minLength: 8)
        actions
      }
      VStack(alignment: .leading, spacing: 8) {
        summary
        actions
      }
      .viewerFrame(maxWidth: .infinity, alignment: .leading)
    }
    .viewerPadding(.horizontal, 16)
    .viewerPadding(.vertical, 10)
    .background(ViewerTheme.accent.opacity(0.14))
    .overlay(alignment: .leading) {
      Rectangle().fill(ViewerTheme.accent).viewerFrame(width: 3)
        .allowsHitTesting(false)
    }
  }

  private var summary: some View {
    HStack(spacing: 10) {
      Image(systemName: "map.fill")
        .font(ViewerUIMetrics.font(size: 21, weight: .medium))
        .foregroundStyle(ViewerTheme.accent)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        Text(MediaPlaybackL10n.text("map.scope.title"))
          .font(ViewerUIMetrics.font(size: 12, weight: .semibold))
        HStack(spacing: 6) {
          Text(MediaPlaybackL10n.format("map.scope.count",
            Int64(store.libraryQuery.geographicSelection?.areas.count ?? 0),
            Int64(store.assets.count)))
            .monospacedDigit()
          if store.isFiltering { ProgressView().controlSize(.mini) }
        }
        .font(ViewerUIMetrics.font(size: 11))
        .foregroundStyle(.secondary)
      }
      .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }

  private var actions: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 10) {
        returnToMapButton
        clearMapSelectionButton
      }
      .fixedSize(horizontal: true, vertical: false)
      VStack(alignment: .leading, spacing: 8) {
        returnToMapButton
        clearMapSelectionButton
      }
    }
    .buttonStyle(ViewerActionButtonStyle())
    .disabled(store.isBatchBusy || store.batchSheet != nil || store.isSavingMetadata || store.isExporting)
  }

  private var returnToMapButton: some View {
    Button { store.presentationMode = .map } label: {
      Label(MapSelectionL10n.text("지도로 돌아가기"), systemImage: "arrow.uturn.backward")
        .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityIdentifier("mapScope.return")
  }

  private var clearMapSelectionButton: some View {
    Button { store.libraryQuery.geographicSelection = nil } label: {
      Label("지도 영역 해제", systemImage: "xmark.circle")
        .fixedSize(horizontal: false, vertical: true)
    }
    .viewerHelp(L10n.text("위치 필터를 해제하고 폴더의 사진을 다시 표시합니다."))
    .accessibilityIdentifier("mapScope.clear")
  }
}

/// Shared controls for the normal collection and the A/B comparison collection.
struct LibraryQueryControls: View {
  @Binding var query: LibraryQuery
  var isWorking = false
  var availableExtensions: [String] = []
  @FocusState private var isSearchFocused: Bool
  @State private var showsAdvancedSearch = false

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 8) {
        filenameSearch
        filterControls
      }
      VStack(alignment: .leading, spacing: 8) {
        filenameSearch
        filterControls
      }
    }
    .controlSize(.small)
    .viewerFrame(maxWidth: .infinity, alignment: .leading)
  }

  private var filenameSearch: some View {
      HStack(spacing: 5) {
        Image(systemName: "magnifyingglass")
          .foregroundStyle(isSearchFocused ? ViewerTheme.accent : Color.secondary)
          .font(ViewerUIMetrics.font(size: 11, weight: .medium))
        TextField("파일 이름 검색", text: $query.searchText)
          .textFieldStyle(.plain)
          .focused($isSearchFocused)
          .viewerHelp(LibrarySearchL10n.text("wildcard.hint"))
          .accessibilityIdentifier("librarySearch.filename")
          .viewerFrame(minWidth: 100, idealWidth: 160, maxWidth: 240)
        if !query.searchText.isEmpty {
          Button { query.searchText = "" } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .viewerHelp(L10n.text("검색 지우기"))
          .accessibilityLabel("검색 지우기")
        }
      }
      .viewerPadding(.horizontal, 10).viewerPadding(.vertical, 7)
      .background(ViewerTheme.panel, in: RoundedRectangle(cornerRadius: 8))
      .overlay {
        RoundedRectangle(cornerRadius: 8)
          .strokeBorder(isSearchFocused ? ViewerTheme.selectionBorder : ViewerTheme.separator,
            lineWidth: isSearchFocused ? 1.25 : 0.75)
          .allowsHitTesting(false)
      }
  }

  private var filterControls: some View {
    HStack(spacing: 8) {
      Menu {
        ForEach(Array(LibrarySort.groupedCases.enumerated()), id: \.offset) { _, group in
          Menu(group.title) {
            Picker(group.title, selection: $query.sort) {
              ForEach(group.sorts) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
          }
        }
      } label: {
        Label("정렬", systemImage: "arrow.up.arrow.down")
      }
      .fixedSize()
      .viewerHelp(query.sort.title)
      LibraryFormatMenu(query: $query, availableExtensions: availableExtensions)
      Button {
        showsAdvancedSearch = true
      } label: {
        Label(LibrarySearchL10n.text("advanced.title"),
          systemImage: query.searchFilters.isActive ? "slider.horizontal.3" : "line.3.horizontal.decrease")
      }
      .fixedSize()
      .foregroundStyle(query.searchFilters.isActive ? ViewerTheme.accent : Color.primary)
      .viewerHelp(LibrarySearchL10n.text("advanced.hint"))
      .accessibilityIdentifier("librarySearch.advanced")
      .popover(isPresented: $showsAdvancedSearch, arrowEdge: .bottom) {
        LibraryAdvancedSearchView(filters: $query.searchFilters)
      }
      if isWorking { ProgressView().controlSize(.mini) }
    }
    .fixedSize(horizontal: true, vertical: false)
  }
}

/// Classification mode lives with collection controls, separated from query filters.
struct PhotoMarkModeButton: View {
  @ObservedObject var store: AppStore

  var body: some View {
    PhotoMarkModeContent(store: store, isMarking: store.isPhotoMarking, canMark: store.canTogglePhotoMarking)
  }
}

private struct PhotoMarkModeContent: View {
  let store: AppStore
  let isMarking: Bool
  let canMark: Bool

  var body: some View {
    Button { store.togglePhotoMarking() } label: {
      Label(PhotoMarkL10n.text(isMarking ? "mode.on" : "mode.off"),
        systemImage: isMarking ? "tag.fill" : "tag")
        .foregroundStyle(isMarking ? ViewerTheme.accent : Color.primary)
    }
    .fixedSize()
    .buttonStyle(ViewerToolButtonStyle(isSelected: isMarking))
    .viewerTip(.mark)
    .accessibilityLabel(PhotoMarkL10n.text("mode.title"))
    .accessibilityValue(L10n.text(isMarking ? "선택됨" : "선택 안 됨"))
    .accessibilityIdentifier("library.classificationMode")
    .disabled(!canMark)
  }
}
