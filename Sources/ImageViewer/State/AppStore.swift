import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

struct ViewerAlert: Identifiable {
  let id = UUID()
  let title: String
  let message: String
}

enum BatchSheet: String, Identifiable {
  case rename, export, watermark, fileOperation
  var id: Self { self }
}

/// 앱의 탐색 상태와 비파괴 편집 상태를 소유하는 메인 액터 모델입니다.
@MainActor
final class AppStore: ObservableObject {
  @Published private(set) var showsHome = true
  let mediaSoundSession = MediaSoundSession()
  let overviewMediaPreview = OverviewMediaPreviewState()
  let videoGridPlayback: VideoGridPlaybackState
  @Published var spaceQuickPreviewEnabled: Bool {
    didSet {
      preferences.set(spaceQuickPreviewEnabled, forKey: Self.quickPreviewDefaultsKey)
      if !spaceQuickPreviewEnabled { quickPreviewController?.requestClose() }
    }
  }
  private static let quickPreviewDefaultsKey = "ImageViewer.SpaceQuickPreview.v1"
  @Published private(set) var quickPreviewController: QuickPreviewController?
  @Published var overviewDoubleClickAction: OverviewDoubleClickAction {
    didSet { preferences.set(overviewDoubleClickAction.rawValue, forKey: Self.overviewDoubleClickDefaultsKey) }
  }
  private static let overviewDoubleClickDefaultsKey = "ImageViewer.OverviewDoubleClickAction.v1"
  @Published var automaticallyPlaysSingleMedia: Bool {
    didSet { preferences.set(automaticallyPlaysSingleMedia, forKey: Self.singleMediaAutoplayDefaultsKey) }
  }
  private static let singleMediaAutoplayDefaultsKey = "ImageViewer.SingleMediaAutoplay.v1"
  @Published var repeatsVideoPlayback: Bool {
    didSet { preferences.set(repeatsVideoPlayback, forKey: Self.videoRepeatDefaultsKey) }
  }
  private static let videoRepeatDefaultsKey = "ImageViewer.VideoRepeat.v1"
  let frameLayout: ViewerFrameLayoutStore
  let recentPhotos: RecentPhotoStore
  private var recentPreviewTasks: [String: Task<Void, Never>] = [:]
  private var recentPreviewGenerations: [String: UUID] = [:]
  private var recentActivityGeneration = UUID()
  @Published private(set) var assets: [ImageAsset] = [] {
    didSet {
      assetURLIndex = nil
      cachedSelectedAssets = nil
      if assets.count != oldValue.count
        || !assets.lazy.map(\.id).elementsEqual(oldValue.lazy.map(\.id)) {
        assetOrderRevision = UUID()
      }
      libraryRevision = UUID()
      overviewSelectionSession = nil
      pauseSlideshow()
      slideshowPresentedAsset = nil
    }
  }
  /// The complete source collection stays intact when search or format filters change.
  @Published private(set) var allAssets: [ImageAsset] = [] {
    didSet { cachedLibraryExtensions = nil }
  }
  @Published private(set) var mapAssets: [ImageAsset] = [] {
    didSet { mapAssetURLIndex = nil }
  }
  // Scalar indices avoid scanning the full library for every visible cell's
  // context menu. Invalidate with the collection, including metadata updates.
  private var assetURLIndex: AssetURLIndex?
  private var mapAssetURLIndex: AssetURLIndex?
  private var cachedSelectedAssets: [ImageAsset]?
  private var cachedLibraryExtensions: [String]?

  var availableFileExtensions: [String] {
    if let cachedLibraryExtensions { return cachedLibraryExtensions }
    let extensions = Set(allAssets.map(\.fileExtension)).sorted()
    cachedLibraryExtensions = extensions
    return extensions
  }
  @Published private(set) var mapCollectionID = UUID()
  // View changes destroy the native map; retain its camera for this collection.
  // Panning deliberately does not publish a change to every image view.
  private(set) var photoMapViewport = PhotoMapViewportState()
  let photoMapPreview = PhotoMapPreviewState()
  var overviewColumnCount = 1
  var overviewIsRightToLeft = false
  var viewerColumnCount = 1
  var viewerViewportSize: CGSize?
  @Published private(set) var isIndexingLocations = false
  @Published private(set) var locationScanCount = 0
  private var locationScanGeneration = UUID()
  @Published var libraryQuery = LibraryQuery() {
    didSet {
      guard !isRestoringEditedProperty else { return }
      guard oldValue != libraryQuery, !isApplyingSession else { return }
      if !approvedEditedTransition, hasUnsavedImageEdits {
        let requested = libraryQuery
        isRestoringEditedProperty = true
        libraryQuery = oldValue
        isRestoringEditedProperty = false
        deferForUnsavedEdits { [weak self] in self?.libraryQuery = requested }
        return
      }
      libraryQueryRevision &+= 1
      if oldValue.sort != libraryQuery.sort { librarySortRevision &+= 1 }
      if let folder = currentFolderURL, !isLoading, !isRestoringSession {
        folderViewPreferences.update(folder) { saved in
          if oldValue.sort != libraryQuery.sort { saved.query.sort = libraryQuery.sort }
          if oldValue.formats != libraryQuery.formats || oldValue.fileExtensions != libraryQuery.fileExtensions
            || oldValue.mediaKind != libraryQuery.mediaKind {
            saved.query.formats = libraryQuery.formats
            saved.query.fileExtensions = libraryQuery.fileExtensions
            saved.query.mediaKind = libraryQuery.mediaKind
          }
          if oldValue.searchFilters != libraryQuery.searchFilters { saved.query.searchFilters = libraryQuery.searchFilters }
        }
      }
      // A discrete media-menu choice has no typing burst to coalesce.
      var previousWithNewMediaKind = oldValue
      previousWithNewMediaKind.mediaKind = libraryQuery.mediaKind
      applyLibraryQuery(debouncesChanges: previousWithNewMediaKind != libraryQuery)
    }
  }
  @Published private(set) var isFiltering = false
  @Published var showsVideos: Bool {
    didSet {
      guard !isRestoringEditedProperty else { return }
      guard oldValue != showsVideos else { return }
      if !approvedEditedTransition, hasUnsavedImageEdits {
        let requested = showsVideos
        isRestoringEditedProperty = true
        showsVideos = oldValue
        isRestoringEditedProperty = false
        deferForUnsavedEdits { [weak self] in self?.showsVideos = requested }
        return
      }
      preferences.set(showsVideos, forKey: Self.showsVideosDefaultsKey)
      if !showsVideos { videoGridPlayback.reset() }
      applyLibraryQuery()
    }
  }
  @Published private(set) var videoFullScreenController: VideoFullScreenController?
  var isVideoFullScreenPresented: Bool { videoFullScreenController != nil }

  @Published var motionMediaAsset: ImageAsset? {
    didSet { if motionMediaAsset != nil { pauseSlideshow() } }
  }
  @Published private(set) var favoriteFolders: [FavoriteFolder] = []
  @Published var showsAIUpscaling = false
  @Published var isPhotoMarking = false {
    didSet {
      folderComparison.isPhotoMarking = isPhotoMarking
      if isPhotoMarking { pauseSlideshow() }
      else if oldValue && photoMarkFilter.isActive { applyLibraryQuery() }
    }
  }
  // Visible slots retain identity only, without image pixels or archive leases.
  var tracksViewerPresentation = false
  var viewerPresentedAssets: [Int: PresentedAssetVersion] = [:]
  @Published var showsPhotoMarkEditor = false {
    didSet { if showsPhotoMarkEditor { pauseSlideshow() } }
  }
  @Published var showsPhotoMarkTrackingReport = false {
    didSet { if showsPhotoMarkTrackingReport { pauseSlideshow() } }
  }
  @Published var photoMarkFilter = PhotoMarkFilter() {
    didSet {
      guard !isRestoringEditedProperty else { return }
      guard oldValue != photoMarkFilter, !isApplyingSession else { return }
      if !approvedEditedTransition, hasUnsavedImageEdits {
        let requested = photoMarkFilter
        isRestoringEditedProperty = true
        photoMarkFilter = oldValue
        isRestoringEditedProperty = false
        deferForUnsavedEdits { [weak self] in self?.photoMarkFilter = requested }
        return
      }
      if let folder = currentFolderURL, !isLoading, !isRestoringSession {
        folderViewPreferences.update(folder) { $0.marks = photoMarkFilter }
      }
      applyLibraryQuery()
    }
  }
  @Published private(set) var libraryRevision = UUID()
  /// Metadata-only updates still invalidate library work, but do not move the
  /// user's viewport or recreate measurements for the same ordered photo IDs.
  @Published private(set) var assetOrderRevision = UUID()
  @Published private(set) var overviewSortRevealRevision: UInt64 = 0
  @Published private(set) var overviewPreviewRevealRevision: UInt64 = 0
  @Published private(set) var currentFolderURL: URL?
  @Published var showsFolderTree: Bool {
    didSet { preferences.set(showsFolderTree, forKey: Self.folderTreeDefaultsKey) }
  }
  @Published var showsViewerTips: Bool {
    didSet { preferences.set(showsViewerTips, forKey: Self.viewerTipsDefaultsKey) }
  }
  @Published var restoresWorkspaceOnLaunch: Bool {
    didSet { preferences.set(restoresWorkspaceOnLaunch, forKey: Self.restoreOnLaunchDefaultsKey) }
  }
  @Published private(set) var overviewSelectionSession: OverviewSelectionSession?
  @Published private(set) var selectedURLs: Set<URL> = [] {
    didSet { cachedSelectedAssets = nil }
  }
  @Published private(set) var selectionViewingContext: SelectionViewingContext?
  private var overviewScrollOrigin: CGPoint?
  private var overviewScrollWidth: CGFloat?
  private var pendingOverviewScrollRestore: SelectionOverviewScrollRestore?
  @Published var batchSheet: BatchSheet? {
    didSet {
      if batchSheet != nil { pauseSlideshow() }
      else { explicitBatchAssets = nil; fileOperationRequest = nil }
    }
  }
  @Published private(set) var fileOperationRequest: BatchFileOperationRequest?
  @Published private(set) var isManagingFiles = false
  @Published private(set) var isManagingFolders = false
  @Published private(set) var folderTransfer: FolderTransfer?
  @Published private(set) var isPreparingTrash = false
  private var trashOperationTask: Task<Void, Never>?
  let deletionSession: FileDeletionSession
  private var explicitBatchAssets: [ImageAsset]?
  @Published var wallpaperRequest: WallpaperRequest? {
    didSet { if wallpaperRequest != nil { pauseSlideshow() } }
  }
  @Published private(set) var isSettingWallpaper = false
  @Published private(set) var isRenaming = false
  @Published private(set) var isBatchExporting = false
  /// 현재 다중 보기 페이지의 첫 번째 이미지입니다.
  @Published private(set) var pageStartIndex = 0
  /// 조정 패널과 테두리가 가리키는 활성 이미지입니다.
  @Published private(set) var currentIndex = 0 {
    didSet {
      if oldValue != currentIndex {
        slideshowPresentedAsset = nil
        invalidateSlideshowCountdown()
        updateSlideshowVideoPlayback()
      }
    }
  }
  @Published var presentationMode: PresentationMode = .viewer {
    didSet {
      guard !isRestoringEditedProperty, oldValue != presentationMode else { return }
      if presentationMode != .viewer, selectionViewingContext != nil,
        !approvedEditedTransition, hasUnsavedImageEdits {
        let requested = presentationMode
        isRestoringEditedProperty = true
        presentationMode = oldValue
        isRestoringEditedProperty = false
        deferForUnsavedEdits { [weak self] in self?.presentationMode = requested }
        return
      }
      if presentationMode != .viewer { finishSelectionViewing() }
      if !isApplyingSession { invalidateSessionRestore() }
      if presentationMode == .folderComparison {
        comparisonReturnMode = oldValue
        // The ordinary library stays available for return, but its GPS/EXIF
        // scan must not compete with the visible comparison or publish progress.
        libraryQueryNeedsResume = libraryQueryNeedsResume || isFiltering || isLoading
        cancelQuery()
        cancelLibraryLoad()
        metadataTask?.cancel()
        metadataTask = nil
      }
      if oldValue == .folderComparison { folderComparison.cancelLoads() }
      if oldValue == .map { photoMapPreview.clearSelection() }
      if presentationMode != .overview { overviewMediaPreview.setEnabled(false) }
      if presentationMode != .viewer {
        videoGridPlayback.reset()
        frameLayout.isEditing = false
        pauseSlideshow()
        slideshowPresentedAsset = nil
        isFocusMode = false
      }
      normalizeMultiImageScale()
      prefetchAroundCurrentPosition()
      if presentationMode == .map
        || (oldValue == .folderComparison && libraryQueryNeedsResume) {
        applyLibraryQuery()
      }
      if oldValue == .folderComparison, currentMetadata == nil { refreshMetadata() }
    }
  }
  @Published var baseScaleMode: BaseScaleMode = .fit {
    didSet { if oldValue != baseScaleMode { viewerPan.clearGeometry() } }
  }
  @Published var imagesPerPage = 1 {
    didSet {
      if oldValue != imagesPerPage { frameLayout.isEditing = false }
      if oldValue != imagesPerPage && imagesPerPage == 1 { videoGridPlayback.reset() }
      normalizeMultiImageScale()
    }
  }
  let overviewThumbnailSize: OverviewThumbnailSizeState
  // Keep existing commands and validation callers on the same persisted value,
  // without publishing an overview-only layout change through the whole app.
  var thumbnailSize: CGFloat {
    get { overviewThumbnailSize.value }
    set { overviewThumbnailSize.set(newValue) }
  }
  @Published var zoom: CGFloat = 1 {
    didSet { viewerPan.setZoom(zoom) }
  }
  @Published var showsOverviewNumbers: Bool {
    didSet { preferences.set(showsOverviewNumbers, forKey: Self.overviewNumbersDefaultsKey) }
  }
  let viewerPan = ViewerPanState()
  var panOffset: CGSize {
    get { viewerPan.offset }
    set { viewerPan.setOffset(newValue) }
  }
  @Published var thumbnailPanelPlacement: ThumbnailPanelPlacement {
    didSet {
      preferences.set(
        thumbnailPanelPlacement.rawValue, forKey: Self.thumbnailPlacementDefaultsKey)
    }
  }
  @Published var panInteractionMode: PanInteractionMode {
    didSet {
      preferences.set(panInteractionMode.rawValue, forKey: Self.panModeDefaultsKey)
    }
  }
  @Published var filenameDisplaySize: FilenameDisplaySize {
    didSet {
      preferences.set(
        filenameDisplaySize.rawValue, forKey: Self.filenameDisplaySizeDefaultsKey)
    }
  }
  @Published var imageLoadingMode: ImageLoadingMode {
    didSet {
      guard oldValue != imageLoadingMode else { return }
      preferences.set(imageLoadingMode.rawValue, forKey: Self.imageLoadingModeDefaultsKey)
      updateImageLoadingMode()
    }
  }
  @Published var imageCacheProfile: ImageCacheProfile {
    didSet {
      guard oldValue != imageCacheProfile else { return }
      preferences.set(imageCacheProfile.rawValue, forKey: Self.imageCacheProfileDefaultsKey)
      updateImageLoadingMode()
    }
  }
  @Published var imageInterpolationMode: ImageInterpolationMode {
    didSet {
      preferences.set(
        imageInterpolationMode.rawValue, forKey: Self.imageInterpolationModeDefaultsKey)
      if imageInterpolationMode == .pixelated { comparisonLayout = .off }
    }
  }
  /// 비교는 현재 보기에서만 사용하며 재실행 시 일반 보기로 시작합니다.
  @Published private(set) var comparisonLayout: MagnificationComparisonLayout = .off

  // 사용자 표기는 ‘고화질 확대’입니다. 이전 설정/단축키를 위해 내부 이름은 유지합니다.
  var isAntialiasingEnabled: Bool {
    get { imageInterpolationMode == .smooth }
    set { imageInterpolationMode = newValue ? .smooth : .pixelated }
  }

  func setComparisonLayout(_ layout: MagnificationComparisonLayout) {
    if layout != .off { isAntialiasingEnabled = true }
    comparisonLayout = layout
  }
  @Published var inspectorPanel: InspectorPanel? {
    didSet {
      if oldValue == nil, inspectorPanel != nil, currentMetadata == nil,
        presentationMode == .viewer, visibleAssets.count > 1, currentAsset?.fileExtension == "dng" {
        refreshMetadata()
      }
    }
  }
  @Published var isFocusMode = false {
    didSet { if !isFocusMode { pauseSlideshow() } }
  }
  @Published private(set) var isSlideshowPlaying = false
  /// Each video play-through has its own identity so late player events cannot
  /// advance a different clip, or the next repeat of the same clip.
  @Published private(set) var slideshowVideoPlaybackID: UUID?
  @Published var slideshowInterval: TimeInterval {
    didSet {
      let normalized = SlideshowSettings.normalized(slideshowInterval)
      if slideshowInterval != normalized { slideshowInterval = normalized }
      preferences.set(normalized, forKey: Self.slideshowIntervalDefaultsKey)
      restartSlideshowCountdown()
    }
  }
  @Published var slideshowRepeats: Bool {
    didSet { preferences.set(slideshowRepeats, forKey: Self.slideshowRepeatsDefaultsKey) }
  }
  @Published var prefersHDR = true
  @Published var wrapsNavigation = true
  @Published private(set) var isLoading = false {
    didSet { if isLoading { pauseSlideshow() } }
  }
  @Published private(set) var isExporting = false
  @Published private(set) var isSavingMetadata = false
  @Published private(set) var currentMetadata: ImageMetadata?
  @Published var exportFormat: ExportFormat = ExportFormat.available.first ?? .jpeg
  @Published var editedImageSave: EditedImageSaveRequest?
  @Published private(set) var unsavedImageEdits: UnsavedImageEdits?
  private var imageEditHistory = ImageEditHistory()
  private var pendingEditedTransition: (() -> Void)?
  private var cancelEditedTransition: (() -> Void)?
  private var approvedEditedTransition = false
  private var isRestoringEditedProperty = false
  @Published var exportQuality = 0.92
  @Published var alert: ViewerAlert? {
    didSet { if alert != nil { pauseSlideshow() } }
  }
  @Published var statusMessage: String?
  @Published private(set) var imageCacheUsage: ImageCacheUsage?
  @Published private(set) var isRefreshingImageCacheUsage = false
  @Published private(set) var isPurgingImageCaches = false
  @Published private(set) var imageCachePurgeFailed = false
  private var cacheUsageRequestID = UUID()

  let aiUpscaling: AIUpscalingStore
  let pipeline: ImagePipeline
  let thumbnailPipeline: ThumbnailPipeline
  let loadingGovernor: ImageResourceGovernor
  let wallpaperService: WallpaperService
  let folderComparison: FolderComparisonStore
  let photoMarks: PhotoMarkStore
  let photoMarkPreferences: PhotoMarkPreferences
  let folderTree = FolderTreeStore()
  private var comparisonReturnMode: PresentationMode = .viewer

  private let preferences: UserDefaults
  private let folderViewPreferences: FolderViewPreferences
  @Published var restoresFolderFormats: Bool {
    didSet { preferences.set(restoresFolderFormats, forKey: "ImageViewer.RestoreFolderFormats.v1") }
  }
  @Published var restoresFolderSearch: Bool {
    didSet { preferences.set(restoresFolderSearch, forKey: "ImageViewer.RestoreFolderSearch.v1") }
  }
  @Published var restoresFolderMarks: Bool {
    didSet { preferences.set(restoresFolderMarks, forKey: "ImageViewer.RestoreFolderMarks.v1") }
  }
  private let sessionPersistence: ViewerSessionPersistence
  private var sessionSubscriptions: Set<AnyCancellable> = []
  private var sessionSaveTask: Task<Void, Never>?
  private var restoreGeneration = UUID()
  private var didAttemptSessionRestore = false
  private var didCheckLaunchRestore = false
  @Published private(set) var isRestoringSession = false
  private var isApplyingSession = false
  private var sourceLocations: [SessionLocation] = []
  private var queryTask: Task<Void, Never>?
  private var queryGeneration = UUID()
  private typealias CollectionQueryResult = (all: [ImageAsset], visible: [ImageAsset], map: [ImageAsset])
  private var collectionQueryTask: Task<CollectionQueryResult, any Error>?
  private var collectionQueryID = UUID()
  private var collectionQueryGeneration = UUID()
  private var libraryQueryNeedsResume = false
  private var libraryQueryRevision: UInt64 = 0
  private var librarySortRevision: UInt64 = 0
  private var queryFocusID: String?
  // Keep the already loaded URL alongside the persistent ID. Comparing every
  // candidate's sessionID standardizes its file URL and can probe the disk for
  // every row during a sort. A hidden focus must survive empty/filter results.
  private var queryFocusURL: URL?
  private var favoriteAccess: [UUID: ImageLibraryAccess] = [:]
  private let library = ImageLibrary()
  private let querySession: RustQuerySession
  private let queryExecutor: LibraryQueryExecutor
  private let exporter: ImageExporter
  private let metadataWriter = ImageMetadataWriter()
  private let batchRenamer = BatchRenamer()
  private let batchFileOperator: BatchFileOperator
  private let batchExporter: BatchImageExporter
  private var selectionAnchor: Int?
  private var adjustments: [URL: ImageAdjustments] = [:]
  private var loadTask: Task<Void, Never>?
  private var loadGeneration = UUID()
  private var metadataTask: Task<Void, Never>?
  private var prefetchTask: Task<Void, Never>?
  private var loadingModeUpdateTask: Task<Void, Never>?
  private var resourceMonitor: ImageSystemResourceMonitor?
  private var viewerPrefetchPixels = 512
  private var viewerPrefetchDirection: ViewerPrefetchPlan.Direction = .forward
  private var libraryAccess: [ImageLibraryAccess] = []
  private var slideshowTask: Task<Void, Never>?
  private var slideshowGeneration = UUID()
  private var slideshowPresentedAsset: ImageAsset?
  private var slideshowActivity: SlideshowDisplayActivity?
  private let managesSlideshowDisplaySleep: Bool

  private static let thumbnailPlacementDefaultsKey = "ImageViewer.ThumbnailPlacement.v1"
  private static let showsVideosDefaultsKey = "ImageViewer.ShowsVideos.v1"
  private static let folderTreeDefaultsKey = "ImageViewer.ShowsFolderTree.v1"
  private static let viewerTipsDefaultsKey = "ImageViewer.ShowViewerTips.v1"
  private static let restoreOnLaunchDefaultsKey = "ImageViewer.RestoreWorkspaceOnLaunch.v1"
  private static let overviewNumbersDefaultsKey = "ImageViewer.ShowsOverviewNumbers.v1"
  private static let panModeDefaultsKey = "ImageViewer.PanInteractionMode.v1"
  private static let filenameDisplaySizeDefaultsKey = "ImageViewer.FilenameDisplaySize.v1"
  private static let imageLoadingModeDefaultsKey = "ImageViewer.ImageLoadingMode.v1"
  private static let imageCacheProfileDefaultsKey = "ImageViewer.ImageCacheProfile.v1"
  private static let imageInterpolationModeDefaultsKey = "ImageViewer.ImageInterpolationMode.v1"
  private static let slideshowIntervalDefaultsKey = "ImageViewer.SlideshowInterval.v1"
  private static let slideshowRepeatsDefaultsKey = "ImageViewer.SlideshowRepeats.v1"

  init(defaults: UserDefaults = .standard, monitorsSystemResources: Bool = true,
    photoMarkDatabaseURL: URL? = nil, batchFileOperator: BatchFileOperator = BatchFileOperator(),
    thumbnailDiskCache: ThumbnailDiskCache? = .shared,
    queryExecutor: LibraryQueryExecutor = .shared, deletionSession: FileDeletionSession? = nil,
    resourceGovernor: ImageResourceGovernor? = nil) {
    self.deletionSession = deletionSession ?? .shared
    self.queryExecutor = queryExecutor
    let queryReusePool = RustQueryReusePool()
    querySession = RustQuerySession(pool: queryReusePool)
    self.batchFileOperator = batchFileOperator
    videoGridPlayback = VideoGridPlaybackState(soundSession: mediaSoundSession)
    preferences = defaults
    spaceQuickPreviewEnabled = defaults.object(forKey: Self.quickPreviewDefaultsKey) as? Bool ?? true
    overviewDoubleClickAction = defaults.string(forKey: Self.overviewDoubleClickDefaultsKey)
      .flatMap(OverviewDoubleClickAction.init(rawValue:)) ?? .viewer
    automaticallyPlaysSingleMedia = defaults.object(forKey: Self.singleMediaAutoplayDefaultsKey) as? Bool ?? true
    repeatsVideoPlayback = defaults.bool(forKey: Self.videoRepeatDefaultsKey)
    frameLayout = ViewerFrameLayoutStore(defaults: defaults)
    recentPhotos = RecentPhotoStore(defaults: defaults)
    showsVideos = defaults.object(forKey: Self.showsVideosDefaultsKey) as? Bool ?? true
    photoMarks = PhotoMarkStore(databaseURL: photoMarkDatabaseURL,
      inMemory: photoMarkDatabaseURL == nil && defaults !== UserDefaults.standard)
    photoMarkPreferences = PhotoMarkPreferences(defaults: defaults)
    folderViewPreferences = FolderViewPreferences(defaults: defaults)
    restoresFolderFormats = defaults.object(forKey: "ImageViewer.RestoreFolderFormats.v1") as? Bool ?? true
    restoresFolderSearch = defaults.object(forKey: "ImageViewer.RestoreFolderSearch.v1") as? Bool ?? true
    restoresFolderMarks = defaults.object(forKey: "ImageViewer.RestoreFolderMarks.v1") as? Bool ?? true
    sessionPersistence = ViewerSessionPersistence(defaults: defaults)
    favoriteFolders = sessionPersistence.loadFavorites()
    showsFolderTree = defaults.bool(forKey: Self.folderTreeDefaultsKey)
    showsViewerTips = defaults.object(forKey: Self.viewerTipsDefaultsKey) as? Bool ?? true
    restoresWorkspaceOnLaunch = defaults.bool(forKey: Self.restoreOnLaunchDefaultsKey)
    managesSlideshowDisplaySleep = monitorsSystemResources
    slideshowInterval = SlideshowSettings.normalized(
      defaults.object(forKey: Self.slideshowIntervalDefaultsKey) == nil
        ? SlideshowSettings.defaultInterval : defaults.double(forKey: Self.slideshowIntervalDefaultsKey))
    slideshowRepeats = defaults.object(forKey: Self.slideshowRepeatsDefaultsKey) == nil
      ? true : defaults.bool(forKey: Self.slideshowRepeatsDefaultsKey)
    overviewThumbnailSize = OverviewThumbnailSizeState(defaults: defaults)
    showsOverviewNumbers = defaults.object(forKey: Self.overviewNumbersDefaultsKey) == nil
      ? true : defaults.bool(forKey: Self.overviewNumbersDefaultsKey)

    let loadingMode =
      defaults.string(forKey: Self.imageLoadingModeDefaultsKey)
      .flatMap(ImageLoadingMode.init(rawValue:)) ?? .comfortable
    imageLoadingMode = loadingMode
    let cacheProfile = defaults.string(forKey: Self.imageCacheProfileDefaultsKey)
      .flatMap(ImageCacheProfile.init(rawValue:)) ?? .standard
    imageCacheProfile = cacheProfile
    imageInterpolationMode =
      defaults.string(forKey: Self.imageInterpolationModeDefaultsKey)
      .flatMap(ImageInterpolationMode.init(rawValue:)) ?? .smooth
    let loadingGovernor = resourceGovernor ?? ImageResourceGovernor(mode: loadingMode, cacheProfile: cacheProfile)
    self.loadingGovernor = loadingGovernor
    folderComparison = FolderComparisonStore(defaults: defaults, photoMarks: photoMarks,
      loadingGovernor: loadingGovernor, queryReusePool: queryReusePool, queryExecutor: queryExecutor)
    let pipeline = ImagePipeline(governor: loadingGovernor)
    self.pipeline = pipeline
    aiUpscaling = AIUpscalingStore(pipeline: pipeline)
    wallpaperService = WallpaperService(pipeline: pipeline)
    thumbnailPipeline = ThumbnailPipeline(governor: loadingGovernor, diskCache: thumbnailDiskCache)
    exporter = ImageExporter(pipeline: pipeline)
    batchExporter = BatchImageExporter(pipeline: pipeline)

    thumbnailPanelPlacement =
      defaults.string(forKey: Self.thumbnailPlacementDefaultsKey)
      .flatMap(ThumbnailPanelPlacement.init(rawValue:)) ?? .left
    panInteractionMode =
      defaults.string(forKey: Self.panModeDefaultsKey)
      .flatMap(PanInteractionMode.init(rawValue:)) ?? .primaryDrag
    filenameDisplaySize =
      defaults.string(forKey: Self.filenameDisplaySizeDefaultsKey)
      .flatMap(FilenameDisplaySize.init(rawValue:)) ?? .medium
    inspectorPanel = nil
    if monitorsSystemResources {
      NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)
        .compactMap { $0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL }
        .sink { volume in Task { await loadingGovernor.volumeUnmounted(volume) } }
        .store(in: &sessionSubscriptions)
      resourceMonitor = ImageSystemResourceMonitor(isAppActive: NSApp?.isActive ?? true) {
        snapshot in
        queryReusePool.setReuseAllowed(snapshot.memoryPressure == .normal)
        Task { await loadingGovernor.update(snapshot) }
      }
    }
    objectWillChange.sink { [weak self] in self?.scheduleSessionSave() }
      .store(in: &sessionSubscriptions)
    viewerPan.objectWillChange.sink { [weak self] in self?.scheduleSessionSave() }
      .store(in: &sessionSubscriptions)
    folderComparison.objectWillChange.sink { [weak self] in
      self?.scheduleSessionSave()
      if self?.isPhotoMarking == true { self?.objectWillChange.send() }
    }
      .store(in: &sessionSubscriptions)
    for pane in [folderComparison.first, folderComparison.second] {
      pane.onCollectionOpened = { [weak self] opened, urls in
        self?.recordRecentFolders(opened: opened, sourceURLs: urls)
      }
      // Persist committed transforms without invalidating the root view, marks,
      // or filmstrips for each pointer delta. Live gestures are saved on commit.
      pane.viewport.objectWillChange.sink { [weak self] in self?.scheduleSessionSave() }
        .store(in: &sessionSubscriptions)
    }
    photoMarks.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
      .store(in: &sessionSubscriptions)
    photoMarks.$revision.dropFirst().sink { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, self.photoMarkFilter.isActive, !self.isPhotoMarking else { return }
        self.applyLibraryQuery()
      }
    }
      .store(in: &sessionSubscriptions)
    photoMarks.$errorMessage.compactMap { $0 }.removeDuplicates().sink { [weak self] message in
      Task { @MainActor [weak self] in
        self?.alert = ViewerAlert(title: PhotoMarkL10n.text("error.title"), message: message)
      }
    }
      .store(in: &sessionSubscriptions)
    for pane in [folderComparison.first, folderComparison.second] {
      pane.$assets.sink { [weak self] assets in
        guard !assets.isEmpty else { return }
        Task { @MainActor [weak self] in
          guard let self else { return }
          await self.photoMarks.waitUntilReady()
          self.photoMarks.reconcileAssets(assets)
        }
      }.store(in: &sessionSubscriptions)
    }
  }

  private func updateImageLoadingMode() {
    prefetchTask?.cancel()
    prefetchTask = nil
    let mode = imageLoadingMode
    let profile = imageCacheProfile
    let previousUpdate = loadingModeUpdateTask
    // Preserve selection order across actor hops when the picker changes rapidly.
    loadingModeUpdateTask = Task { [weak self, loadingGovernor] in
      await previousUpdate?.value
      guard let self, self.imageLoadingMode == mode, self.imageCacheProfile == profile else { return }
      await loadingGovernor.setMode(mode)
      await loadingGovernor.setCacheProfile(profile)
      guard self.imageLoadingMode == mode, self.imageCacheProfile == profile else { return }
      self.prefetchAroundCurrentPosition()
      await self.refreshImageCacheUsage()
    }
  }

  var currentAsset: ImageAsset? {
    assets.indices.contains(currentIndex) ? assets[currentIndex] : nil
  }

  var selectedAssets: [ImageAsset] {
    if let cachedSelectedAssets { return cachedSelectedAssets }
    if selectedURLs.count == 1, let currentAsset, selectedURLs.contains(currentAsset.url) {
      cachedSelectedAssets = [currentAsset]
      return [currentAsset]
    }
    let selected = visibleAssets(matching: selectedURLs)
    cachedSelectedAssets = selected
    return selected
  }

  var showsOverviewSelectionActions: Bool {
    // Marquee selection changes continuously. Keep the footer at its starting
    // height until mouse-up so its appearance cannot resize/cancel the drag.
    presentationMode == .overview && (overviewSelectionSession?.baseline.count ?? selectedURLs.count) > 1
  }

  var canViewSelectedFiles: Bool {
    presentationMode == .overview && !showsHome && !isVideoFullScreenPresented
      && canStartBatchOperation
  }

  func viewSelectedFiles(together: Bool = false) {
    guard canViewSelectedFiles else { return }
    if deferForUnsavedEdits({ [weak self] in self?.viewSelectedFiles(together: together) }) { return }
    let chosen = selectedAssets
    let chosenURLs = Set(chosen.map(\.url))
    let anchorURL = selectionAnchor.flatMap { assets.indices.contains($0) ? assets[$0].url : nil }
    let saved = SelectionViewingSession(memberIDs: Set(chosen.map(\.sessionID)),
      overviewFocusID: currentAsset?.sessionID,
      overviewImagesPerPage: imagesPerPage,
      scrollX: overviewScrollOrigin.map { Double($0.x) }, scrollY: overviewScrollOrigin.map { Double($0.y) },
      overviewAnchorID: selectionAnchor.flatMap { assets.indices.contains($0) ? assets[$0].sessionID : nil },
      overviewViewportWidth: overviewScrollWidth.map { Double($0) }, overviewThumbnailSize: Double(thumbnailSize))
    pauseSlideshow()
    selectionViewingContext = SelectionViewingContext(saved: saved, overviewAssets: assets,
      query: libraryQuery, markFilter: photoMarkFilter, memberURLs: chosenURLs,
      overviewFocusURL: currentAsset?.url, overviewAnchorURL: anchorURL)
    overviewMediaPreview.setEnabled(false)
    videoGridPlayback.reset()
    pageStartIndex = 0
    currentIndex = 0
    assets = chosen
    imagesPerPage = together ? min(10, chosen.count) : 1
    let focus = together ? 0 : (chosen.firstIndex { $0.sessionID == saved.overviewFocusID } ?? 0)
    currentIndex = focus
    if !together { pageStartIndex = focus }
    rememberQueryFocus(currentAsset)
    selectedURLs = chosenURLs
    selectionAnchor = focus
    presentationMode = .viewer
    resetViewport()
    refreshMetadata()
    prefetchAroundCurrentPosition()
  }

  /// Called only at accepted query commits; no reread or decode on entry/exit.
  private func selectionViewingAssets(from full: [ImageAsset]) -> [ImageAsset] {
    guard var context = selectionViewingContext else { return full }
    var changed = false
    if context.query != libraryQuery || context.markFilter != photoMarkFilter {
      context.saved.scrollX = nil; context.saved.scrollY = nil
      context.query = libraryQuery; context.markFilter = photoMarkFilter
      changed = true
    }
    if context.overviewAssets != full {
      if !context.overviewAssets.lazy.map(\.url).elementsEqual(full.lazy.map(\.url)) {
        context.saved.scrollX = nil; context.saved.scrollY = nil
      }
      context.overviewAssets = full; changed = true
    }
    if changed { selectionViewingContext = context }
    return full.filter { context.memberURLs.contains($0.url) }
  }

  private func finishSelectionViewing() {
    guard let context = selectionViewingContext else { return }
    pauseSlideshow()
    selectionViewingContext = nil
    pageStartIndex = 0; currentIndex = 0
    assets = context.overviewAssets
    imagesPerPage = min(10, max(1, context.saved.overviewImagesPerPage))
    var focusedIndex: Int?, anchorIndex: Int?, firstSelectedIndex: Int?
    var restoredSelection: [ImageAsset] = []
    restoredSelection.reserveCapacity(min(context.memberURLs.count, assets.count))
    for (index, asset) in assets.enumerated() {
      if asset.url == context.overviewFocusURL { focusedIndex = index }
      if asset.url == context.overviewAnchorURL { anchorIndex = index }
      if context.memberURLs.contains(asset.url) {
        restoredSelection.append(asset)
        if firstSelectedIndex == nil { firstSelectedIndex = index }
      }
    }
    let focus = focusedIndex ?? firstSelectedIndex ?? 0
    currentIndex = focus; pageStartIndex = focus
    selectedURLs = Set(restoredSelection.map(\.url))
    cachedSelectedAssets = restoredSelection
    selectionAnchor = anchorIndex ?? firstSelectedIndex
    rememberQueryFocus(currentAsset)
    pendingOverviewScrollRestore = nil
    if !assets.isEmpty, let x = context.saved.scrollX, let y = context.saved.scrollY,
      x.isFinite, y.isFinite {
      pendingOverviewScrollRestore = SelectionOverviewScrollRestore(origin: CGPoint(x: x, y: y),
        viewportWidth: context.saved.overviewViewportWidth, thumbnailSize: context.saved.overviewThumbnailSize)
    }
    resetViewport()
    refreshMetadata()
  }

  func rememberOverviewScrollOrigin(_ origin: CGPoint, viewportWidth: CGFloat? = nil) {
    guard presentationMode == .overview, selectionViewingContext == nil,
      pendingOverviewScrollRestore == nil else { return }
    overviewScrollOrigin = origin
    overviewScrollWidth = viewportWidth
  }

  @discardableResult
  func restoreOverviewScrollPosition(in scroll: NSScrollView) -> Bool {
    guard let restoration = pendingOverviewScrollRestore, let document = scroll.documentView else { return false }
    pendingOverviewScrollRestore = nil
    let bounds = scroll.contentView.bounds
    // A different grid needs a logical focus reveal, not an old pixel offset.
    if let width = restoration.viewportWidth, abs(width - bounds.width) > 1 { return false }
    if let size = restoration.thumbnailSize, abs(size - Double(thumbnailSize)) > 0.1 { return false }
    let origin = restoration.origin
    let point = CGPoint(x: max(0, min(origin.x, document.frame.width - bounds.width)),
      y: max(0, min(origin.y, document.frame.height - bounds.height)))
    scroll.contentView.scroll(to: point)
    scroll.reflectScrolledClipView(scroll.contentView)
    overviewScrollOrigin = point
    overviewScrollWidth = bounds.width
    return true
  }

  private func discardSelectionViewingForNewSource() {
    selectionViewingContext = nil
    pendingOverviewScrollRestore = nil
    overviewScrollOrigin = nil
    overviewScrollWidth = nil
  }

  private func remapSelectionViewing(_ mapping: [URL: URL]) {
    guard var context = selectionViewingContext else { return }
    let ids = Dictionary(allAssets.compactMap { asset -> (String, String)? in
      guard let url = mapping[asset.url] else { return nil }
      return (asset.sessionID, asset.replacingURL(url).sessionID)
    }, uniquingKeysWith: { first, _ in first })
    context.saved.memberIDs = Set(context.saved.memberIDs.map { ids[$0] ?? $0 })
    if let id = context.saved.overviewFocusID { context.saved.overviewFocusID = ids[id] ?? id }
    if let id = context.saved.overviewAnchorID { context.saved.overviewAnchorID = ids[id] ?? id }
    context.memberURLs = Set(context.memberURLs.map { mapping[$0] ?? $0 })
    if let url = context.overviewFocusURL { context.overviewFocusURL = mapping[url] ?? url }
    if let url = context.overviewAnchorURL { context.overviewAnchorURL = mapping[url] ?? url }
    context.overviewAssets = context.overviewAssets.map { asset in
      mapping[asset.url].map { asset.replacingURL($0) } ?? asset
    }
    selectionViewingContext = context
  }

  func visibleAsset(at url: URL) -> ImageAsset? {
    if assetURLIndex == nil { assetURLIndex = AssetURLIndex(assets) }
    guard let index = assetURLIndex?.firstIndex(for: url) else { return nil }
    return assets[index]
  }

  private func visibleAssets(matching urls: Set<URL>) -> [ImageAsset] {
    guard !urls.isEmpty else { return [] }
    if assetURLIndex == nil { assetURLIndex = AssetURLIndex(assets) }
    return assetURLIndex!.assets(matching: urls, in: assets)
  }

  /// Freeze map targets separately from the thumbnail selection, including pins
  /// outside the geographic filter. Retaining assets also retains ZIP leases.
  var batchAssets: [ImageAsset] { explicitBatchAssets ?? selectedAssets }

  func batchTargets(urls: Set<URL>?) -> [ImageAsset] {
    guard let urls else { return selectedAssets }
    guard !urls.isEmpty else { return [] }
    if mapAssetURLIndex == nil { mapAssetURLIndex = AssetURLIndex(mapAssets) }
    return mapAssetURLIndex!.assets(matching: urls, in: mapAssets)
  }

  func prepareExternalFileDrag() -> ExternalFileDragPayload? {
    guard !showsHome, canStartBatchOperation else { return nil }
    do { return try ExternalFileDragPayload(assets: selectedAssets) }
    catch {
      alert = ViewerAlert(title: BatchActionsL10n.text("share.unavailable"),
        message: BatchActionsL10n.text("drag.unavailable"))
      return nil
    }
  }

  var isBatchBusy: Bool {
    isRenaming || isBatchExporting || isManagingFiles || isPreparingTrash || isManagingFolders
  }

  var canStartBatchOperation: Bool {
    canStartBatchOperation(urls: nil)
  }

  func canStartBatchOperation(urls: Set<URL>?) -> Bool {
    quickPreviewController == nil && presentationMode != .folderComparison && !isLoading && !isFiltering && !isBatchBusy && !isSavingMetadata && !isExporting
      && batchSheet == nil && overviewSelectionSession == nil
      && wallpaperRequest == nil && !isSettingWallpaper && !showsPhotoMarkEditor
      && !showsPhotoMarkTrackingReport && !showsAIUpscaling && motionMediaAsset == nil
      && !batchTargets(urls: urls).isEmpty
  }

  func canExportBatchImages(urls: Set<URL>? = nil) -> Bool {
    canStartBatchOperation(urls: urls) && !batchTargets(urls: urls).contains(where: \.isPlaybackMedia)
  }

  var canOpenMotionMedia: Bool {
    guard let asset = currentAsset else { return false }
    guard asset.isVideo || (["gif", "png", "apng", "webp"].contains(asset.fileExtension)
      && (currentMetadata?.frameCount ?? 1) > 1) else { return false }
    return canStartBatchOperation(urls: [asset.url])
  }

  func presentMotionMedia(_ asset: ImageAsset? = nil) {
    guard let target = asset ?? currentAsset, !target.isAudio,
      canStartBatchOperation(urls: [target.url]) else { return }
    motionMediaAsset = target
  }

  func selectForBatch(index: Int, modifiers: NSEvent.ModifierFlags) {
    guard motionMediaAsset == nil, assets.indices.contains(index), batchSheet == nil, !isBatchBusy,
      overviewSelectionSession == nil else { return }
    let targetURL = assets[index].url
    if index != currentIndex, deferForUnsavedEdits({ [weak self] in
      guard let self, let updated = self.assets.firstIndex(where: { $0.url == targetURL }) else { return }
      self.selectForBatch(index: updated, modifiers: modifiers)
    }) { return }
    if modifiers.contains(.shift) {
      let candidate = selectionAnchor ?? currentIndex
      let anchor = assets.indices.contains(candidate) ? candidate : index
      // Keep the first endpoint fixed even after Clear Selection. Otherwise
      // each Shift-click moves the anchor to the previous range's far end.
      selectionAnchor = anchor
      let range = Set(assets[min(anchor, index)...max(anchor, index)].map(\.url))
      selectedURLs = modifiers.contains(.command) ? selectedURLs.union(range) : range
    } else if modifiers.contains(.command) {
      let url = assets[index].url
      if selectedURLs.contains(url) { selectedURLs.remove(url) }
      else { selectedURLs.insert(url) }
      selectionAnchor = index
    } else {
      selectedURLs = [assets[index].url]
      selectionAnchor = index
    }
    focus(index: index)
  }

  /// Tap recognition may finish after a sort, filter, or folder change. Resolve
  /// the card's identity again instead of selecting whatever now has its index.
  @discardableResult
  func selectOverviewCard(url: URL, modifiers: NSEvent.ModifierFlags) -> Bool {
    guard presentationMode == .overview, !showsHome, !isLoading, !isFiltering,
      motionMediaAsset == nil, batchSheet == nil, !isBatchBusy,
      overviewSelectionSession == nil else { return false }
    if assetURLIndex == nil { assetURLIndex = AssetURLIndex(assets) }
    guard let index = assetURLIndex?.firstIndex(for: url) else { return false }
    selectForBatch(index: index, modifiers: modifiers)
    return true
  }

  /// A context menu can outlive the list order that opened it. Resolve its file
  /// again, and never fall back to the previous selection if it has disappeared.
  @discardableResult
  func prepareBatchContextSelection(url: URL, action: @escaping (AppStore) -> Void = { _ in }) -> Bool {
    guard canStartBatchOperation(urls: [url]),
      let index = assets.firstIndex(where: { $0.url == url }) else { return false }
    if !selectedURLs.contains(url) {
      // Defer both the selection and its command. Otherwise a command can run
      // against the previous selection while the save prompt is still open.
      if index != currentIndex, deferForUnsavedEdits({ [weak self] in
        self?.prepareBatchContextSelection(url: url, action: action)
      }) { return false }
      selectForBatch(index: index, modifiers: [])
    }
    guard selectedURLs.contains(url) else { return false }
    action(self)
    return true
  }

  func selectAllAssets() {
    guard motionMediaAsset == nil, batchSheet == nil, !isBatchBusy else { return }
    if let session = overviewSelectionSession { finishOverviewSelection(session.id) }
    selectedURLs = Set(assets.map(\.url))
    if selectionAnchor == nil { selectionAnchor = currentIndex }
  }

  func clearSelection() {
    guard motionMediaAsset == nil, batchSheet == nil, !isBatchBusy else { return }
    if let session = overviewSelectionSession { finishOverviewSelection(session.id) }
    selectedURLs = []
    selectionAnchor = nil
  }

  func beginOverviewSelection(modifiers: NSEvent.ModifierFlags) -> UUID? {
    guard presentationMode == .overview, !assets.isEmpty, !isLoading, batchSheet == nil, !isBatchBusy,
      overviewSelectionSession == nil else { return nil }
    let session = OverviewSelectionSession(
      libraryRevision: libraryRevision, baseline: selectedURLs,
      allowedURLs: Set(assets.map(\.url)), operation: .init(modifiers: modifiers))
    overviewSelectionSession = session
    return session.id
  }

  func updateOverviewSelection(_ id: UUID, hits: Set<URL>) {
    guard let session = overviewSelectionSession, session.id == id,
      session.libraryRevision == libraryRevision, !isLoading,
      batchSheet == nil, !isBatchBusy else { return }
    let selection = session.operation.applying(
      hits: hits.intersection(session.allowedURLs), to: session.baseline)
    // 드래그 중 초점/메타데이터/선읽기를 바꾸지 않아 자동 스크롤과 디코딩 폭주를 막습니다.
    if selectedURLs != selection { selectedURLs = selection }
  }

  func finishOverviewSelection(_ id: UUID) {
    guard overviewSelectionSession?.id == id else { return }
    overviewSelectionSession = nil
    selectionAnchor = assets.firstIndex { selectedURLs.contains($0.url) }
  }

  func cancelOverviewSelection(_ id: UUID) {
    guard let session = overviewSelectionSession, session.id == id else { return }
    overviewSelectionSession = nil
    if session.libraryRevision == libraryRevision { selectedURLs = session.baseline }
  }

  func presentBatchRename(urls: Set<URL>? = nil) {
    let targets = batchTargets(urls: urls)
    guard canStartBatchOperation(urls: urls), !targets.contains(where: \.isReadOnly) else { return }
    explicitBatchAssets = targets
    batchSheet = .rename
  }

  func presentBatchExport(urls: Set<URL>? = nil) {
    guard canExportBatchImages(urls: urls), !ExportFormat.available.isEmpty else { return }
    explicitBatchAssets = batchTargets(urls: urls)
    batchSheet = .export
  }

  func presentWatermark(urls: Set<URL>? = nil) {
    guard canExportBatchImages(urls: urls), !ExportFormat.available.isEmpty else { return }
    pauseSlideshow()
    explicitBatchAssets = batchTargets(urls: urls)
    batchSheet = .watermark
  }

  var savedWatermarkOptions: WatermarkOptions {
    guard let data = preferences.data(forKey: "ImageViewer.Watermark.v1"),
      let options = try? JSONDecoder().decode(WatermarkOptions.self, from: data)
    else { return .disabled }
    return options
  }

  func rememberWatermarkOptions(_ options: WatermarkOptions) {
    guard (try? options.validate()) != nil, let data = try? JSONEncoder().encode(options) else { return }
    preferences.set(data, forKey: "ImageViewer.Watermark.v1")
  }

  /// Capture file identities before presenting a native menu. Selection can
  /// change while it is open; the sharing service retains this immutable list.
  func prepareFileSharing(urls: Set<URL>? = nil) -> [ImageAsset]? {
    guard !showsHome, canStartBatchOperation(urls: urls) else { return nil }
    pauseSlideshow()
    return batchTargets(urls: urls)
  }

  func shareSelectedFiles(urls: Set<URL>? = nil, from anchor: NSView? = nil) {
    guard let targets = prepareFileSharing(urls: urls) else { return }
    FileSharingService.shared.share(urls: targets.map(\.url), retaining: targets, from: anchor)
  }

  func openSelectedFilesWithApplication(urls: Set<URL>? = nil) {
    guard let targets = prepareFileSharing(urls: urls) else { return }
    FileSharingService.shared.chooseApplication(urls: targets.map(\.url), retaining: targets)
  }

  var canConvertSelectedMotionMedia: Bool {
    // Motion tools operate on one file. Never substitute the keyboard-focused
    // file for an unrelated single selection or a mixed multi-selection.
    selectedAssets.count == 1 && selectedAssets.first?.id == currentAsset?.id && canOpenMotionMedia
  }

  var canPresentMediaConversion: Bool {
    !showsHome && !isVideoFullScreenPresented
      && ((canExportBatchImages() && !ExportFormat.available.isEmpty) || canConvertSelectedMotionMedia)
  }

  func presentSelectedMotionConversion() {
    guard canConvertSelectedMotionMedia else { return }
    presentMotionMedia(selectedAssets.first)
  }

  func canPerformFileOperation(_ operation: BatchFileOperation, urls: Set<URL>? = nil) -> Bool {
    guard !showsHome, !isVideoFullScreenPresented,
      presentationMode == .viewer || presentationMode == .overview,
      canStartBatchOperation(urls: urls) else { return false }
    let targets = urls.map { visibleAssets(matching: $0) } ?? selectedAssets
    guard !targets.isEmpty, urls == nil || targets.count == urls?.count else { return false }
    return operation == .copy || !targets.contains(where: \.isReadOnly)
  }

  func presentFileOperation(_ operation: BatchFileOperation, urls: Set<URL>? = nil) {
    if operation != .copy, deferForUnsavedEdits({ [weak self] in self?.presentFileOperation(operation, urls: urls) }) { return }
    guard canPerformFileOperation(operation, urls: urls) else { return }
    let targets = urls.map { visibleAssets(matching: $0) } ?? selectedAssets
    let request = BatchFileOperationRequest(operation: operation, assets: targets)
    videoGridPlayback.pauseAll()
    overviewMediaPreview.setEnabled(false)
    if operation == .trash, deletionSession.skipsConfirmation {
      startTrash(request)
    } else {
      fileOperationRequest = request
      explicitBatchAssets = targets
      batchSheet = .fileOperation
    }
  }

  var canPresentFolderDrop: Bool {
    !showsHome && canManageFolders && quickPreviewController == nil && overviewSelectionSession == nil
      && (presentationMode == .viewer || presentationMode == .overview)
  }

  @discardableResult
  func presentFolderDrop(assets: [ImageAsset], into folder: URL) -> Bool {
    guard canPresentFolderDrop, !assets.isEmpty, folder.isFileURL,
      !assets.contains(where: \.isReadOnly) else { return false }
    // A folder drop can become a move in the transfer sheet. Resolve edits
    // before showing that sheet, retaining the dragged URLs across a save.
    if assets.contains(where: { imageEditHistory.dirtyURLs.contains($0.url) }),
      deferForUnsavedEdits({ [weak self] in
        guard let self else { return }
        let refreshed = assets.compactMap { self.visibleAsset(at: $0.url) }
        guard refreshed.count == assets.count else { return }
        self.presentFolderDrop(assets: refreshed, into: folder)
      }) { return true }
    pauseSlideshow()
    videoGridPlayback.pauseAll()
    overviewMediaPreview.setEnabled(false)
    fileOperationRequest = BatchFileOperationRequest(operation: .copy, assets: assets,
      droppedFolder: folder, access: libraryAccess + folderTree.accessGrants + [ImageLibraryAccess([folder])])
    explicitBatchAssets = assets
    batchSheet = .fileOperation
    return true
  }

  /// Suppression is committed only by this affirmative action, never by Cancel.
  func confirmTrash(requestID: UUID, skipFurtherConfirmations: Bool) {
    guard batchSheet == .fileOperation, !isBatchBusy,
      let request = fileOperationRequest, request.id == requestID,
      request.operation == .trash else { return }
    if skipFurtherConfirmations { deletionSession.skipForThisRun() }
    batchSheet = nil
    startTrash(request)
  }

  private func startTrash(_ request: BatchFileOperationRequest) {
    guard !isBatchBusy, request.operation == .trash else { return }
    pauseSlideshow()
    isPreparingTrash = true
    trashOperationTask = Task {
      defer { isPreparingTrash = false; trashOperationTask = nil }
      do {
        let plan = try await Task.detached(priority: .userInitiated) {
          try BatchFileOperationPlanner.plan(assets: request.assets, operation: .trash)
        }.value
        // No suspension between releasing the planning reservation and acquiring
        // executeFileOperation's reservation. Repeated Delete cannot overlap I/O.
        isPreparingTrash = false
        let result = await executeFileOperation(plan, request: request)
        if !result.failures.isEmpty {
          let summary = FileOperationsL10n.format("result.summary", result.completed.count, result.failures.count)
          let failures = result.failures.prefix(5).map { "\($0.sourceURL.lastPathComponent): \($0.message)" }
          let message = ([summary] + failures).joined(separator: "\n")
          alert = ViewerAlert(title: FileOperationsL10n.text("trash.title"),
            message: alert.map { $0.message + "\n" + message } ?? message)
        }
      } catch {
        show(error: error, title: FileOperationsL10n.text("error.title"))
      }
    }
  }

  func waitForTrashOperation() async { await trashOperationTask?.value }

  func performFileOperation(_ plan: BatchFileOperationPlan,
    progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async -> BatchFileOperationResult {
    await executeFileOperation(plan, request: batchSheet == .fileOperation ? fileOperationRequest : nil,
      progress: progress)
  }

  private func executeFileOperation(_ plan: BatchFileOperationPlan,
    request: BatchFileOperationRequest?,
    progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async -> BatchFileOperationResult {
    let sources = Set(plan.entries.map { $0.sourceURL.standardizedFileURL })
    guard !isBatchBusy, let request,
      request.allows(plan.operation),
      plan.conversion == nil || (request.droppedFolder != nil && plan.operation == .copy),
      sources == Set(request.assets.map { $0.url.standardizedFileURL }),
      sources.count == plan.entries.count,
      plan.operation == .copy || !request.assets.contains(where: \.isReadOnly) else {
      return BatchFileOperationResult(completed: [], failures: plan.entries.map {
        BatchFileOperationFailure(sourceURL: $0.sourceURL,
          message: FileOperationsL10n.text("error.selectionChanged"))
      }, wasCancelled: false)
    }
    isManagingFiles = true
    cancelQuery()
    prefetchTask?.cancel()
    metadataTask?.cancel()
    defer {
      isManagingFiles = false
      refreshMetadata()
      prefetchAroundCurrentPosition()
      scheduleSessionSave()
    }
    // Freeze inheritance for this operation. A settings change while copying
    // must not give different files in the same batch different policies.
    let inheritsCopyClassifications = plan.conversion == nil
      ? photoMarkPreferences.inheritOnCopy : photoMarkPreferences.inheritOnExport
    let preservesClassifications = plan.operation != .copy || inheritsCopyClassifications
    if preservesClassifications {
      await photoMarks.waitUntilReady()
      // Finish capturing a just-added mark's file reference before moving or
      // trashing its source. That reference also permits later restoration.
      await photoMarks.flushAsync()
    }
    guard !preservesClassifications || photoMarks.isReady else {
      return BatchFileOperationResult(completed: [], failures: plan.entries.map {
        BatchFileOperationFailure(sourceURL: $0.sourceURL,
          message: photoMarks.errorMessage ?? PhotoMarkL10n.text("storage.error"))
      }, wasCancelled: false)
    }
    // Capture aliases before changing the disk. Foundation may standardize a
    // /private path differently once its last file no longer exists.
    let sourceAssets = Dictionary(request.assets.map { ($0.url.standardizedFileURL, $0) },
      uniquingKeysWith: { first, _ in first })
    let canonicalURLs = Dictionary(allAssets.map { ($0.url, $0.url.standardizedFileURL) },
      uniquingKeysWith: { first, _ in first })
    let canonicalLocations = Dictionary(sourceLocations.map { ($0.url, $0.url.standardizedFileURL) },
      uniquingKeysWith: { first, _ in first })
    let recentIDs = request.assets.map { (source: $0.url.standardizedFileURL, id: $0.sessionID) }
    let marks = preservesClassifications
      ? Dictionary(request.assets.map { ($0.url.standardizedFileURL, photoMarks.marks(for: $0)) },
        uniquingKeysWith: { first, _ in first }) : [:]
    let result = await batchFileOperator.execute(plan, exporter: exporter, quality: exportQuality, progress: progress)
    // Cancelling a batch stops future files. Already committed files must still
    // be reconciled even though the caller's task is now cancelled.
    await Task {
      await reconcileFileOperation(result, operation: plan.operation, marks: marks,
        preservesClassifications: preservesClassifications,
        sourceAssets: sourceAssets, canonicalURLs: canonicalURLs,
        canonicalLocations: canonicalLocations, recentIDs: recentIDs)
    }.value
    if plan.operation != .trash {
      showStatus(FileOperationsL10n.format("status.completed", result.completed.count, result.failures.count))
    }
    if preservesClassifications, !photoMarks.isReady {
      show(error: PhotoMarkPersistenceError(message: photoMarks.errorMessage ?? PhotoMarkL10n.text("storage.error")),
        title: PhotoMarkL10n.text("storage.error"))
    }
    return result
  }

  private func reconcileFileOperation(_ result: BatchFileOperationResult,
    operation: BatchFileOperation, marks: [URL: Set<PhotoMarkSlot>],
    preservesClassifications: Bool,
    sourceAssets: [URL: ImageAsset], canonicalURLs: [URL: URL],
    canonicalLocations: [URL: URL], recentIDs: [(source: URL, id: String)]) async {
    guard !result.completed.isEmpty else { return }
    let oldFocus = currentAsset?.url
    let oldIndex = currentIndex
    let completedSources = Set(result.completed.map(\.sourceURL))
    let removedURLs = Set(canonicalURLs.compactMap { completedSources.contains($0.value) ? $0.key : nil })
    var destinations: [ImageAsset] = []
    if operation != .trash {
      // A later file can fail after the destination disk disappears. Completed
      // entries carry their verified identity and bookmark, so reconciliation
      // never depends on rereading that disk before saving their classifications.
      let uncapturedURLs = result.completed.filter { $0.destinationAsset == nil }.compactMap(\.destinationURL)
      destinations = result.completed.compactMap(\.destinationAsset)
      if !uncapturedURLs.isEmpty {
        destinations += (try? await library.assets(from: uncapturedURLs, includesVideos: true)) ?? []
      }
      let byURL = Dictionary(destinations.map { ($0.url.standardizedFileURL, $0) },
        uniquingKeysWith: { first, _ in first })
      var markMapping: [String: String] = [:]
      for entry in result.completed where preservesClassifications {
        guard let source = sourceAssets[entry.sourceURL],
          let destinationURL = entry.destinationURL,
          let destination = byURL[destinationURL.standardizedFileURL] else { continue }
        if let reference = entry.destinationReference {
          await photoMarks.commitTransferredMarks(marks[entry.sourceURL] ?? [], from: source,
            to: destination, reference: reference, moving: operation == .move)
        } else if operation == .move {
          markMapping[source.photoMarkID] = destination.photoMarkID
        } else {
          photoMarks.inheritMarks(marks[entry.sourceURL] ?? [], for: destination)
        }
      }
      if !markMapping.isEmpty { photoMarks.remapAssets(markMapping) }
      await photoMarks.reconcileAssets(destinations)?.wait()
    }
    if operation != .copy {
      if var context = selectionViewingContext {
        context.overviewAssets.removeAll { removedURLs.contains($0.url) }
        context.saved.scrollX = nil; context.saved.scrollY = nil
        selectionViewingContext = context
      }
      allAssets.removeAll { removedURLs.contains($0.url) }
      mapAssets.removeAll { removedURLs.contains($0.url) }
      assets.removeAll { removedURLs.contains($0.url) }
      selectedURLs.subtract(removedURLs)
      sourceLocations.removeAll { canonicalLocations[$0.url].map(completedSources.contains) ?? false }
      if sourceLocations.isEmpty, let currentFolderURL {
        sourceLocations = [SessionLocation(url: currentFolderURL)]
      }
      for url in removedURLs { adjustments.removeValue(forKey: url); imageEditHistory.remove(url) }
      for recent in recentIDs where completedSources.contains(recent.source) { removeRecentPhoto(recent.id) }
      viewerPresentedAssets.removeAll()
      aiUpscaling.prepare(sourceURL: nil)
      videoGridPlayback.reset()
      // Trash removes these assets from every collection. Keep unrelated decoded
      // images for the next file and return navigation; caches remain bounded and
      // source-version validation still rejects missing/replaced files.
      if operation != .trash {
        await pipeline.purgeCaches()
        await thumbnailPipeline.purgeCache()
      }
    }
    if operation != .trash, let folder = currentFolderURL {
      // A destination in the current folder is immediately available with the
      // current filters applied, including moves from a multi-folder selection.
      let existing = Set(allAssets.map { $0.url.standardizedFileURL })
      let additions = destinations.filter {
        $0.url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL
          && !existing.contains($0.url.standardizedFileURL)
      }
      if !additions.isEmpty {
        allAssets.append(contentsOf: additions)
        if let queried = try? await queryAssets(allAssets, options: libraryQuery) {
          allAssets = queried.all
          mapAssets = queried.map
          assets = selectionViewingAssets(from: queried.visible)
        }
      }
    }
    currentIndex = assets.firstIndex { $0.url == oldFocus } ?? min(oldIndex, max(0, assets.count - 1))
    pageStartIndex = currentIndex
    rememberQueryFocus(currentAsset)
    selectedURLs.formIntersection(Set(assets.map(\.url)))
    if selectedURLs.isEmpty, let currentAsset { selectedURLs = [currentAsset.url] }
    selectionAnchor = assets.firstIndex { selectedURLs.contains($0.url) }
    if currentAsset?.url != oldFocus { resetViewport() }
  }

  func renameSelectedFiles(using plan: BatchRenamePlan) async throws {
    guard !isBatchBusy, !isLoading, !isSavingMetadata, !isExporting else { return }
    let recordWork = makeRecentWorkRecorder()
    let targets = Set(plan.entries.map(\.sourceURL).map(\.standardizedFileURL))
    guard !allAssets.contains(where: { $0.isReadOnly && targets.contains($0.url.standardizedFileURL) }) else {
      throw LibraryAccessError.readOnlyArchive
    }
    isRenaming = true
    prefetchTask?.cancel()
    metadataTask?.cancel()
    defer { isRenaming = false }
    await photoMarks.waitUntilReady()
    guard photoMarks.isReady else {
      throw PhotoMarkPersistenceError(message: photoMarks.errorMessage ?? PhotoMarkL10n.text("storage.error"))
    }
    // Standardization may change when a file stops existing, so capture keys before any move.
    let sourceKeys = allAssets.map { (original: $0.url, canonical: $0.url.standardizedFileURL) }
    let mapping: [URL: URL]
    do {
      let renamed = try await batchRenamer.apply(plan)
      // Foundation standardizes /private/tmp to /tmp, among other path aliases.
      // Translate the planner's canonical keys back to the URLs used by the open library.
      mapping = Dictionary(uniqueKeysWithValues: sourceKeys.compactMap { source in
        guard let destination = renamed[source.canonical] else { return nil }
        return (source.original, destination)
      })
    } catch {
      refreshMetadata()
      prefetchAroundCurrentPosition()
      throw error
    }
    let focusedURL = currentAsset.map { mapping[$0.url] ?? $0.url }
    imageEditHistory.remap(mapping)
    let previousAdjustments = adjustments
    for source in mapping.keys { adjustments.removeValue(forKey: source) }
    for (source, destination) in mapping {
      adjustments[destination] = previousAdjustments[source]
    }
    selectedURLs = Set(selectedURLs.map { mapping[$0] ?? $0 })
    let renamedMarkIDs = allAssets.reduce(into: [String: String]()) { result, asset in
      guard let destination = mapping[asset.url] else { return }
      result[asset.photoMarkID] = asset.replacingURL(destination).photoMarkID
    }
    photoMarks.remapAssets(renamedMarkIDs)
    remapSelectionViewing(mapping)
    // Refresh only the open library so an explicit selection from several folders stays intact.
    allAssets = allAssets.map { asset in
      mapping[asset.url].map { asset.replacingURL($0) } ?? asset
    }
    sourceLocations = sourceLocations.map { location in
      mapping[location.url].map { SessionLocation(url: $0) } ?? location
    }
    let queried = try await queryAssets(allAssets, options: libraryQuery)
    allAssets = queried.all
    mapAssets = queried.map
    assets = selectionViewingAssets(from: queried.visible)
    currentIndex = assets.firstIndex { $0.url == focusedURL } ?? 0
    rememberQueryFocus(currentAsset)
    pageStartIndex = currentIndex
    selectionAnchor = currentIndex
    await pipeline.purgeCaches()
    await thumbnailPipeline.purgeCache()
    for source in mapping.keys { discardRecentPhoto(source.standardizedFileURL.absoluteString) }
    recordWork(allAssets.filter { mapping.values.contains($0.url) })
    refreshMetadata()
    prefetchAroundCurrentPosition()
    showStatus(L10n.format("%d개 파일 이름 변경 완료", mapping.count))
  }

  func convertSelectedFiles(
    items: [BatchExportItem], format: ExportFormat, quality: Double,
    resize: BatchResizeOptions = .original,
    watermark: WatermarkOptions = .disabled,
    progress: @escaping @Sendable (Int, Int) -> Void
  ) async -> BatchExportResult {
    let recordWork = makeRecentWorkRecorder()
    let sources = allAssets
    isBatchExporting = true
    defer { isBatchExporting = false }
    let classifications: PhotoMarkExportContext
    do {
      classifications = try await prepareExportPhotoMarks(sourceURLs: items.map(\.sourceURL))
    } catch {
      return BatchExportResult(completed: [], failures: error is CancellationError ? [] : items.map {
        BatchExportFailure(sourceURL: $0.sourceURL, message: error.localizedDescription)
      }, wasCancelled: error is CancellationError)
    }
    let result = await batchExporter.export(
      items: items, format: format, quality: quality, resize: resize, watermark: watermark,
      adjustments: adjustments, photoMarkSourceURLs: Set(classifications.marks.keys), progress: progress)
    do {
      try await classifications.commit(result.completed)
      let completedSources = Set(result.completed.map { $0.sourceURL.standardizedFileURL })
      recordWork(sources.filter { completedSources.contains($0.url.standardizedFileURL) })
    }
    catch { show(error: error, title: PhotoMarkL10n.text("storage.error")) }
    return result
  }

  var currentAdjustments: ImageAdjustments {
    guard let currentAsset else { return .identity }
    return adjustments[currentAsset.url, default: .identity]
  }

  var visibleAssets: [ImageAsset] {
    guard !assets.isEmpty else { return [] }
    let end = min(assets.count, pageStartIndex + imagesPerPage)
    return Array(assets[pageStartIndex..<end])
  }

  var canPan: Bool {
    !isEditingViewerFrames && currentAsset?.isPlaybackMedia != true
      && (zoom > 1 || baseScaleMode.canOverflowAtBaseScale)
  }

  var isMultiImageViewer: Bool { presentationMode == .viewer && imagesPerPage > 1 }
  var isEditingViewerFrames: Bool { isMultiImageViewer && frameLayout.isEditing }

  var positionDescription: String {
    guard !assets.isEmpty else { return "0 / 0" }
    if presentationMode == .overview { return "\(currentIndex + 1) / \(assets.count)" }
    let end = min(assets.count, pageStartIndex + imagesPerPage)
    if end == pageStartIndex + 1 {
      return "\(pageStartIndex + 1) / \(assets.count)"
    }
    return "\(pageStartIndex + 1)–\(end) / \(assets.count)"
  }

  var activeFolderName: String {
    if let archive = currentAsset?.archiveOrigin?.archiveURL { return archive.lastPathComponent }
    let folder = currentFolderURL ?? currentAsset?.url.deletingLastPathComponent()
    return folder?.lastPathComponent ?? L10n.text("알맹Re")
  }

  var canOpenFolderFromTree: Bool {
    !isVideoFullScreenPresented && batchSheet == nil && !isBatchBusy && !isSavingMetadata && !isExporting
      && wallpaperRequest == nil && !isSettingWallpaper && motionMediaAsset == nil
      && !folderComparison.isEditingNames
      && (showsHome || presentationMode != .folderComparison || !folderComparison.pane(folderComparison.activeSide).isLocked)
  }

  func openFolderFromTree(_ folder: URL) {
    guard !deferForUnsavedEdits({ [weak self] in self?.openFolderFromTree(folder) }) else { return }
    guard canOpenFolderFromTree else { return }
    leaveHomeForNewFile()
    if presentationMode == .folderComparison {
      invalidateSessionRestore()
      folderComparison.open(urls: [folder], for: folderComparison.activeSide)
    } else {
      load(folder: folder, fromTree: true)
    }
  }

  var canManageFolders: Bool {
    !isLoading && !isFiltering && !isRestoringSession && !isVideoFullScreenPresented
      && batchSheet == nil && !isBatchBusy && !isSavingMetadata && !isExporting
      && wallpaperRequest == nil && !isSettingWallpaper && motionMediaAsset == nil
      && !showsAIUpscaling && !showsPhotoMarkEditor && !folderComparison.isEditingNames
      && folderComparison.editingPhotoMarkSide == nil
  }

  func folderOperationSource(_ url: URL) -> FolderOperationSource? {
    guard canManageFolders else { return nil }
    do { return try FolderOperationSource(url) }
    catch {
      show(error: error, title: FileOperationsL10n.text("folder.error.title"))
      return nil
    }
  }

  func stageFolder(_ url: URL, moving: Bool) {
    guard let source = folderOperationSource(url) else { return }
    folderTransfer = FolderTransfer(source: source, movesOriginal: moving)
  }

  func pasteFolder(into folder: URL) async {
    guard let transfer = folderTransfer, transfer.canPaste(into: folder) else { return }
    await performFolderOperation(source: transfer.source, in: folder,
      removesSource: transfer.movesOriginal) {
      try transfer.paste(into: folder)
    }
  }

  func trashFolder(_ source: FolderOperationSource) async {
    guard canManageFolders else { return }
    if hasUnsavedImageEdits {
      let change = FolderLocationChange(source: source.url, destination: nil)
      if imageEditHistory.dirtyURLs.contains(where: change.affects),
        deferForUnsavedEdits({ [weak self] in Task { await self?.trashFolder(source) } }) { return }
    }
    await performFolderOperation(source: source, in: nil, removesSource: true) {
      try source.verify()
      _ = try BatchFileOperator.moveToTrash(source.url)
      return nil
    }
  }

  private func performFolderOperation(source: FolderOperationSource, in folder: URL?,
    removesSource: Bool, operation: @escaping @Sendable () throws -> URL?
  ) async {
    guard canManageFolders else { return }
    isManagingFolders = true
    defer { isManagingFolders = false }
    pauseSlideshow()
    let scopes = folderTree.accessGrants + libraryAccess
      + [ImageLibraryAccess([source.url] + [folder].compactMap { $0 })]
    do {
      let destination = try await Task.detached(priority: .userInitiated) {
        try withExtendedLifetime(scopes, operation)
      }.value
      let change = removesSource ? FolderLocationChange(source: source.url, destination: destination) : nil
      if let change {
        if let transfer = folderTransfer, change.affects(transfer.source.url) { folderTransfer = nil }
        reconcileFolderChange(change)
      }
      let parents = [removesSource ? source.url.deletingLastPathComponent() : nil, folder].compactMap { $0 }
      await folderTree.refreshAfterFolderOperation(parents: parents, change: change)
    } catch {
      show(error: error, title: FileOperationsL10n.text("folder.error.title"))
      if let folder { await folderTree.refreshAfterFolderOperation(parents: [folder], change: nil) }
    }
  }

  private func reconcileFolderChange(_ change: FolderLocationChange) {
    let parent = change.source.deletingLastPathComponent()
    sessionPersistence.reconcileFolderChange(change)
    var keptFavorites: [FavoriteFolder] = []
    for var favorite in favoriteFolders {
      if change.affects(favorite.location.url) {
        favoriteAccess[favorite.id] = nil
        guard let location = change.updatedLocation(favorite.location) else { continue }
        favorite.location = location
      }
      keptFavorites.append(favorite)
    }
    if keptFavorites != favoriteFolders {
      favoriteFolders = keptFavorites
      sessionPersistence.saveFavorites(keptFavorites)
    }
    if recentPhotos.reconcileFolderChange(change) {
      recentActivityGeneration = UUID()
      pruneRecentPreviewTasks()
    }
    folderComparison.first.reconcileFolderChange(change)
    folderComparison.second.reconcileFolderChange(change)
    guard sourceLocations.contains(where: { change.affects($0.url) }) else {
      scheduleSessionSave()
      return
    }
    let sources = sourceLocations.compactMap { change.updatedURL($0.url) }
    let focus = currentAsset.flatMap { change.updatedURL($0.url) }
    let historyMapping = Dictionary(uniqueKeysWithValues: imageEditHistory.entries.keys.compactMap { url -> (URL, URL)? in
      guard change.affects(url), let updated = change.updatedURL(url) else { return nil }
      return (url, updated)
    })
    let removedHistory = imageEditHistory.entries.keys.filter { change.affects($0) && change.updatedURL($0) == nil }
    imageEditHistory.remap(historyMapping)
    for url in removedHistory { imageEditHistory.remove(url) }
    for url in Array(adjustments.keys) where change.affects(url) {
      let adjustment = adjustments.removeValue(forKey: url)
      if let updated = change.updatedURL(url) { adjustments[updated] = adjustment }
    }
    let mode = presentationMode
    discardSelectionViewingForNewSource()
    sourceLocations = []
    currentFolderURL = nil
    libraryAccess = []
    allAssets = []
    mapAssets = []
    viewerPresentedAssets.removeAll()
    applyLoadedAssets([], focusing: nil, mode: mode)
    load(urls: sources.isEmpty ? [parent] : sources, fromTree: true,
      preservingMode: mode, focusedURL: focus, keepsQuery: change.destination != nil)
  }

  var canEditCurrentEmbeddedMetadata: Bool {
    currentAsset?.isPlaybackMedia != true && currentAsset?.isReadOnly != true && ImageMetadataWriter.supportsEmbeddedMetadata(
      typeIdentifier: currentMetadata?.typeIdentifier
    )
  }

  func chooseItems() {
    guard canOpenFolderFromTree else { return }
    if !showsHome && presentationMode == .folderComparison {
      invalidateSessionRestore()
      folderComparison.chooseItems(for: folderComparison.activeSide)
      return
    }
    pauseSlideshow()
    let panel = ImageOpenPanel.make(includesVideos: true)
    if panel.runModal() == .OK { open(urls: panel.urls) }
  }

  // Keep old call sites and saved shortcut actions compatible with the unified opener.
  func chooseFolder() { chooseItems() }
  func chooseFiles() { chooseItems() }

  func open(urls: [URL]) {
    guard !deferForUnsavedEdits({ [weak self] in self?.open(urls: urls) }) else { return }
    guard !urls.isEmpty, canOpenFolderFromTree else { return }
    leaveHomeForNewFile()
    if presentationMode == .folderComparison {
      invalidateSessionRestore()
      folderComparison.open(urls: urls, for: folderComparison.activeSide)
      return
    }
    if urls.contains(where: MediaFormatRegistry.isPlaybackMedia) { showsVideos = true }
    load(urls: urls)
  }

  /// Finder and window drops request a new, simple viewer, independently of
  /// the previous workspace. An explicit comparison-pane opener still uses open.
  @discardableResult
  func openExternally(urls: [URL]) -> Bool {
    if deferForUnsavedEdits({ [weak self] in _ = self?.openExternally(urls: urls) }) { return true }
    guard !urls.isEmpty, urls.allSatisfy(\.isFileURL),
      !isVideoFullScreenPresented, batchSheet == nil, !isBatchBusy,
      !isSavingMetadata, !isExporting, wallpaperRequest == nil, !isSettingWallpaper,
      motionMediaAsset == nil, !folderComparison.isEditingNames else { return false }
    invalidateSessionRestore()
    pauseSlideshow()
    presentationMode = .viewer
    showsHome = false
    resetLibraryQuery(rememberForFolder: false)
    isPhotoMarking = false
    showsPhotoMarkEditor = false
    showsPhotoMarkTrackingReport = false
    showsAIUpscaling = false
    inspectorPanel = nil
    overviewSelectionSession = nil
    alert = nil
    videoGridPlayback.reset()
    setComparisonLayout(.off)
    setImagesPerPage(1)
    setFitToWindow()
    isFocusMode = true
    // A folder drop requests its images and videos even if an earlier collection
    // hid videos. Resolve directory identity instead of relying on a trailing slash.
    if urls.contains(where: { url in
      MediaFormatRegistry.isPlaybackMedia(url)
        || (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }) { showsVideos = true }
    load(urls: urls)
    return true
  }

  func select(asset: ImageAsset, switchToViewer: Bool = false) {
    guard let index = assets.firstIndex(of: asset) else { return }
    if index != currentIndex, deferForUnsavedEdits({ [weak self] in
      self?.select(asset: asset, switchToViewer: switchToViewer)
    }) { return }
    select(index: index)
    if switchToViewer { presentationMode = .viewer }
  }

  func select(index: Int) {
    guard motionMediaAsset == nil, assets.indices.contains(index), batchSheet == nil, !isBatchBusy else { return }
    let targetURL = assets[index].url
    if index != currentIndex, deferForUnsavedEdits({ [weak self] in
      guard let self, let updated = self.assets.firstIndex(where: { $0.url == targetURL }) else { return }
      self.select(index: updated)
    }) { return }
    selectedURLs = [assets[index].url]
    selectionAnchor = index
    focus(index: index)
  }

  private func focus(index: Int) {
    if index != currentIndex {
      viewerPrefetchDirection = index > currentIndex ? .forward : .backward
    }
    rememberQueryFocus(assets[index])
    let visibleRange = pageStartIndex..<min(assets.count, pageStartIndex + imagesPerPage)
    if !visibleRange.contains(index) {
      pageStartIndex = index
    }
    currentIndex = index
    resetViewport()
    refreshMetadata()
    prefetchAroundCurrentPosition()
    restartSlideshowCountdown()
  }

  func navigatePage(_ direction: Int) {
    guard motionMediaAsset == nil, !folderComparison.isEditingNames else { return }
    if presentationMode == .folderComparison {
      folderComparison.navigateSelection(direction)
      return
    }
    if presentationMode == .overview {
      navigateOverview(by: direction == 0 ? 0 : direction > 0 ? 1 : -1)
      return
    }
    guard !assets.isEmpty, direction != 0, batchSheet == nil, !isBatchBusy else { return }
    let step = max(1, imagesPerPage) * (direction > 0 ? 1 : -1)
    var target = pageStartIndex + step
    let lastFullPageStart = max(0, assets.count - imagesPerPage)

    if wrapsNavigation {
      if target >= assets.count {
        target = 0
      } else if target < 0 {
        target = lastFullPageStart
      }
    } else {
      target = min(max(0, target), lastFullPageStart)
    }
    if target != currentIndex, deferForUnsavedEdits({ [weak self] in self?.navigatePage(direction) }) { return }
    if target != pageStartIndex || target != currentIndex {
      viewerPrefetchDirection = direction > 0 ? .forward : .backward
    }
    pageStartIndex = target
    currentIndex = target
    rememberQueryFocus(assets[target])
    selectedURLs = [assets[target].url]
    selectionAnchor = target
    resetViewport()
    refreshMetadata()
    prefetchAroundCurrentPosition()
    restartSlideshowCountdown()
  }

  /// The grid uses its focused tile, independently of the viewer's page size.
  func navigateOverview(by offset: Int, wraps: Bool? = nil) {
    guard presentationMode == .overview, !assets.isEmpty, offset != 0,
      !isLoading, !isFiltering, !isExporting, !isSavingMetadata,
      motionMediaAsset == nil, batchSheet == nil, !isBatchBusy,
      overviewSelectionSession == nil else { return }
    let target = OverviewGridNavigation.target(from: currentIndex, offset: offset,
      count: assets.count, wraps: wraps ?? wrapsNavigation)
    if target != currentIndex { select(index: target) }
  }

  func setImagesPerPage(_ count: Int) {
    if count != 1 { pauseSlideshow() }
    let normalized = min(10, max(1, count))
    if imagesPerPage != normalized { imagesPerPage = normalized }
    let visibleRange = pageStartIndex..<min(assets.count, pageStartIndex + imagesPerPage)
    if !visibleRange.contains(currentIndex) {
      pageStartIndex = currentIndex
    }
    resetViewport()
    prefetchAroundCurrentPosition()
  }

  func zoomIn() {
    if presentationMode == .map { photoMapPreview.zoomIn(); return }
    if presentationMode == .folderComparison { folderComparison.updateZoom(1.25); return }
    zoom = min(16, zoom * 1.25)
  }

  func zoomOut() {
    if presentationMode == .map { photoMapPreview.zoomOut(); return }
    if presentationMode == .folderComparison { folderComparison.updateZoom(1 / 1.25); return }
    zoom = max(0.1, zoom / 1.25)
    if zoom <= 1, !baseScaleMode.canOverflowAtBaseScale { panOffset = .zero }
  }

  func setFitToWindow() {
    setScaleMode(.fit)
  }

  @discardableResult
  func fitViewerImageWithSmartMagnify() -> Bool {
    guard !showsHome, !isVideoFullScreenPresented, presentationMode == .viewer,
      !isEditingViewerFrames, let asset = currentAsset,
      canStartBatchOperation(urls: [asset.url]) else { return false }
    let displayedAssets = isFocusMode ? [asset] : visibleAssets
    guard displayedAssets.contains(where: { !$0.isPlaybackMedia }),
      baseScaleMode != .fit || zoom != 1 || panOffset != .zero else { return false }
    pauseSlideshow()
    setFitToWindow()
    return true
  }

  func setActualPixels() {
    setScaleMode(.actualPixels)
  }

  func setScaleMode(_ mode: BaseScaleMode) {
    if presentationMode == .map { photoMapPreview.setScaleMode(mode); return }
    if presentationMode == .folderComparison { folderComparison.setScale(mode); return }
    baseScaleMode = isMultiImageViewer ? .fit : mode
    resetViewport()
  }

  /// Bring the image back to the center without discarding its chosen scale.
  func centerImage() {
    if presentationMode == .map { photoMapPreview.centerImage(); return }
    if presentationMode == .folderComparison { folderComparison.centerImage(); return }
    panOffset = .zero
  }

  private func normalizeMultiImageScale() {
    guard isMultiImageViewer, baseScaleMode != .fit else { return }
    baseScaleMode = .fit
    resetViewport()
  }

  func updateZoom(with magnification: CGFloat) {
    if presentationMode == .map {
      photoMapPreview.setZoom(photoMapPreview.zoom * magnification)
      return
    }
    zoom = min(16, max(0.1, zoom * magnification))
    if zoom <= 1, !baseScaleMode.canOverflowAtBaseScale { panOffset = .zero }
  }

  func updatePan(by translation: CGSize) {
    guard canPan else { return }
    panOffset = CGSize(width: panOffset.width + translation.width,
      height: panOffset.height + translation.height)
  }

  func updateViewerPanGeometry(_ geometry: ImagePanGeometry, for asset: ImageAsset) {
    guard asset.id == currentAsset?.id else { return }
    viewerPan.focus(on: asset.id)
    viewerPan.setGeometry(geometry, for: asset.id)
  }

  /// AppKit에서 받은 보조 버튼/트랙패드 입력이 현재 설정과 일치할 때만 팬합니다.
  @discardableResult
  func handlePanInput(_ input: PanInputKind, delta: CGSize) -> Bool {
    guard presentationMode == .viewer, canPan, panInteractionMode.accepts(input) else {
      return false
    }
    updatePan(by: delta)
    return true
  }

  func updateAdjustments(_ change: (inout ImageAdjustments) -> Void) {
    guard !isExporting, !editingDialogPresented, let currentAsset, !currentAsset.isPlaybackMedia else { return }
    pauseSlideshow()
    var value = currentAdjustments
    change(&value)
    guard value != currentAdjustments else { return }
    imageEditHistory.record(currentAsset, before: currentAdjustments, after: value)
    adjustments[currentAsset.url] = value
    recordAdjustmentActivity(currentAsset)
    objectWillChange.send()
  }

  /// A sheet applies to its captured file only; navigation or replacement cannot
  /// accidentally transfer that draft crop to a different image.
  func applyCrop(_ crop: NormalizedCrop?, to asset: ImageAsset,
    relativeTo reference: ImageAdjustments? = nil)
  {
    guard !isExporting, !editingDialogPresented, !asset.isPlaybackMedia, assets.contains(asset) else { return }
    pauseSlideshow()
    var value = adjustments(for: asset)
    var adjustedCrop = crop?.normalized
    if let reference {
      // Convert the captured sheet's selection back through its reflections,
      // then into the current orientation without changing the selected subject.
      if reference.isFlippedHorizontally { adjustedCrop = adjustedCrop?.flippedHorizontally() }
      if reference.isFlippedVertically { adjustedCrop = adjustedCrop?.flippedVertically() }
      let delta = (value.normalizedQuarterTurns - reference.normalizedQuarterTurns + 4) % 4
      for _ in 0..<delta { adjustedCrop = adjustedCrop?.rotatedClockwise() }
      if value.isFlippedHorizontally { adjustedCrop = adjustedCrop?.flippedHorizontally() }
      if value.isFlippedVertically { adjustedCrop = adjustedCrop?.flippedVertically() }
    }
    value.crop = adjustedCrop
    guard value != adjustments(for: asset) else { return }
    imageEditHistory.record(asset, before: adjustments(for: asset), after: value)
    adjustments[asset.url] = value
    makeRecentWorkRecorder()([asset])
    objectWillChange.send()
  }

  func adjustments(for asset: ImageAsset) -> ImageAdjustments {
    adjustments[asset.url, default: .identity]
  }

  var canUndoImageEdit: Bool {
    !isExporting && unsavedImageEdits == nil && editedImageSave == nil
      && currentAsset.map { !(imageEditHistory.entries[$0.url]?.undo.isEmpty ?? true) } == true
  }

  var canRedoImageEdit: Bool {
    !isExporting && unsavedImageEdits == nil && editedImageSave == nil
      && currentAsset.map { !(imageEditHistory.entries[$0.url]?.redo.isEmpty ?? true) } == true
  }

  func setAdjustmentGesture(_ active: Bool) {
    if active { imageEditHistory.beginGesture(currentAsset?.url) }
    else { imageEditHistory.endGesture() }
  }

  func undoImageEdit() {
    guard canUndoImageEdit, let asset = currentAsset,
      let value = imageEditHistory.undo(asset, current: currentAdjustments) else { return }
    pauseSlideshow()
    adjustments[asset.url] = value
    recordAdjustmentActivity(asset)
    objectWillChange.send()
  }

  func redoImageEdit() {
    guard canRedoImageEdit, let asset = currentAsset,
      let value = imageEditHistory.redo(asset, current: currentAdjustments) else { return }
    pauseSlideshow()
    adjustments[asset.url] = value
    recordAdjustmentActivity(asset)
    objectWillChange.send()
  }

  var hasUnsavedImageEdits: Bool { !imageEditHistory.dirtyURLs.isEmpty }
  var editingDialogPresented: Bool { unsavedImageEdits != nil || editedImageSave != nil }
  var hasPendingEditedTransition: Bool { pendingEditedTransition != nil }

  /// Returns true only if the caller must defer its transition. No image work is
  /// performed here; without edits this is an empty dictionary check.
  @discardableResult
  func deferForUnsavedEdits(_ action: @escaping () -> Void, onCancel: (() -> Void)? = nil) -> Bool {
    guard !approvedEditedTransition else { return false }
    if pendingEditedTransition != nil || editedImageSave != nil || isExporting { return true }
    guard let first = imageEditHistory.firstDirtyAsset else { return false }
    pauseSlideshow()
    imageEditHistory.endGesture()
    pendingEditedTransition = action
    cancelEditedTransition = onCancel
    unsavedImageEdits = UnsavedImageEdits(asset: first)
    return true
  }

  func resolveUnsavedImageEdits(_ decision: UnsavedEditDecision) {
    guard let pending = unsavedImageEdits else { return }
    switch decision {
    case .cancel: dismissEditingDialog()
    case .discard:
      adjustments[pending.asset.url] = imageEditHistory.discard(pending.asset)
      unsavedImageEdits = nil
      objectWillChange.send()
      advanceEditedTransition()
    case .save:
      editedImageSave = EditedImageSaveRequest(asset: pending.asset, adjustments: adjustments(for: pending.asset))
      unsavedImageEdits = nil
    }
  }

  func dismissEditingDialog() {
    let cancelled = cancelEditedTransition
    unsavedImageEdits = nil
    editedImageSave = nil
    pendingEditedTransition = nil
    cancelEditedTransition = nil
    cancelled?()
  }

  private func advanceEditedTransition() {
    guard pendingEditedTransition != nil else { return }
    if let next = imageEditHistory.firstDirtyAsset {
      unsavedImageEdits = UnsavedImageEdits(asset: next)
      return
    }
    let action = pendingEditedTransition
    pendingEditedTransition = nil
    cancelEditedTransition = nil
    approvedEditedTransition = true
    defer { approvedEditedTransition = false }
    action?()
  }

  func rotateClockwise() {
    updateAdjustments { $0.rotateClockwise() }
  }

  func rotateCounterclockwise() {
    updateAdjustments { $0.rotateCounterclockwise() }
  }

  func flipHorizontally() {
    updateAdjustments { $0.flipHorizontally() }
  }

  func flipVertically() {
    updateAdjustments { $0.flipVertically() }
  }

  func resetAdjustments() {
    guard !isExporting, !editingDialogPresented, let currentAsset, !currentAsset.isPlaybackMedia, !currentAdjustments.isIdentity else { return }
    imageEditHistory.record(currentAsset, before: currentAdjustments, after: .identity)
    adjustments[currentAsset.url] = .identity
    makeRecentWorkRecorder()([currentAsset])
    objectWillChange.send()
  }

  func toggleOverview() {
    guard !folderComparison.isEditingNames else { return }
    presentationMode = presentationMode == .viewer ? .overview : .viewer
  }

  /// 단일/다중 이미지 뷰어에서 폴더의 몽땅보기 화면으로 명시적으로 돌아갑니다.
  func returnToOverview() {
    presentationMode = .overview
  }

  var canShowViewerInformationWithSwipe: Bool {
    guard !showsHome, !isFocusMode, !isVideoFullScreenPresented,
      presentationMode == .viewer, imagesPerPage == 1, let asset = currentAsset else { return false }
    return canStartBatchOperation(urls: [asset.url])
  }

  func showViewerInformationWithSwipe() {
    guard canShowViewerInformationWithSwipe, inspectorPanel != .information else { return }
    toggleInspector(.information)
  }

  @discardableResult
  func hideViewerInformationWithSwipe() -> Bool {
    guard canShowViewerInformationWithSwipe, inspectorPanel == .information else { return false }
    toggleInspector(.information)
    return true
  }

  func toggleInspector(_ panel: InspectorPanel) {
    pauseSlideshow()
    if panel == .editing, inspectorPanel != .editing, presentationMode == .overview,
      currentAsset != nil
    {
      presentationMode = .viewer
    }
    inspectorPanel = inspectorPanel == panel ? nil : panel
  }

  func openMap(_ service: MapService) {
    guard let location = currentMetadata?.location,
      let url = location.mapURL(for: service)
    else {
      return
    }

    if !NSWorkspace.shared.open(url) {
      alert = ViewerAlert(
        title: L10n.text("지도를 열 수 없음"),
        message: L10n.format(
          "%@를 여는 데 실패했습니다. 기본 브라우저 설정을 확인해 주세요.",
          service.title
        )
      )
    }
  }

  /// i 패널의 편집값을 원본 파일에 기록하고 목록·캐시·메타데이터를 한 번에 갱신합니다.
  func saveMetadataEdits(
    _ draft: ImageMetadataEditDraft,
    replacing originalDraft: ImageMetadataEditDraft
  ) async throws {
    guard let asset = currentAsset, !asset.isPlaybackMedia else {
      throw ImageMetadataWriterError.noCurrentImage
    }

    guard !asset.isReadOnly else { throw LibraryAccessError.readOnlyArchive }
    let recordWork = makeRecentWorkRecorder()
    let sourceURL = asset.url
    let update = try draft.validated(for: sourceURL)
    let original = try originalDraft.validated(for: sourceURL)
    isSavingMetadata = true
    defer { isSavingMetadata = false }
    await photoMarks.waitUntilReady()
    guard photoMarks.isReady else {
      throw PhotoMarkPersistenceError(message: photoMarks.errorMessage ?? PhotoMarkL10n.text("storage.error"))
    }

    let destinationURL = try await metadataWriter.apply(
      update,
      replacing: original,
      to: sourceURL
    )

    imageEditHistory.remap([sourceURL: destinationURL])
    if sourceURL != destinationURL,
      let existingAdjustments = adjustments.removeValue(forKey: sourceURL)
    {
      adjustments[destinationURL] = existingAdjustments
    }

    // 같은 URL의 소스·렌더·Quick Look 결과가 남지 않도록 저장 직후 모두 비웁니다.
    await pipeline.purgeCaches()
    await thumbnailPipeline.purgeCache()

    let refreshedAssets = try await library.scan(
      folder: destinationURL.deletingLastPathComponent(), includesVideos: true
    )
    guard let savedAsset = refreshedAssets.first(where: {
      $0.url.standardizedFileURL == destinationURL.standardizedFileURL
    }) else {
      throw ImageMetadataWriterError.sourceUnavailable(destinationURL)
    }

    // A metadata editor may replace the file atomically. The user explicitly
    // edited this photo, so carry its marks to the fresh identity before filtering.
    photoMarks.remapAssets([asset.photoMarkID: savedAsset.photoMarkID])
    remapSelectionViewing([sourceURL: destinationURL])

    let queried = try await queryAssets(refreshedAssets, options: libraryQuery)
    allAssets = queried.all
    mapAssets = queried.map
    assets = selectionViewingAssets(from: queried.visible)
    sourceLocations = sourceLocations.map { location in
      location.url.standardizedFileURL == sourceURL.standardizedFileURL
        ? SessionLocation(url: destinationURL) : location
    }
    let visibleIndex = assets.firstIndex { $0.url.standardizedFileURL == destinationURL.standardizedFileURL } ?? 0
    pageStartIndex = visibleIndex
    currentIndex = visibleIndex
    rememberQueryFocus(currentAsset)
    selectedURLs = [destinationURL]
    selectionAnchor = assets.isEmpty ? nil : visibleIndex
    refreshMetadata()
    prefetchAroundCurrentPosition()
    if asset.sessionID != savedAsset.sessionID { discardRecentPhoto(asset.sessionID) }
    recordWork([savedAsset])
    showStatus(L10n.format("%@ 정보 저장 완료", destinationURL.lastPathComponent))
  }

  /// Shared keyboard routing keeps explicit shortcuts ahead of convenience gestures.
  func handleViewerKeyDown(_ event: NSEvent, shortcuts: ShortcutStore) -> Bool {
    guard !showsHome, !isVideoFullScreenPresented, editedImageSave == nil, motionMediaAsset == nil, batchSheet == nil, !isBatchBusy, wallpaperRequest == nil,
      !isSettingWallpaper, !showsAIUpscaling, !showsPhotoMarkEditor,
      !showsPhotoMarkTrackingReport,
      !folderComparison.isEditingNames, folderComparison.editingPhotoMarkSide == nil,
      alert == nil else { return false }
    if isEditingViewerFrames {
      if event.keyCode == 53 { return handleEscapeKey() }
      return false
    }
    if handlePhotoMarkKeyDown(event) { return true }
    let deleteModifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
    if (event.keyCode == 51 || event.keyCode == 117),
      deleteModifiers.isEmpty || deleteModifiers == .command,
      presentationMode == .viewer || presentationMode == .overview {
      // Holding Delete must not open another operation after closing its sheet.
      guard !event.isARepeat else { return true }
      // Plain Delete follows the item being viewed in single view. Grid views
      // use only explicit selections; Command-Delete keeps its existing scope.
      if deleteModifiers.isEmpty, presentationMode == .viewer, imagesPerPage == 1 {
        if let currentAsset { presentFileOperation(.trash, urls: [currentAsset.url]) }
      } else {
        presentFileOperation(.trash)
      }
      return true
    }
    if presentationMode == .viewer, imagesPerPage > 1,
      let direction = shortcuts.viewerSelectionDirection(matching: event) {
      return navigateViewerSelection(direction)
    }
    let selectionKey = event.charactersIgnoringModifiers?.lowercased()
    // Ignore Caps Lock/Fn state and fall back to the physical key for Korean
    // input, while retaining the typed key on alternate Latin layouts.
    let hasASCIIKey = selectionKey?.count == 1 && selectionKey?.unicodeScalars.first?.isASCII == true
    let isSelectAllKey = selectionKey == "a" || (event.keyCode == 0 && !hasASCIIKey)
    if presentationMode != .folderComparison,
      event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
      isSelectAllKey {
      selectAllAssets()
      return true
    }
    if event.keyCode == 53 { return handleEscapeKey() }
    if let action = shortcuts.action(matching: event) {
      perform(action)
      return true
    }
    if handleOverviewSelectionKeyDown(event) { return true }
    if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
      event.keyCode == 125 || event.keyCode == 126,
      navigateGridRow(event.keyCode == 126 ? -1 : 1) {
      return true
    }
    return event.keyCode == 49 && canPan && panInteractionMode == .spacePrimaryDrag
      && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
  }

  /// Sheets and a dedicated full-screen player suspend every underlying preview.
  var allowsVideoPlayback: Bool {
    !showsHome && quickPreviewController == nil && !isVideoFullScreenPresented && !isLoading && !isFiltering
      && motionMediaAsset == nil && batchSheet == nil && !isBatchBusy
      && wallpaperRequest == nil && !isSettingWallpaper && !isExporting && !isSavingMetadata
      && !showsAIUpscaling && !showsPhotoMarkEditor && !showsPhotoMarkTrackingReport
      && alert == nil
  }

  var canToggleViewerMediaPlayback: Bool {
    presentationMode == .viewer && imagesPerPage == 1 && !isEditingViewerFrames
      && allowsVideoPlayback && currentAsset?.isPlaybackMedia == true
  }

  var canOpenOverviewFile: Bool {
    presentationMode == .overview && currentAsset != nil && overviewSelectionSession == nil
      && allowsVideoPlayback
  }

  var canHandleViewerSpaceTap: Bool {
    if quickPreviewController != nil { return true }
    if spaceQuickPreviewEnabled { return canOpenQuickPreview }
    return canOpenOverviewFile || canToggleViewerMediaPlayback || canToggleImageFocus
  }

  var canOpenQuickPreview: Bool {
    !showsHome && (presentationMode == .viewer || presentationMode == .overview)
      && currentAsset != nil && !isEditingViewerFrames && !isRestoringSession
      && !isVideoFullScreenPresented && !isLoading && !isFiltering
      && motionMediaAsset == nil && batchSheet == nil && !isBatchBusy
      && wallpaperRequest == nil && !isSettingWallpaper && !isExporting && !isSavingMetadata
      && !showsAIUpscaling && !showsPhotoMarkEditor && !showsPhotoMarkTrackingReport
      && overviewSelectionSession == nil && alert == nil
  }

  func openQuickPreview(presentWindow: Bool = true) {
    guard spaceQuickPreviewEnabled, canOpenQuickPreview, quickPreviewController == nil else { return }
    pauseSlideshow()
    overviewMediaPreview.stop()
    videoGridPlayback.pauseAll()
    let session = QuickPreviewSession(assets: assets, index: currentIndex,
      columns: presentationMode == .overview ? overviewColumnCount : (imagesPerPage > 1 ? viewerColumnCount : 1),
      rightToLeft: presentationMode == .overview && overviewIsRightToLeft,
      wraps: wrapsNavigation,
      viewerLayout: presentationMode == .viewer && imagesPerPage > 1
        ? frameLayout.configuration(for: min(imagesPerPage, assets.count - pageStartIndex)) : nil,
      sourcePageStart: pageStartIndex, viewport: viewerViewportSize)
    let controller = QuickPreviewController(session: session, store: self)
    quickPreviewController = controller
    if presentWindow { controller.present() }
  }

  func followOverviewQuickPreview(_ controller: QuickPreviewController, index: Int, revision: UUID) {
    // A floating preview can browse independently. Keep the editor on its
    // draft instead of putting a save sheet behind the floating panel.
    guard quickPreviewController === controller, presentationMode == .overview,
      !hasUnsavedImageEdits, canOpenQuickPreview, assetOrderRevision == revision, assets.indices.contains(index),
      index != currentIndex, assets[index].id == controller.session.assets[index].id else { return }
    // Keep an explicit batch selection while the focused thumbnail moves.
    if selectedURLs.count == 1 { select(index: index) }
    else { focus(index: index) }
  }

  func quickPreviewDidClose(_ controller: QuickPreviewController, overviewRevision: UUID?) {
    guard quickPreviewController === controller else { return }
    if presentationMode == .overview, canOpenQuickPreview, overviewRevision == assetOrderRevision {
      pendingOverviewScrollRestore = nil
      overviewPreviewRevealRevision &+= 1
    }
    quickPreviewController = nil
    let count = visibleAssets.count
    let raw = count == 1 && currentAsset.map {
      adjustments(for: $0).isIdentity && ImageFormatRegistry.cameraRAWExtensions.contains($0.fileExtension)
    } == true
    Task { [pipeline] in await pipeline.setViewerVisibleItemCount(count, prefersUneditedRAWFrames: raw) }
  }

  /// Opening from the overview keeps the complete sorted/filtered collection.
  /// No collection replacement, directory reread or eager media decode is needed.
  func openOverviewFile(url: URL? = nil, inFocusMode: Bool = false) {
    guard canOpenOverviewFile else { return }
    if let url, url != currentAsset?.url,
      deferForUnsavedEdits({ [weak self] in self?.openOverviewFile(url: url, inFocusMode: inFocusMode) }) { return }
    if let url, !selectOverviewCard(url: url, modifiers: []) { return }
    pauseSlideshow()
    setComparisonLayout(.off)
    setImagesPerPage(1)
    pageStartIndex = currentIndex
    resetViewport()
    presentationMode = .viewer
    isFocusMode = inFocusMode
  }

  func handleOverviewDoubleClick(url: URL) {
    openOverviewFile(url: url, inFocusMode: overviewDoubleClickAction == .focus)
  }

  func handleViewerSpaceTap() {
    if let quickPreviewController { quickPreviewController.requestClose(); return }
    if spaceQuickPreviewEnabled { openQuickPreview(); return }
    if presentationMode == .overview {
      openOverviewFile()
    } else if canToggleViewerMediaPlayback, let asset = currentAsset {
      let wasSlideshowPlaying = isSlideshowPlaying
      pauseSlideshow()
      videoGridPlayback.updateVisibleAssets(visibleAssets, singleAutoplay: automaticallyPlaysSingleMedia)
      if wasSlideshowPlaying { videoGridPlayback.pauseAll(); return }
      videoGridPlayback.togglePlayback(asset.id)
    } else { toggleImageFocus() }
  }

  var fullScreenVideoAsset: ImageAsset? { videoFullScreenController?.asset }
  var isFullScreenVideoReadyToMark: Bool {
    videoFullScreenController?.playback.document != nil
      && videoFullScreenController?.playback.player.currentItem?.status == .readyToPlay
  }

  /// A click explicitly starts playback even in manual mode. Prepare the same
  /// single-view policy before SwiftUI mounts the viewer, preserving its intent.
  func openAudioForPlayback(_ asset: ImageAsset) {
    guard allowsVideoPlayback, asset.isAudio, assets.contains(where: { $0.id == asset.id }) else { return }
    if currentAsset?.id != asset.id, deferForUnsavedEdits({ [weak self] in self?.openAudioForPlayback(asset) }) { return }
    pauseSlideshow()
    select(asset: asset)
    setImagesPerPage(1)
    presentationMode = .viewer
    videoGridPlayback.updateVisibleAssets(visibleAssets, singleAutoplay: automaticallyPlaysSingleMedia)
    if !videoGridPlayback.playingIDs.contains(asset.id) { videoGridPlayback.togglePlayback(asset.id) }
  }

  func openVideoFullScreen(_ asset: ImageAsset, at seconds: Double = 0, isMuted: Bool = false) {
    if let preview = quickPreviewController, preview.session.asset?.id == asset.id {
      preview.requestClose(restoreFocus: false)
    }
    guard allowsVideoPlayback, asset.isVideo, containsPlaybackAsset(asset) else { return }
    pauseSlideshow()
    let controller = VideoFullScreenController(asset: asset, seconds: seconds,
      isMuted: isMuted && !mediaSoundSession.isEnabled, store: self) { [weak self] in
      self?.videoFullScreenController = nil
    }
    videoFullScreenController = controller
    controller.present()
  }

  func containsPlaybackAsset(_ asset: ImageAsset) -> Bool {
    let version = PresentedAssetVersion(asset)
    if allAssets.contains(where: { PresentedAssetVersion($0) == version }) { return true }
    guard presentationMode == .folderComparison else { return false }
    return [folderComparison.first.currentAsset, folderComparison.second.currentAsset]
      .contains { $0.map(PresentedAssetVersion.init) == version }
  }

  var canToggleImageFocus: Bool {
    !isEditingViewerFrames && motionMediaAsset == nil && presentationMode == .viewer && currentAsset != nil && !isLoading && !isFiltering
      && batchSheet == nil && !isBatchBusy && !isExporting && !isSavingMetadata
      && wallpaperRequest == nil && !isSettingWallpaper && !showsAIUpscaling
      && !showsPhotoMarkEditor && alert == nil
  }

  func toggleImageFocus(on asset: ImageAsset? = nil) {
    guard canToggleImageFocus else { return }
    if let asset, asset.id != currentAsset?.id {
      guard assets.contains(where: { $0.id == asset.id }) else { return }
      if deferForUnsavedEdits({ [weak self] in self?.toggleImageFocus(on: asset) }) { return }
      select(asset: asset)
    }
    toggleFocusMode()
  }

  func toggleFocusMode() {
    isFocusMode.toggle()
    if isFocusMode {
      presentationMode = .viewer
    }
  }

  /// 집중 모드의 숨겨진 툴바에 의존하지 않고 일반 뷰어로 복귀합니다.
  func exitFocusMode() {
    isFocusMode = false
  }

  // MARK: - 전자 앨범

  var canStartSlideshow: Bool {
    !showsHome && motionMediaAsset == nil && presentationMode != .folderComparison
      && (assets.count > 1 || assets.first?.isPlaybackMedia == true)
      && !isLoading && !isFiltering && !isVideoFullScreenPresented && batchSheet == nil && !isBatchBusy && !isExporting
      && !isSavingMetadata && wallpaperRequest == nil && !isSettingWallpaper && alert == nil
      && !isPhotoMarking && !showsPhotoMarkEditor && !showsPhotoMarkTrackingReport && !showsAIUpscaling
  }

  func toggleSlideshow() {
    if isSlideshowPlaying { pauseSlideshow(); return }
    guard canStartSlideshow else { return }
    videoGridPlayback.pauseAll()
    setComparisonLayout(.off)
    presentationMode = .viewer
    isFocusMode = true
    setImagesPerPage(1)
    pageStartIndex = currentIndex
    setFitToWindow()
    isSlideshowPlaying = true
    updateSlideshowVideoPlayback()
    if managesSlideshowDisplaySleep { slideshowActivity = SlideshowDisplayActivity() }
    restartSlideshowCountdown()
  }

  func pauseSlideshow() {
    // Slider bindings pause on every value; an already paused slideshow needs
    // no extra whole-window @Published invalidations for identical state.
    if isSlideshowPlaying { isSlideshowPlaying = false }
    if slideshowVideoPlaybackID != nil { slideshowVideoPlaybackID = nil }
    invalidateSlideshowCountdown()
    slideshowActivity = nil
  }

  /// 이미지/미리보기 또는 오류 화면이 실제로 준비된 뒤 표시 시간을 셉니다.
  /// 애니메이션 프레임·정밀 재렌더마다 타이머가 다시 시작되지 않게 중복을 무시합니다.
  func slideshowAssetPresented(_ asset: ImageAsset) {
    guard currentAsset == asset, slideshowPresentedAsset != asset else { return }
    slideshowPresentedAsset = asset
    restartSlideshowCountdown()
  }

  /// Videos advance only at their actual end, never when a poster is displayed.
  func slideshowVideoFinished(_ asset: ImageAsset, playbackID: UUID) {
    guard isSlideshowPlaying, currentAsset == asset, asset.isPlaybackMedia,
      slideshowVideoPlaybackID == playbackID else { return }
    slideshowPresentedAsset = asset
    advanceSlideshow()
  }

  func slideshowVideoFailed(_ asset: ImageAsset, playbackID: UUID) {
    guard isSlideshowPlaying, currentAsset == asset,
      slideshowVideoPlaybackID == playbackID else { return }
    pauseSlideshow()
    showStatus(L10n.format("%@ 영상을 재생할 수 없어 전자 앨범을 일시정지했습니다.", asset.filename))
  }

  private func updateSlideshowVideoPlayback() {
    slideshowVideoPlaybackID = isSlideshowPlaying && currentAsset?.isPlaybackMedia == true ? UUID() : nil
  }

  private func invalidateSlideshowCountdown() {
    slideshowGeneration = UUID()
    slideshowTask?.cancel()
    slideshowTask = nil
  }

  private func restartSlideshowCountdown() {
    invalidateSlideshowCountdown()
    guard isSlideshowPlaying, isFocusMode, presentationMode == .viewer,
      let asset = currentAsset, !asset.isPlaybackMedia, slideshowPresentedAsset == asset else { return }
    let generation = slideshowGeneration
    let interval = slideshowInterval
    slideshowTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(interval)) }
      catch { return }
      guard !Task.isCancelled, let self, self.slideshowGeneration == generation else { return }
      self.advanceSlideshow()
    }
  }

  /// 한 번 깨어날 때 한 장만 넘깁니다. 느린 디코딩이나 잠자기 후 몰아서 넘기지 않습니다.
  func advanceSlideshow() {
    guard isSlideshowPlaying, isFocusMode, presentationMode == .viewer,
      canStartSlideshow, slideshowPresentedAsset == currentAsset else {
      pauseSlideshow()
      return
    }
    guard let next = SlideshowSettings.nextIndex(after: currentIndex, count: assets.count,
      repeats: slideshowRepeats) else {
      pauseSlideshow()
      showStatus(L10n.text("전자 앨범 재생 완료"))
      return
    }
    if next == currentIndex {
      // A one-video album repeats without changing its selected index.
      slideshowPresentedAsset = nil
      updateSlideshowVideoPlayback()
    } else {
      select(index: next)
    }
  }

  // MARK: - 바탕화면

  var canSetWallpaper: Bool {
    presentationMode != .folderComparison && currentAsset != nil && currentAsset?.isPlaybackMedia != true && motionMediaAsset == nil && !isLoading && !isBatchBusy && !isExporting && !isSavingMetadata
      && batchSheet == nil && wallpaperRequest == nil && !isSettingWallpaper
  }

  func presentWallpaperSettings() {
    guard canSetWallpaper, let asset = currentAsset else { return }
    let displays = wallpaperService.displays
    guard let screenID = (NSApp.keyWindow?.screen ?? NSScreen.main)
      .flatMap(WorkspaceWallpaperClient.displayID), displays.contains(where: { $0.id == screenID }) else {
      show(error: WallpaperError.displayUnavailable, title: L10n.text("바탕화면을 설정할 수 없음"))
      return
    }
    wallpaperRequest = WallpaperRequest(asset: asset, adjustments: currentAdjustments,
      displays: displays, currentDisplayID: screenID)
  }

  func applyWallpaper(_ request: WallpaperRequest, displayIDs: Set<UInt32>,
    scaling: WallpaperScaling, appliesAdjustments: Bool) async {
    guard !isSettingWallpaper, wallpaperRequest?.id == request.id else { return }
    pauseSlideshow()
    isSettingWallpaper = true
    defer { isSettingWallpaper = false }
    do {
      let result = try await wallpaperService.apply(request: request, displayIDs: displayIDs,
        scaling: scaling, appliesAdjustments: appliesAdjustments)
      wallpaperRequest = nil
      if result.failures.isEmpty {
        showStatus(L10n.format("%d개 화면의 바탕화면 설정 완료", result.appliedCount))
      } else {
        alert = ViewerAlert(title: L10n.text("바탕화면 설정 결과"),
          message: L10n.format("%d개 화면에 적용했습니다.\n%@", result.appliedCount,
            result.failures.joined(separator: "\n")))
      }
    } catch {
      wallpaperRequest = nil
      show(error: error, title: L10n.text("바탕화면을 설정할 수 없음"))
    }
  }

  /// Esc는 확대 비교, 집중 모드, 일반 뷰어 순서로 한 단계씩 이전 보기로 이동합니다.
  @discardableResult
  func handleEscapeKey() -> Bool {
    if isEditingViewerFrames {
      frameLayout.isEditing = false
      return true
    }
    if isPhotoMarking {
      isPhotoMarking = false
      return true
    }
    if presentationMode == .folderComparison {
      presentationMode = comparisonReturnMode
      return true
    }
    if let session = overviewSelectionSession {
      cancelOverviewSelection(session.id)
      return true
    }
    if presentationMode == .viewer, comparisonLayout != .off {
      setComparisonLayout(.off)
      return true
    }
    if isFocusMode {
      exitFocusMode()
      return true
    }
    if presentationMode == .viewer {
      returnToOverview()
      return true
    }
    return false
  }

  func toggleFullScreen() {
    NSApp.keyWindow?.toggleFullScreen(nil)
  }

  func toggleFolderComparison() {
    guard batchSheet == nil, !isBatchBusy, wallpaperRequest == nil, !isSettingWallpaper,
      !folderComparison.isEditingNames else { return }
    if presentationMode == .folderComparison { presentationMode = comparisonReturnMode }
    else { presentationMode = .folderComparison }
  }

  var canCompareCurrentCollectionByMarks: Bool {
    !allAssets.isEmpty && !sourceLocations.isEmpty && !isLoading && !isFiltering
      && !isBatchBusy && batchSheet == nil && !isSavingMetadata && !isExporting
      && photoMarks.isReady && !folderComparison.first.isLocked && !folderComparison.second.isLocked
      && !folderComparison.isEditingNames && folderComparison.editingPhotoMarkSide == nil
  }

  func compareCurrentCollectionByMarks() {
    guard canCompareCurrentCollectionByMarks else { return }
    invalidateSessionRestore()
    guard folderComparison.openCollectionForMarkComparison(assets: allAssets,
      folderURL: currentFolderURL, sources: sourceLocations, access: libraryAccess,
      query: libraryQuery, initialFilter: photoMarkFilter) else { return }
    presentationMode = .folderComparison
  }

  func perform(_ action: ShortcutAction) {
    guard !isVideoFullScreenPresented, editedImageSave == nil else { return }
    guard !showsHome || action == .openFolder else { return }
    guard batchSheet == nil, !isBatchBusy, overviewSelectionSession == nil,
      wallpaperRequest == nil, !isSettingWallpaper, motionMediaAsset == nil,
      !folderComparison.isEditingNames, folderComparison.editingPhotoMarkSide == nil else { return }
    // 비교 화면에서 내보내기/편집 같은 명령이 뒤에 보존된 일반 폴더를 건드리지 않게 합니다.
    if presentationMode == .folderComparison {
      let allowed: Set<ShortcutAction> = [.previousPage, .nextPage, .zoomIn, .zoomOut,
        .fitToWindow, .actualPixels, .openFolder, .toggleOverview, .toggleFolderComparison,
        .previousFirstFolder, .nextFirstFolder, .previousSecondFolder, .nextSecondFolder,
        .toggleAntialiasing, .panPrimaryDrag, .panSpaceDrag, .panSecondaryDrag, .panMiddleDrag, .panTrackpadScroll]
      guard allowed.contains(action) else { return }
    }
    switch action {
    case .previousPage: navigatePage(-1)
    case .nextPage: navigatePage(1)
    case .zoomIn: zoomIn()
    case .zoomOut: zoomOut()
    case .fitToWindow: setFitToWindow()
    case .actualPixels: setActualPixels()
    case .toggleOverview: toggleOverview()
    case .toggleFocus: toggleFocusMode()
    case .fewerImages: setImagesPerPage(imagesPerPage - 1)
    case .moreImages: setImagesPerPage(imagesPerPage + 1)
    case .openFolder: chooseFolder()
    case .exportImage: exportCurrentImage()
    case .toggleSlideshow: toggleSlideshow()
    case .setWallpaper: presentWallpaperSettings()
    case .toggleFolderComparison: toggleFolderComparison()
    case .previousFirstFolder:
      if presentationMode == .folderComparison { folderComparison.navigate(.first, direction: -1) }
    case .nextFirstFolder:
      if presentationMode == .folderComparison { folderComparison.navigate(.first, direction: 1) }
    case .previousSecondFolder:
      if presentationMode == .folderComparison { folderComparison.navigate(.second, direction: -1) }
    case .nextSecondFolder:
      if presentationMode == .folderComparison { folderComparison.navigate(.second, direction: 1) }
    case .panPrimaryDrag: panInteractionMode = .primaryDrag
    case .panSpaceDrag: panInteractionMode = .spacePrimaryDrag
    case .panSecondaryDrag: panInteractionMode = .secondaryDrag
    case .panMiddleDrag: panInteractionMode = .middleDrag
    case .panTrackpadScroll: panInteractionMode = .trackpadScroll
    case .toggleAntialiasing: isAntialiasingEnabled.toggle()
    case .compareSideBySide: setComparisonLayout(.sideBySide)
    case .compareStacked: setComparisonLayout(.stacked)
    case .endMagnificationComparison: setComparisonLayout(.off)
    }
  }

  var canSaveEditedImage: Bool {
    canEditCurrentImageForSave && !editingDialogPresented && !ExportFormat.available.isEmpty
  }

  private var canEditCurrentImageForSave: Bool {
    !showsHome && presentationMode != .folderComparison && currentAsset != nil
      && currentAsset?.isPlaybackMedia == false && !isLoading && !isFiltering
      && motionMediaAsset == nil && batchSheet == nil && !isBatchBusy && !isSavingMetadata
      && !isExporting && quickPreviewController == nil && !isVideoFullScreenPresented
      && wallpaperRequest == nil && !isSettingWallpaper && !showsAIUpscaling
      && !showsPhotoMarkEditor && !showsPhotoMarkTrackingReport && alert == nil
      && overviewSelectionSession == nil && !isEditingViewerFrames
  }

  func presentEditedImageSave() {
    guard canSaveEditedImage, let asset = currentAsset else { return }
    pauseSlideshow()
    editedImageSave = EditedImageSaveRequest(asset: asset, adjustments: adjustments(for: asset))
  }

  func finishEditedImageSave(_ request: EditedImageSaveRequest, overwrite: Bool,
    format: ExportFormat, quality: Double) {
    guard editedImageSave?.id == request.id, !isExporting,
      !overwrite || request.originalFormat == format else { return }
    editedImageSave = nil
    isExporting = true
    Task { @MainActor in
      var completed = false
      defer {
        isExporting = false
        if completed { advanceEditedTransition() }
        else { dismissEditingDialog() }
      }
      let asset = request.asset
      var target = asset.url
      if !overwrite {
        let panel = NSSavePanel()
        panel.title = L10n.text("edited.save.copy")
        panel.canCreateDirectories = true
        panel.directoryURL = asset.url.deletingLastPathComponent()
        panel.nameFieldStringValue = asset.url.deletingPathExtension().lastPathComponent + "-edited." + format.fileExtension
        if let type = UTType(format.typeIdentifier) { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        target = url
      }
      do {
        let recordWork = makeRecentWorkRecorder()
        if !overwrite, imageEditHistory.dirtyURLs.contains(where: {
          $0.standardizedFileURL == target.standardizedFileURL
        }) { throw CocoaError(.fileWriteFileExists) }
        if overwrite || FileManager.default.fileExists(atPath: target.path) {
          await photoMarks.waitUntilReady()
          guard photoMarks.isReady else {
            throw PhotoMarkPersistenceError(message: photoMarks.errorMessage ?? PhotoMarkL10n.text("storage.error"))
          }
        }
        let marks = overwrite ? PhotoMarkExportContext.disabled : try await prepareExportPhotoMarks(for: [asset])
        try await exporter.saveEdited(asset, to: target, format: format, quality: quality,
          adjustments: request.adjustments, replacingOriginal: overwrite, sourceVersion: request.version)
        let item = BatchImageExporter.captureCompletedItem(BatchExportItem(sourceURL: asset.url, destinationURL: target))
        if overwrite { adjustments.removeValue(forKey: asset.url) }
        if let saved = item.destinationAsset {
          if overwrite { photoMarks.remapAssets([asset.photoMarkID: saved.photoMarkID]) }
          if let i = allAssets.firstIndex(where: { $0.url.standardizedFileURL == target.standardizedFileURL }) {
            let old = allAssets[i]
            adjustments.removeValue(forKey: old.url)
            imageEditHistory.remove(old.url)
            if !overwrite { photoMarks.remapAssets([old.photoMarkID: saved.photoMarkID]) }
            allAssets[i] = saved
            if let j = assets.firstIndex(where: { $0.url == old.url }) { assets[j] = saved }
            if let j = mapAssets.firstIndex(where: { $0.url == old.url }) { mapAssets[j] = saved }
            if let j = selectionViewingContext?.overviewAssets.firstIndex(where: { $0.url == old.url }) {
              selectionViewingContext?.overviewAssets[j] = saved
            }
            refreshMetadata()
            applyLibraryQuery(debouncesChanges: false)
          } else if target.deletingLastPathComponent().standardizedFileURL == currentFolderURL?.standardizedFileURL {
            allAssets.append(saved)
            applyLibraryQuery(debouncesChanges: false)
          }
          recordWork([saved])
        }
        try await marks.commit([item])
        imageEditHistory.markSaved(asset, value: request.adjustments, replacedOriginal: overwrite)
        // Saving can insert a copy or reorder the library. Resume actions only
        // after their URL can be resolved in the refreshed list.
        if hasPendingEditedTransition, isFiltering { await queryTask?.value }
        completed = true
        objectWillChange.send()
        showStatus(L10n.format("%@ 저장 완료", target.lastPathComponent))
      } catch { show(error: error, title: L10n.text("내보내기 실패")) }
    }
  }

  func exportCurrentImage() { exportImage(currentAsset) }

  private func exportImage(_ target: ImageAsset?) {
    guard let asset = target, !asset.isPlaybackMedia, motionMediaAsset == nil, batchSheet == nil, !isBatchBusy, !isSavingMetadata,
      !isExporting else { return }
    pauseSlideshow()

    let selectedFormat =
      ExportFormat.available.contains(exportFormat)
      ? exportFormat
      : (ExportFormat.available.first ?? .jpeg)
    let panel = NSSavePanel()
    panel.title = L10n.text("이미지 내보내기")
    panel.prompt = L10n.text("저장")
    panel.canCreateDirectories = true
    panel.nameFieldStringValue =
      asset.url.deletingPathExtension().lastPathComponent
      + "-edited." + selectedFormat.fileExtension
    if let type = UTType(selectedFormat.typeIdentifier) {
      panel.allowedContentTypes = [type]
    }

    guard panel.runModal() == .OK, let destination = panel.url else { return }
    isExporting = true

    Task { [weak self] in
      guard let self else { return }
      do {
        try await exportEditedImage(asset, to: destination, format: selectedFormat,
          quality: exportQuality, adjustments: adjustments(for: asset))
        isExporting = false
        showStatus(L10n.format("%@ 저장 완료", destination.lastPathComponent))
      } catch {
        isExporting = false
        show(error: error, title: L10n.text("내보내기 실패"))
      }
    }
  }

  func exportEditedImage(_ asset: ImageAsset, to destination: URL, format: ExportFormat,
    quality: Double, adjustments: ImageAdjustments) async throws {
    let recordWork = makeRecentWorkRecorder()
    let classifications = try await prepareExportPhotoMarks(for: [asset])
    try await exporter.export(sourceURL: asset.url, destinationURL: destination,
      format: format, quality: quality, adjustments: adjustments)
    try await classifications.commit([BatchExportItem(sourceURL: asset.url, destinationURL: destination)])
    recordWork([asset])
  }

  func refreshImageCacheUsage() async {
    guard !isPurgingImageCaches else { return }
    let requestID = UUID()
    cacheUsageRequestID = requestID
    isRefreshingImageCacheUsage = true
    defer {
      if cacheUsageRequestID == requestID { isRefreshingImageCacheUsage = false }
    }
    async let rendered = pipeline.cacheSnapshot()
    async let thumbnails = thumbnailPipeline.cacheSnapshot()
    async let disk = thumbnailPipeline.diskCacheSnapshot()
    let usage = await ImageCacheUsage(rendered: rendered, thumbnails: thumbnails, disk: disk)
    guard !Task.isCancelled, cacheUsageRequestID == requestID, !isPurgingImageCaches else { return }
    imageCacheUsage = usage
  }

  /// Explicit Settings action clears disk too. Display preference changes only
  /// invalidate RAM, preserving reusable SDR thumbnail files between HDR modes.
  @discardableResult
  func purgeCaches(clearDisk: Bool = true) -> Task<Void, Never>? {
    guard !isPurgingImageCaches else { return nil }
    isPurgingImageCaches = true
    cacheUsageRequestID = UUID()
    isRefreshingImageCacheUsage = false
    if clearDisk { imageCachePurgeFailed = false }
    return Task {
      async let rendered: Void = pipeline.purgeCaches()
      if clearDisk {
        imageCachePurgeFailed = !(await thumbnailPipeline.purgeAllCaches())
      } else {
        await thumbnailPipeline.purgeCache()
      }
      await rendered
      isPurgingImageCaches = false
      await refreshImageCacheUsage()
    }
  }

  // MARK: - Search, sorting and format selection

  var hasLibraryQuery: Bool { libraryQuery != LibraryQuery() || photoMarkFilter.isActive }

  func resetLibraryQuery(rememberForFolder: Bool = true) {
    let wasApplying = isApplyingSession
    if !rememberForFolder { isApplyingSession = true }
    photoMarkFilter = PhotoMarkFilter()
    libraryQuery = LibraryQuery()
    isApplyingSession = wasApplying
  }

  private func restoreFolderPreferences(_ folder: URL?, includesFilters: Bool = true,
    preservingChangesFrom startingQuery: LibraryQuery? = nil, startingMarks: PhotoMarkFilter? = nil) {
    guard let folder else { return }
    let saved = folderViewPreferences.load(folder)
    var query = libraryQuery
    query.sort = saved.query.sort
    query.formats = includesFilters && restoresFolderFormats ? saved.query.formats : []
    query.fileExtensions = includesFilters && restoresFolderFormats ? saved.query.fileExtensions : []
    query.mediaKind = includesFilters && restoresFolderFormats ? saved.query.mediaKind : .all
    query.searchFilters = includesFilters && restoresFolderSearch ? saved.query.searchFilters : LibrarySearchFilters()
    query.geographicSelection = nil
    // Choices made while a slow folder scan was running outrank the saved view.
    if let startingQuery {
      if startingQuery.sort != libraryQuery.sort { query.sort = libraryQuery.sort }
      if startingQuery.formats != libraryQuery.formats || startingQuery.fileExtensions != libraryQuery.fileExtensions
        || startingQuery.mediaKind != libraryQuery.mediaKind {
        query.formats = libraryQuery.formats
        query.fileExtensions = libraryQuery.fileExtensions
        query.mediaKind = libraryQuery.mediaKind
      }
      if startingQuery.searchFilters != libraryQuery.searchFilters { query.searchFilters = libraryQuery.searchFilters }
    }
    let marks = startingMarks.map { $0 != photoMarkFilter } == true ? photoMarkFilter
      : includesFilters && restoresFolderMarks ? saved.marks : PhotoMarkFilter()
    isApplyingSession = true
    libraryQuery = query
    photoMarkFilter = marks
    isApplyingSession = false
  }

  private func cancelQuery() {
    collectionQueryTask?.cancel()
    queryGeneration = UUID()
    queryTask?.cancel()
    queryTask = nil
    isFiltering = false
    locationScanGeneration = UUID()
    isIndexingLocations = false
  }

  /// A changed filter cancels only this child query, preserving the completed
  /// folder scan and its access leases. A new open/restore invalidates the owner.
  private func queryLoadedCollection(_ assets: [ImageAsset],
    options currentOptions: () -> LibraryQuery
  ) async throws -> (options: LibraryQuery, videos: Bool, result: CollectionQueryResult) {
    let generation = collectionQueryGeneration
    var source = assets
    var retryUnavailable = true
    while true {
      try Task.checkCancellation()
      guard collectionQueryGeneration == generation else { throw CancellationError() }
      let options = currentOptions(), videos = showsVideos
      let input = source, retry = retryUnavailable
      let id = UUID()
      let child = Task {
        try await self.queryAssets(input, options: options, retryUnavailable: retry, includesVideos: videos)
      }
      collectionQueryID = id
      collectionQueryTask = child
      defer { if collectionQueryID == id { collectionQueryTask = nil } }
      do {
        let result = try await withTaskCancellationHandler {
          try await child.value
        } onCancel: { child.cancel() }
        try Task.checkCancellation()
        guard collectionQueryGeneration == generation else { throw CancellationError() }
        if options == currentOptions(), videos == showsVideos { return (options, videos, result) }
        source = result.all
        retryUnavailable = false
      } catch is CancellationError {
        try Task.checkCancellation()
        guard collectionQueryGeneration == generation else { throw CancellationError() }
        // Changes can arrive faster than EXIF reads or native sorts. Debounce
        // retries too, instead of starting a new scan for every intermediate key.
        try await Task.sleep(for: .milliseconds(100))
      }
    }
  }

  private func queryAssets(_ source: [ImageAsset], options: LibraryQuery,
    retryUnavailable: Bool = true, includesVideos: Bool? = nil) async throws
    -> (all: [ImageAsset], visible: [ImageAsset], map: [ImageAsset])
  {
    let queryStarted = QueryPerformanceTrace.start()
    defer { QueryPerformanceTrace.record("store.query_assets_total", since: queryStarted, count: source.count) }
    // Match the load/restore loop's visibility snapshot across every suspension.
    let showsQueryVideos = includesVideos ?? showsVideos
    await photoMarks.waitUntilReady()
    try Task.checkCancellation()
    let reconcileStarted = QueryPerformanceTrace.start()
    await photoMarks.reconcileAssets(source, retryUnavailable: retryUnavailable)?.wait()
    QueryPerformanceTrace.record("store.reconcile_marks", since: reconcileStarted, count: source.count)
    try Task.checkCancellation()
    var enriched = source
    let scanToken = UUID()
    let needsLocations = options.sort.requiresLocation || options.geographicSelection != nil
      || presentationMode == .map
    if needsLocations {
      locationScanGeneration = scanToken
      isIndexingLocations = true
      locationScanCount = 0
    }
    defer {
      if locationScanGeneration == scanToken { isIndexingLocations = false }
    }
    if needsLocations {
      let locationStarted = QueryPerformanceTrace.start()
      enriched = try await library.enrichLocations(source, governor: loadingGovernor) { [weak self] count in
        await self?.updateLocationProgress(count, generation: scanToken)
      }
      QueryPerformanceTrace.record("store.enrich_locations", since: locationStarted, count: source.count)
    }
    try Task.checkCancellation()
    var inputs = showsQueryVideos ? enriched : enriched.filter { !$0.isPlaybackMedia }
    if options.requiresMetadata {
      let metadataStarted = QueryPerformanceTrace.start()
      inputs = try await library.enrichQueryMetadata(inputs, for: options, governor: loadingGovernor)
      QueryPerformanceTrace.record("store.enrich_metadata", since: metadataStarted, count: inputs.count)
      let mergeStarted = QueryPerformanceTrace.start()
      let metadataByURL = Dictionary(inputs.map { ($0.url, $0) },
        uniquingKeysWith: { _, newest in newest })
      enriched = enriched.map { asset in
        var updated = asset
        if let prepared = metadataByURL[asset.url] {
          updated.sortMetadata = prepared.sortMetadata
          updated.sortMetadataVersion = prepared.sortMetadataVersion
        }
        return updated
      }
      QueryPerformanceTrace.record("store.merge_metadata", since: mergeStarted, count: source.count, synchronous: true)
    }
    let preparedInputs = inputs
    let querySession = querySession
    let result = try await queryExecutor.value {
      try Task.checkCancellation()
      let visible = try RustImageEngine.query(preparedInputs, options: options, session: querySession)
      var mapOptions = options
      mapOptions.geographicSelection = nil
      let map = options.geographicSelection == nil ? visible
        : try RustImageEngine.query(preparedInputs, options: mapOptions, session: querySession)
      return (visible, map)
    }
    try Task.checkCancellation()
    // Use the latest marks after suspended image work. A keypress or filter change
    // during folder loading must not commit a stale classification result.
    guard photoMarkFilter.isActive else { return (enriched, result.0, result.1) }
    let filter = photoMarkFilter
    return (enriched,
      result.0.filter { filter.matches(photoMarks.marks(for: $0)) },
      result.1.filter { filter.matches(photoMarks.marks(for: $0)) })
  }

  private func updateLocationProgress(_ count: Int, generation: UUID) {
    guard locationScanGeneration == generation else { return }
    locationScanCount = count
  }

  func openAssetFromMap(_ asset: ImageAsset) {
    guard !isFiltering, !isLoading else { return }
    if currentAsset?.id != asset.id, deferForUnsavedEdits({ [weak self] in self?.openAssetFromMap(asset) }) { return }
    rememberQueryFocus(asset)
    if assets.contains(where: { $0.id == asset.id }) {
      select(asset: asset, switchToViewer: true)
    } else {
      // Opening an unselected pin clears only the geographic restriction.
      libraryQuery.geographicSelection = nil
      presentationMode = .viewer
    }
  }

  func showMapSelection(in mode: PresentationMode = .overview) {
    guard mode == .viewer || mode == .overview,
      !isFiltering, !isLoading, !assets.isEmpty else { return }
    // The geographic query remains active when leaving the map, so arrows,
    // thumbnails, and the overview all browse the same selected collection.
    presentationMode = mode
  }

  private func rememberQueryFocus(_ asset: ImageAsset?) {
    queryFocusID = asset?.sessionID
    queryFocusURL = asset?.url
  }

  private func applyLibraryQuery(debouncesChanges: Bool = true) {
    cancelQuery()
    // Shared classification and preference changes can arrive while A/B is
    // visible. Keep the latest options and apply them once the library returns.
    if presentationMode == .folderComparison {
      libraryQueryNeedsResume = true
      return
    }
    // A pending open applies the latest options before committing its new collection.
    guard !isLoading, !isRestoringSession, !isManagingFiles else { return }
    libraryQueryNeedsResume = false
    let generation = queryGeneration
    let options = libraryQuery
    let source = allAssets
    isFiltering = true
    queryTask = Task { [weak self] in
      guard let self else { return }
      do {
        // Collapse a burst of keystrokes without starting metadata scans for each letter.
        if debouncesChanges { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        let result = try await queryAssets(source, options: options, retryUnavailable: false)
        guard !Task.isCancelled, queryGeneration == generation else { return }
        let commitStarted = QueryPerformanceTrace.start()
        let oldAsset = currentAsset
        let oldID = oldAsset?.sessionID
        let previousFocusURL = queryFocusURL ?? (queryFocusID == nil ? oldAsset?.url : nil)
        let previousSelected = selectedURLs
        // A filename/order change usually leaves the source collection intact.
        // Avoid notifying every grid/map/sidebar subscriber about identical
        // collections and clearing their derived indices and selection caches.
        if allAssets != result.all { allAssets = result.all }
        if mapAssets != result.map { mapAssets = result.map }
        let visible = selectionViewingAssets(from: result.visible)
        if assets != visible { assets = visible }
        else {
          // Preserve a query commit's interaction contract even when its result
          // is unchanged; only the expensive collection notification is omitted.
          if overviewSelectionSession != nil { overviewSelectionSession = nil }
          pauseSlideshow()
          slideshowPresentedAsset = nil
        }
        QueryPerformanceTrace.record("store.publish_collections", since: commitStarted, count: result.visible.count, synchronous: true)
        let selectionStarted = QueryPerformanceTrace.start()
        let nextIndex = previousFocusURL.flatMap { focused in
          assets.firstIndex { $0.url == focused }
        } ?? 0
        if currentIndex != nextIndex { currentIndex = nextIndex }
        if pageStartIndex != nextIndex { pageStartIndex = nextIndex }
        let restored = AssetURLIndex.retainedSelection(previousSelected, in: assets)
        if selectedURLs != restored.urls { selectedURLs = restored.urls }
        if selectionAnchor != restored.anchor { selectionAnchor = restored.anchor }
        if currentAsset?.sessionID != oldID { resetViewport() }
        overviewSortRevealRevision = librarySortRevision
        isFiltering = false
        QueryPerformanceTrace.record("store.restore_selection", since: selectionStarted, count: assets.count, synchronous: true)
        let metadataRefreshStarted = QueryPerformanceTrace.start()
        if oldAsset?.url != currentAsset?.url
          || oldAsset?.byteCount != currentAsset?.byteCount
          || oldAsset?.modificationDate != currentAsset?.modificationDate
          || oldAsset?.sortMetadataVersion != currentAsset?.sortMetadataVersion {
          refreshMetadata()
        }
        QueryPerformanceTrace.record("store.refresh_metadata_schedule", since: metadataRefreshStarted, synchronous: true)
        let prefetchStarted = QueryPerformanceTrace.start()
        prefetchAroundCurrentPosition()
        QueryPerformanceTrace.record("store.prefetch_schedule", since: prefetchStarted, synchronous: true)
        QueryPerformanceTrace.record("store.commit_total", since: commitStarted, count: assets.count, synchronous: true)
      } catch is CancellationError {
      } catch {
        guard !Task.isCancelled, queryGeneration == generation else { return }
        isFiltering = false
        show(error: error, title: L10n.text("이미지 목록을 정리할 수 없음"))
      }
    }
  }

  // MARK: - Favorite folders

  func isFavoriteFolder(_ url: URL) -> Bool {
    favoriteFolders.contains { $0.location.url.standardizedFileURL == url.standardizedFileURL }
  }

  func toggleFavoriteFolder(_ url: URL) {
    guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return }
    if let index = favoriteFolders.firstIndex(where: {
      $0.location.url.standardizedFileURL == url.standardizedFileURL
    }) {
      removeFavoriteFolder(favoriteFolders[index].id)
    } else {
      favoriteFolders.append(FavoriteFolder(location: SessionLocation(url: url)))
      sessionPersistence.saveFavorites(favoriteFolders)
    }
  }

  func removeFavoriteFolder(_ id: UUID) {
    favoriteFolders.removeAll { $0.id == id }
    favoriteAccess.removeValue(forKey: id)
    sessionPersistence.saveFavorites(favoriteFolders)
  }

  func openFavoriteFolder(_ favorite: FavoriteFolder) {
    guard canOpenFolderFromTree else { return }
    do {
      let url = try favorite.location.resolve()
      let access = ImageLibraryAccess([url])
      guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
        throw CocoaError(.fileNoSuchFile)
      }
      // Keep this grant alive through async directory reads and any retained comparison pane.
      favoriteAccess[favorite.id] = access
      if let index = favoriteFolders.firstIndex(where: { $0.id == favorite.id }) {
        favoriteFolders[index].location = SessionLocation(url: url)
        sessionPersistence.saveFavorites(favoriteFolders)
      }
      openFolderFromTree(url)
    } catch {
      show(error: error, title: L10n.text("즐겨찾는 폴더를 열 수 없음"))
    }
  }

  // MARK: - Home and recently opened folders

  var canShowHome: Bool {
    !isVideoFullScreenPresented && !isLoading && !isFiltering && !isRestoringSession && batchSheet == nil && !isBatchBusy
      && !isSavingMetadata && !isExporting && wallpaperRequest == nil && !isSettingWallpaper
      && motionMediaAsset == nil && !showsAIUpscaling && !showsPhotoMarkEditor
      && !folderComparison.isEditingNames && folderComparison.editingPhotoMarkSide == nil
  }

  private var hasLoadedWorkspace: Bool {
    !sourceLocations.isEmpty || !folderComparison.first.sourceURLs.isEmpty
      || !folderComparison.second.sourceURLs.isEmpty
  }

  var canResumeWorkspace: Bool {
    hasLoadedWorkspace || sessionPersistence.loadSession() != nil
  }

  func showHome() {
    guard !deferForUnsavedEdits({ [weak self] in self?.showHome() }) else { return }
    guard canShowHome else { return }
    pauseSlideshow()
    saveSessionNow()
    showsHome = true
  }

  func resumeWorkspace() async {
    guard showsHome, canShowHome, canResumeWorkspace else { return }
    if hasLoadedWorkspace {
      if presentationMode == .folderComparison {
        let pane = folderComparison.pane(folderComparison.activeSide)
        recordRecentFolders(opened: OpenedImageLibrary(assets: pane.assets, folderURL: pane.folderURL,
          focusedURL: pane.currentAsset?.url, access: []), sourceURLs: pane.sourceURLs)
      } else {
        recordRecentFolders(opened: OpenedImageLibrary(assets: allAssets, folderURL: currentFolderURL,
          focusedURL: currentAsset?.url, access: []), sourceURLs: sourceLocations.map(\.url))
      }
      showsHome = false
    } else {
      await resumeSavedWorkspace()
    }
  }

  func restoreWorkspaceOnLaunch() async {
    guard !didCheckLaunchRestore else { return }
    didCheckLaunchRestore = true
    guard restoresWorkspaceOnLaunch, showsHome, !hasLoadedWorkspace, canShowHome,
      sessionPersistence.loadSession() != nil else { return }
    await resumeSavedWorkspace()
  }

  private func resumeSavedWorkspace() async {
    // A deliberate retry can succeed after reconnecting a missing volume.
    didAttemptSessionRestore = false
    let generation = restoreGeneration
    await restoreLastSession()
    guard generation == restoreGeneration, !Task.isCancelled else { return }
    showsHome = !hasLoadedWorkspace
    if showsHome {
      alert = ViewerAlert(title: L10n.text("home.resume"),
        message: L10n.text("이전 보기를 복원하지 못했습니다. 열기에서 폴더를 다시 선택하세요."))
    }
  }

  private func leaveHomeForNewFile() {
    guard showsHome else { return }
    showsHome = false
    isFocusMode = false
    isPhotoMarking = false
    presentationMode = .viewer
    resetLibraryQuery(rememberForFolder: false)
  }

  func openRecentFolder(_ folder: RecentFolder) async {
    guard !deferForUnsavedEdits({ [weak self] in Task { await self?.openRecentFolder(folder) } }) else { return }
    guard canOpenFolderFromTree, !isLoading else { return }
    invalidateSessionRestore()
    cancelQuery()
    cancelLibraryLoad()
    let generation = loadGeneration
    let previousQuery = libraryQuery, previousMarks = photoMarkFilter
    isLoading = true
    pauseSlideshow()
    do {
      let url = try folder.location.resolve().standardizedFileURL
      let access = ImageLibraryAccess([url])
      // A missing folder must not fall through to the single-file opener.
      if !folder.isArchive {
        guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
          throw CocoaError(.fileNoSuchFile)
        }
      }
      let opened = try await library.open(urls: [url], allowsEmptyFolder: true, includesVideos: true)
      try Task.checkCancellation()
      guard loadGeneration == generation else { return }
      let lastPhoto = folder.photos.first
      let target = opened.assets.first { asset in
        guard let lastPhoto else { return false }
        if let entry = lastPhoto.archiveEntryPath { return asset.archiveOrigin?.entryPath == entry }
        return asset.archiveOrigin == nil && asset.filename == lastPhoto.filename
      }
      isApplyingSession = true
      libraryQuery = LibraryQuery()
      photoMarkFilter = PhotoMarkFilter()
      isApplyingSession = false
      restoreFolderPreferences(opened.folderURL)
      let result = try await queryLoadedCollection(opened.assets) { libraryQuery }
      guard loadGeneration == generation, !Task.isCancelled else { return }
      isPhotoMarking = false
      isFocusMode = false
      discardSelectionViewingForNewSource()
      libraryAccess = [access] + opened.access
      sourceLocations = [SessionLocation(url: url)]
      currentFolderURL = opened.folderURL?.standardizedFileURL
      allAssets = result.result.all
      mapAssets = result.result.map
      applyLoadedAssets(result.result.visible, focusing: target?.url)
      showsHome = false
      if folder.id != url.absoluteString { removeRecentFolder(folder.id) }
      recentPhotos.recordFolder(url: url, isArchive: folder.isArchive)
      pruneRecentPreviewTasks()
    } catch {
      guard loadGeneration == generation else { return }
      isApplyingSession = true
      libraryQuery = previousQuery
      photoMarkFilter = previousMarks
      isApplyingSession = false
      isLoading = false
      if error is CancellationError { return }
      alert = ViewerAlert(title: L10n.text("home.folder.failed"),
        message: "\(folder.name)\n\(L10n.text("home.folder.missing"))")
    }
  }

  func openRecentPhoto(_ photo: RecentPhoto) async {
    guard !deferForUnsavedEdits({ [weak self] in Task { await self?.openRecentPhoto(photo) } }) else { return }
    guard canOpenFolderFromTree, !isLoading else { return }
    invalidateSessionRestore()
    cancelQuery()
    cancelLibraryLoad()
    let generation = loadGeneration
    let previousQuery = libraryQuery, previousMarks = photoMarkFilter
    isLoading = true
    pauseSlideshow()
    do {
      let collectionURL = try photo.fallbackAccessLocation?.resolve()
      let collectionAccess = collectionURL.map { ImageLibraryAccess([$0]) }
      defer { withExtendedLifetime(collectionAccess) {} }
      let url = try photo.resolvedSourceURL(collectionURL: collectionURL)
      let opened = try await library.open(urls: [url], includesVideos: true)
      try Task.checkCancellation()
      guard loadGeneration == generation else { return }
      guard let target = opened.assets.first(where: { photo.matches($0, sourceURL: url) }),
        !target.isPlaybackMedia else { throw CocoaError(.fileNoSuchFile) }

      // Opening a recent photo is an explicit selection, independent of an old
      // search, map area, classification filter or active comparison pane.
      isApplyingSession = true
      libraryQuery = LibraryQuery()
      photoMarkFilter = PhotoMarkFilter()
      isApplyingSession = false
      restoreFolderPreferences(opened.folderURL, includesFilters: false)
      let result = try await queryLoadedCollection(opened.assets) { libraryQuery }
      guard loadGeneration == generation, !Task.isCancelled else { return }
      isPhotoMarking = false
      isFocusMode = false
      discardSelectionViewingForNewSource()
      libraryAccess = collectionAccess.map { [$0] } ?? []
      libraryAccess += opened.access
      sourceLocations = [SessionLocation(url: url)]
      currentFolderURL = opened.folderURL?.standardizedFileURL
      allAssets = result.result.all
      mapAssets = result.result.map
      applyLoadedAssets(result.result.visible, focusing: target.url)
      showsHome = false
      if target.sessionID != photo.id { removeRecentPhoto(photo.id) }
      recordRecentFolders(opened: opened, sourceURLs: [url])
    } catch {
      guard loadGeneration == generation else { return }
      isApplyingSession = true
      libraryQuery = previousQuery
      photoMarkFilter = previousMarks
      isApplyingSession = false
      isLoading = false
      if error is CancellationError { return }
      alert = ViewerAlert(title: L10n.text("home.open.failed"),
        message: "\(photo.filename)\n\(L10n.text("home.open.missing"))")
    }
  }

  /// Called only when a viewer/comparison tile has actually displayed pixels.
  /// Browsing thumbnails, prefetches and late teardown callbacks are not visits.
  func recordRecentlyViewed(_ asset: ImageAsset) {
    guard !showsHome, !asset.isPlaybackMedia else { return }
    let isPresented = presentationMode == .viewer ? visibleAssets.contains(where: { $0.id == asset.id })
      : presentationMode == .folderComparison
        && [folderComparison.first.currentAsset, folderComparison.second.currentAsset]
          .contains(where: { $0?.id == asset.id })
    guard isPresented else { return }
    recordRecentActivity(asset, enrichmentDelay: presentationMode == .viewer && visibleAssets.count > 1
      ? .milliseconds(600) : .zero)
  }

  /// Explicit work can target overview/off-page selections. Capturing this at
  /// action time prevents a late save from restoring cleared history or taking
  /// precedence over a newer visit after the save started.
  func makeRecentWorkRecorder() -> @MainActor ([ImageAsset]) -> Void {
    let generation = recentActivityGeneration
    let libraryGeneration = loadGeneration
    let date = Date()
    return { [weak self] workedAssets in
      guard let self, !self.showsHome, self.recentActivityGeneration == generation,
        self.loadGeneration == libraryGeneration else { return }
      let available = Set((self.allAssets + self.folderComparison.first.assets
        + self.folderComparison.second.assets).map(PresentedAssetVersion.init))
      let retainedFolders = Set(self.recentPhotos.folders.map(\.id))
      let previousDates = Dictionary(self.recentPhotos.items.map { ($0.id, $0.lastViewed) },
        uniquingKeysWith: max)
      var seen: Set<String> = []
      var folderCounts: [String: Int] = [:]
      var retained: [ImageAsset] = []
      for asset in workedAssets where !asset.isPlaybackMedia {
        guard available.contains(PresentedAssetVersion(asset)),
          seen.insert(asset.sessionID).inserted,
          previousDates[asset.sessionID].map({ $0 <= date }) ?? true else { continue }
        let folderID = (asset.archiveOrigin?.archiveURL ?? asset.url.deletingLastPathComponent())
          .standardizedFileURL.absoluteString
        guard retainedFolders.contains(folderID),
          folderCounts[folderID, default: 0] < RecentPhotoStore.maximumPhotosPerFolder else { continue }
        folderCounts[folderID, default: 0] += 1
        retained.append(asset)
      }
      // Batch classification may contain thousands of images. Persist only the
      // handful that can survive the existing per-folder history bound.
      for asset in retained.reversed() { self.recordRecentActivity(asset, at: date) }
    }
  }

  private func recordAdjustmentActivity(_ asset: ImageAsset) {
    // Slider bindings can send dozens of values per drag. Pixels still update
    // on every value; an unchanged recent-history leader needs no new bookmark,
    // defaults write, or thumbnail request more than once per second.
    if let latest = recentPhotos.items.first, latest.hasSameVersion(as: asset),
      (0..<1).contains(Date().timeIntervalSince(latest.lastViewed)) { return }
    makeRecentWorkRecorder()([asset])
  }

  private func recordRecentActivity(_ asset: ImageAsset, at date: Date = Date(),
    enrichmentDelay: Duration = .zero) {
    // A comparison pane can outlive its history entry. Redisplaying its pixels
    // must not resurrect a removed/evicted folder or replace the last opened one.
    guard recentPhotos.collectionIndex(for: asset) != nil else { return }
    recentPhotos.record(asset, at: date, deferringFileAccess: true, enrichmentDelay: enrichmentDelay,
      coalescingPageSave: enrichmentDelay > .zero)
    pruneRecentPreviewTasks()
    guard let entry = recentPhotos.items.first(where: { $0.id == asset.sessionID }),
      entry.thumbnailData == nil else { return }
    let id = entry.id
    recentPreviewTasks[id]?.cancel()
    let generation = UUID()
    recentPreviewGenerations[id] = generation
    // Keep the bookmark's grant alive if the user opens another collection while
    // this small preview waits for a decoder. Archive assets also retain their lease.
    recentPreviewTasks[id] = Task { [weak self, thumbnailPipeline, pipeline] in
      var previewAccess: ImageLibraryAccess?
      defer {
        withExtendedLifetime(previewAccess) {}
        if self?.recentPreviewGenerations[id] == generation {
          self?.recentPreviewTasks.removeValue(forKey: id)
          self?.recentPreviewGenerations.removeValue(forKey: id)
        }
      }
      do {
        try await self?.recentPhotos.waitForPagePause(enrichmentDelay)
        try Task.checkCancellation()
        let image: CGImage
        let edge = RecentPhotoStore.maximumThumbnailPixelDimension
        if enrichmentDelay > .zero,
          let cached = await thumbnailPipeline.cachedMemoryPreview(for: asset, maxPixelSize: edge),
          max(cached.width, cached.height) >= edge
        {
          // Use the unedited source bitmap already displayed by the viewer.
          // A smaller browsing preview must not lower the saved preview quality.
          image = cached
        } else {
          previewAccess = try await LibraryFileReadExecutor.shared.value(urls: [asset.url], priority: .prefetch) {
            let location = entry.fallbackAccessLocation ?? entry.location
            return ImageLibraryAccess([try location.resolve()])
          }
          do { image = try await thumbnailPipeline.thumbnail(for: asset, maxPixelSize: edge) }
          catch {
            try Task.checkCancellation()
            image = try await pipeline.renderFrame(url: asset.url, maxPixelSize: edge,
              adjustments: .identity, prefersHDR: false).image
          }
        }
        try Task.checkCancellation()
        // The shared pipeline can reuse a larger cached bitmap. Bound the
        // persisted preview explicitly before encoding it for recent history.
        guard let bounded = ThumbnailBitmapDecoder.rasterized(image,
          maxPixelSize: RecentPhotoStore.maximumThumbnailPixelDimension)?.image,
          let data = NSBitmapImageRep(cgImage: bounded).representation(using: .jpeg,
            properties: [.compressionFactor: 0.72]) else { return }
        self?.recentPhotos.setThumbnail(data, for: id, matchingLastViewed: entry.lastViewed)
      } catch { /* A recent item remains openable even when its preview is unavailable. */ }
    }
  }

  private func pruneRecentPreviewTasks() {
    let retained = Set(recentPhotos.items.map(\.id))
    for id in Array(recentPreviewTasks.keys) where !retained.contains(id) {
      recentPreviewTasks.removeValue(forKey: id)?.cancel()
      recentPreviewGenerations.removeValue(forKey: id)
    }
  }

  private func recordRecentFolders(opened: OpenedImageLibrary, sourceURLs: [URL]) {
    // This runs only after an explicit open has committed. Home reads cached
    // history and never scans directories or resolves bookmarks to draw cards.
    for source in sourceURLs.prefix(RecentPhotoStore.maximumFolderCount).reversed() {
      let url = source.standardizedFileURL
      if opened.folderURL?.standardizedFileURL == url
        || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
        recentPhotos.recordFolder(url: url)
      } else if url.pathExtension.lowercased() == "zip" {
        recentPhotos.recordFolder(url: url, isArchive: true)
      } else {
        recentPhotos.recordFolder(url: url.deletingLastPathComponent())
      }
    }
    pruneRecentPreviewTasks()
  }

  func removeRecentFolder(_ id: String) {
    recentActivityGeneration = UUID()
    recentPhotos.removeFolder(id: id)
    pruneRecentPreviewTasks()
  }

  func removeRecentPhoto(_ id: String) {
    recentActivityGeneration = UUID()
    discardRecentPhoto(id)
  }

  private func discardRecentPhoto(_ id: String) {
    recentPreviewTasks.removeValue(forKey: id)?.cancel()
    recentPreviewGenerations.removeValue(forKey: id)
    recentPhotos.remove(id: id)
  }

  func clearRecentPhotos() {
    recentActivityGeneration = UUID()
    recentPreviewTasks.values.forEach { $0.cancel() }
    recentPreviewTasks.removeAll()
    recentPreviewGenerations.removeAll()
    recentPhotos.clear()
  }

  // MARK: - Last session

  private func invalidateSessionRestore() {
    invalidateCollectionQuery()
    restoreGeneration = UUID()
    folderComparison.cancelSessionRestore()
  }

  private func scheduleSessionSave() {
    guard !isRestoringSession else { return }
    sessionSaveTask?.cancel()
    sessionSaveTask = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
      self?.saveSessionNow(flushPhotoMarks: false)
    }
  }

  func saveSessionNow(flushPhotoMarks: Bool = true) {
    recentPhotos.flushPageSave()
    // Mark writes already commit on their serial queue. Routine viewport/session
    // saves must not block the main actor behind bookmark or SQLite work. Explicit
    // lifecycle saves still drain that queue before the app can close.
    if flushPhotoMarks { photoMarks.flush() }
    sessionSaveTask?.cancel()
    sessionSaveTask = nil
    guard !isRestoringSession, !isLoading, !isFiltering else { return }
    let comparison = folderComparison.captureSession()
    // Empty panes may briefly publish a background matching update at startup. They
    // must not prevent an unrelated viewer session from being saved on close.
    if comparison != nil {
      guard !folderComparison.first.isLoading, !folderComparison.second.isLoading,
        !folderComparison.first.isFiltering, !folderComparison.second.isFiltering,
        !folderComparison.isMatching else { return }
    }
    guard !sourceLocations.isEmpty || comparison != nil else { return }
    let selectionUsesScope = selectionViewingContext.map { $0.memberURLs == selectedURLs } ?? false
    sessionPersistence.save(ViewerSession(
      sources: sourceLocations,
      selectedID: queryFocusID ?? currentAsset?.sessionID,
      selectedIDs: selectionUsesScope ? [] : Set(selectedAssets.map(\.sessionID)),
      presentationMode: presentationMode.rawValue,
      returnMode: comparisonReturnMode.rawValue,
      zoom: Double(zoom), panX: Double(panOffset.width), panY: Double(panOffset.height),
      actualPixels: baseScaleMode == .actualPixels, scaleMode: baseScaleMode.rawValue,
      imagesPerPage: imagesPerPage,
      query: libraryQuery, photoMarkFilter: photoMarkFilter, comparison: comparison,
      selectionViewing: selectionViewingContext?.saved,
      selectionUsesViewingScope: selectionUsesScope ? true : nil))
  }

  /// Shared by Home's resume action and the optional launch restore.
  func restoreLastSession() async {
    guard !didAttemptSessionRestore else { return }
    didAttemptSessionRestore = true
    guard sourceLocations.isEmpty, assets.isEmpty, !isLoading,
      presentationMode == .viewer, let session = sessionPersistence.loadSession() else { return }
    sessionSaveTask?.cancel()
    cancelQuery()
    isRestoringSession = true
    photoMarkFilter = session.photoMarkFilter ?? PhotoMarkFilter()
    let generation = restoreGeneration
    let startingQueryRevision = libraryQueryRevision
    var appliedQuery: LibraryQuery?
    var appliedShowsVideos: Bool?
    var appliedPhotoMarkFilter: PhotoMarkFilter?
    defer {
      isApplyingSession = false
      isRestoringSession = false
      // Comparison restoration also suspends. Do not lose query, classification or video-visibility changes
      // received after the ordinary collection was committed but before A/B is ready.
      if restoreGeneration == generation, !Task.isCancelled,
        let appliedQuery, let appliedShowsVideos, let appliedPhotoMarkFilter,
        libraryQuery != appliedQuery || showsVideos != appliedShowsVideos
          || photoMarkFilter != appliedPhotoMarkFilter || presentationMode == .map {
        applyLibraryQuery()
      }
    }
    if !session.sources.isEmpty {
      do {
        let urls = try session.sources.map { try $0.resolve() }
        let restoredAccess = ImageLibraryAccess(urls)
        let opened = try await library.open(urls: urls, allowsEmptyFolder: true, includesVideos: true)
        // Resolve a persisted logical ID once, outside the main actor. Regular
        // file IDs usually match a scanned URL directly; old path aliases and
        // archive members keep the previous normalization semantics as fallback.
        // Do this before querying so edits made while it suspends still win.
        let restoredFocusURL = try await library.restoredFocusURL(sessionID: session.selectedID,
          assets: opened.assets, sourceURLs: urls)
        guard !Task.isCancelled, restoreGeneration == generation else { return }
        // Once the user changes search/sort/filter, that choice outranks the saved query.
        let latest = try await queryLoadedCollection(opened.assets) {
          libraryQueryRevision == startingQueryRevision ? session.query : libraryQuery
        }
        let options = latest.options, videos = latest.videos, result = latest.result
        guard !Task.isCancelled, restoreGeneration == generation else { return }
        isApplyingSession = true
        libraryAccess = [restoredAccess] + opened.access
        sourceLocations = urls.map { SessionLocation(url: $0) }
        currentFolderURL = opened.folderURL?.standardizedFileURL
        libraryQuery = options
        allAssets = result.all
        mapAssets = result.map
        let focused = result.visible.first { $0.url == restoredFocusURL }?.url
        let restoredMode = PresentationMode(rawValue: session.presentationMode) ?? .viewer
        let mode: PresentationMode = [.overview, .map].contains(restoredMode) ? restoredMode : .viewer
        if mode == .viewer, let saved = session.selectionViewing {
          selectionViewingContext = SelectionViewingContext(saved: saved, overviewAssets: result.visible,
            query: options, markFilter: photoMarkFilter, sourceAssets: result.all)
        }
        applyLoadedAssets(selectionViewingAssets(from: result.visible), focusing: focused, mode: mode)
        recordRecentFolders(opened: opened, sourceURLs: urls)
        queryFocusID = session.selectedID ?? currentAsset?.sessionID
        queryFocusURL = session.selectedID == nil ? currentAsset?.url : restoredFocusURL
        if session.selectionUsesViewingScope == true, selectionViewingContext != nil {
          selectedURLs = Set(assets.map(\.url))
        } else {
          selectedURLs = Set(assets.filter { session.selectedIDs.contains($0.sessionID) }.map(\.url))
        }
        imagesPerPage = min(10, max(1, session.imagesPerPage))
        let savedScale = BaseScaleMode.restored(rawValue: session.scaleMode,
          actualPixels: session.actualPixels)
        let resetsScale = imagesPerPage > 1 && savedScale != .fit
        baseScaleMode = resetsScale ? .fit : savedScale
        zoom = resetsScale ? 1 : session.zoom.isFinite ? min(16, max(0.1, session.zoom)) : 1
        panOffset = resetsScale ? .zero : CGSize(width: session.panX.isFinite ? session.panX : 0,
          height: session.panY.isFinite ? session.panY : 0)
        appliedQuery = options
        appliedShowsVideos = videos
        appliedPhotoMarkFilter = photoMarkFilter
        isApplyingSession = false
      } catch is CancellationError {
        return
      } catch {
        // The ordinary folder may be on a missing volume while both comparison
        // folders are still available. Keep restoring those independent sources.
        guard !Task.isCancelled, restoreGeneration == generation else { return }
        showStatus(L10n.text("이전 보기를 복원하지 못했습니다. 열기에서 폴더를 다시 선택하세요."))
      }
    }
    guard !Task.isCancelled, restoreGeneration == generation else { return }
    if let comparison = session.comparison {
      await folderComparison.restoreSession(comparison)
    }
    guard !Task.isCancelled, restoreGeneration == generation else { return }
    isApplyingSession = true
    comparisonReturnMode = PresentationMode(rawValue: session.returnMode) == .overview ? .overview : .viewer
    if session.presentationMode == PresentationMode.folderComparison.rawValue,
      !folderComparison.first.sourceURLs.isEmpty || !folderComparison.second.sourceURLs.isEmpty {
      presentationMode = .folderComparison
      comparisonReturnMode = PresentationMode(rawValue: session.returnMode) == .overview ? .overview : .viewer
    }
  }

  private func cancelLibraryLoad() {
    invalidateCollectionQuery()
    querySession.reset()
    loadGeneration = UUID()
    loadTask?.cancel()
    loadTask = nil
    isLoading = false
  }

  private func invalidateCollectionQuery() {
    collectionQueryGeneration = UUID()
    collectionQueryID = UUID()
    collectionQueryTask?.cancel()
    collectionQueryTask = nil
  }

  private func load(folder: URL, fromTree: Bool = false) {
    load(urls: [folder], fromTree: fromTree)
  }

  private func load(urls: [URL], fromTree: Bool = false,
    preservingMode: PresentationMode? = nil, focusedURL: URL? = nil, keepsQuery: Bool = false
  ) {
    videoGridPlayback.reset()
    invalidateSessionRestore()
    cancelQuery()
    cancelLibraryLoad()
    let generation = loadGeneration
    isLoading = true
    if !keepsQuery, libraryQuery.geographicSelection != nil { libraryQuery.geographicSelection = nil }
    prefetchTask?.cancel()
    metadataTask?.cancel()
    let previousQuery = libraryQuery, previousMarks = photoMarkFilter
    let destinationMode = preservingMode ?? (fromTree
      && [.overview, .map].contains(presentationMode) ? presentationMode : .viewer)

    loadTask = Task { [weak self, library] in
      do {
        let opened = try await library.open(urls: urls, allowsEmptyFolder: fromTree, includesVideos: true)
        try Task.checkCancellation()
        guard let self, self.loadGeneration == generation else { return }
        if !keepsQuery {
          self.restoreFolderPreferences(opened.folderURL, includesFilters: opened.focusedURL == nil,
            preservingChangesFrom: previousQuery, startingMarks: previousMarks)
        }
        let latest = try await self.queryLoadedCollection(opened.assets) { self.libraryQuery }
        let queried = latest.result
        try Task.checkCancellation()
        guard self.loadGeneration == generation else { return }
        self.discardSelectionViewingForNewSource()
        self.libraryAccess = opened.access
        self.sourceLocations = urls.map { SessionLocation(url: $0) }
        self.currentFolderURL = opened.folderURL?.standardizedFileURL
        self.allAssets = queried.all
        self.mapAssets = queried.map
        self.applyLoadedAssets(queried.visible, focusing: focusedURL ?? opened.focusedURL, mode: destinationMode)
        self.recordRecentFolders(opened: opened, sourceURLs: urls)
      } catch is CancellationError {
        // 사용자가 다른 폴더를 열었을 때 이전 스캔의 결과는 조용히 폐기합니다.
      } catch {
        guard !Task.isCancelled, let self, self.loadGeneration == generation else { return }
        self.isApplyingSession = true
        self.libraryQuery = previousQuery
        self.photoMarkFilter = previousMarks
        self.isApplyingSession = false
        self.isLoading = false
        if !self.hasLoadedWorkspace { self.showsHome = true }
        self.show(error: error, title: L10n.text("이미지를 열 수 없음"))
      }
    }
  }

  private func applyLoadedAssets(_ newAssets: [ImageAsset], focusing selectedURL: URL?, mode: PresentationMode = .viewer) {
    // Replace the object so late teardown of an old map cannot overwrite the new collection.
    photoMapViewport = PhotoMapViewportState()
    photoMapPreview.clearSelection()
    mapCollectionID = UUID()
    metadataTask?.cancel()
    prefetchTask?.cancel()
    viewerPrefetchDirection = .forward
    libraryQueryNeedsResume = false
    assets = newAssets
    let focusedIndex =
      selectedURL.flatMap { selected in
        newAssets.firstIndex(where: { $0.url.standardizedFileURL == selected.standardizedFileURL })
      } ?? 0
    pageStartIndex = focusedIndex
    currentIndex = focusedIndex
    rememberQueryFocus(currentAsset)
    selectedURLs = newAssets.indices.contains(focusedIndex) ? [newAssets[focusedIndex].url] : []
    selectionAnchor = newAssets.isEmpty ? nil : focusedIndex
    isLoading = false
    presentationMode = mode
    resetViewport()
    refreshMetadata()
    prefetchAroundCurrentPosition()
  }

  private func resetViewport() {
    viewerPan.focus(on: currentAsset?.id)
    if zoom != 1 { zoom = 1 }
    if panOffset != .zero { panOffset = .zero }
  }

  private func refreshMetadata() {
    metadataTask?.cancel()
    metadataTask = nil
    guard presentationMode != .folderComparison else { return }
    if currentMetadata != nil { currentMetadata = nil }
    guard let url = currentAsset?.url else { return }

    metadataTask = Task { [weak self] in
      guard let self else { return }
      // Skip transient metadata reads on photo pages while the inspector is
      // closed. Keep the usual timing for motion formats and visible details.
      let browsingPhotos = presentationMode == .viewer && visibleAssets.count > 1
        && inspectorPanel == nil && ["jpg", "jpeg", "dng"].contains(url.pathExtension.lowercased())
      // A hidden inspector used to compete with the first RAW at the same
      // 450 ms deadline. Let the visible decoder publish its header first.
      // An explicit inspector request keeps the interactive timing.
      let delay = browsingPhotos ? (currentAsset?.fileExtension == "dng" ? 750 : 450) : 200
      do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
      guard !Task.isCancelled else { return }
      let metadata = try? await pipeline.metadata(for: url)
      guard !Task.isCancelled, currentAsset?.url == url else { return }
      currentMetadata = metadata
    }
  }

  /// 실제 타일과 같은 미리보기 크기를 써 다음 페이지가 캐시를 그대로 사용하게 합니다.
  func updateViewerPrefetchSize(_ pixelSize: Int) {
    let normalized = ImageLoadingPolicy.previewPixels(
      for: ImageLoadingPolicy.pixelBucket(pixelSize))
    guard normalized != viewerPrefetchPixels else { return }
    viewerPrefetchPixels = normalized
    prefetchAroundCurrentPosition()
  }

  private func prefetchAroundCurrentPosition() {
    prefetchTask?.cancel()
    prefetchTask = nil
    guard presentationMode == .viewer, !assets.isEmpty, !isLoading else { return }
    let plan = ViewerPrefetchPlan(assetCount: assets.count, pageStartIndex: pageStartIndex,
      imagesPerPage: imagesPerPage, direction: viewerPrefetchDirection)
    let nearbyAssets = plan.indices.map { assets[$0] }
    guard !nearbyAssets.isEmpty else { return }
    let pixels = viewerPrefetchPixels
    // Multi-image tiles all request a browsing preview first. Speculative
    // work must not start sensor development ahead of a visible page.
    let browsing = visibleAssets.count > 1

    prefetchTask = Task(priority: .background) { [thumbnailPipeline] in
      // 파이프라인의 모드·저장장치별 대기 중 취소되어 마지막 페이지의 이웃만 읽습니다.
      await thumbnailPipeline.prefetch(assets: nearbyAssets, maxPixelSize: pixels,
        usesBrowsingPreview: browsing)
    }
  }

  private func show(error: Error, title: String) {
    alert = ViewerAlert(
      title: title,
      message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    )
  }

  private func showStatus(_ message: String) {
    statusMessage = message
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(2.5))
      if self?.statusMessage == message {
        self?.statusMessage = nil
      }
    }
  }
}
