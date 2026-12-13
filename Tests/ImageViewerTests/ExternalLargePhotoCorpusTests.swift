import CoreGraphics
import CryptoKit
@preconcurrency import AVFoundation
import Darwin
import Foundation
import Testing

@testable import ImageViewer

/// Explicit opt-in; sources are read only. Full listing equivalence and sampled
/// bitmap/cache coverage are separate claims. No source pixels or names exported.
@Suite("외장 SSD 대량 사진의 실제 목록·미리보기·필터", .serialized)
struct ExternalLargePhotoCorpusTests {
  @Test("전체 목록을 기존 엔진과 대조하고 형식별 표본의 비트맵 왕복을 검증한다",
    .enabled(if: ProcessInfo.processInfo.environment["IMAGEVIEWER_EXTERNAL_CORPUS"] == "1"),
    .timeLimit(.minutes(15)))
  func profile() async throws {
    let env = ProcessInfo.processInfo.environment
    let source = URL(fileURLWithPath: try #require(env["IMAGEVIEWER_EXTERNAL_SOURCE"]), isDirectory: true)
    let output = URL(fileURLWithPath: try #require(env["IMAGEVIEWER_EXTERNAL_OUTPUT"]), isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    var report: [String: Any] = ["schemaVersion": 1, "sourceReadOnly": true,
      "sourcePathsExported": false, "sourcePixelsExported": false, "OSCachesFlushed": false,
      "measurementScope": "full_directory_listing_and_query_pipeline_plus_stratified_thumbnail_sample_no_native_UI_or_FPS"]
    func log(_ stage: String, _ details: [String: Any]) {
      let data = try! JSONSerialization.data(withJSONObject: details.merging(["stage": stage]) { a,_ in a }, options: [.sortedKeys])
      FileHandle.standardOutput.write(Data("EXTERNAL_CORPUS ".utf8) + data + Data([10]))
    }
    let began = ProcessInfo.processInfo.systemUptime, cpu = Self.cpuSeconds()
    let first = try await ImageLibrary().scan(folder: source, includesVideos: true)
    report["bulkListingWallSeconds"] = ProcessInfo.processInfo.systemUptime - began
    report["bulkListingCPUSeconds"] = Self.cpuSeconds() - cpu
    report["files"] = first.count
    report["bytes"] = first.compactMap(\.byteCount).reduce(0,+)
    report["extensions"] = Dictionary(grouping: first, by: \.fileExtension).mapValues(\.count)
    log("bulk_listing", ["count": first.count, "seconds": report["bulkListingWallSeconds"]!])
    let legacyStart = ProcessInfo.processInfo.systemUptime, legacyCPU = Self.cpuSeconds()
    let legacy = try RustImageEngine.scan(folder: source, includesVideos: true)
    report["legacyListingWithoutIdentitiesWallSeconds"] = ProcessInfo.processInfo.systemUptime - legacyStart
    report["legacyListingWithoutIdentitiesCPUSeconds"] = Self.cpuSeconds() - legacyCPU
    // Both paths retain identical names, ordering, source versions and dates.
    let equivalent = first.count == legacy.count && zip(first, legacy).allSatisfy {
      $0.url == $1.url && $0.byteCount == $1.byteCount
        && $0.modificationDate == $1.modificationDate && $0.creationDate == $1.creationDate
    }
    #expect(equivalent, "Bulk listing must match the independent legacy engine for the entire source")
    report["fullLegacyListingEquivalent"] = equivalent
    log("legacy_listing", ["equivalent": equivalent, "seconds": report["legacyListingWithoutIdentitiesWallSeconds"]!])
    let stride = max(1, first.count / 256)
    let identitySample = first.enumerated().filter { $0.offset.isMultiple(of: stride) }.map(\.element)
    let identityStart = ProcessInfo.processInfo.systemUptime
    let identitiesEquivalent = identitySample.allSatisfy { $0.photoMarkIdentity == PhotoMarkFileIdentity.read($0.url)?.key }
    report["identitySampleCount"] = identitySample.count
    report["identitySampleEquivalent"] = identitiesEquivalent
    report["legacyIdentitySampleWallSeconds"] = ProcessInfo.processInfo.systemUptime - identityStart
    #expect(identitiesEquivalent, "Saved classification identities must remain byte-identical")
    var repeatTimes: [Double] = []
    for _ in 0..<3 {
      let start = ProcessInfo.processInfo.systemUptime
      let scanned = try await ImageLibrary().scan(folder: source, includesVideos: true)
      repeatTimes.append(ProcessInfo.processInfo.systemUptime - start)
      #expect(scanned == first, "Repeated listing must preserve complete source membership and versions")
    }
    report["repeatBulkListingWallSeconds"] = repeatTimes
    let pool = RustQueryReusePool(), session = RustQuerySession(pool: pool)
    let conditions: [(String, LibraryQuery)] = [("all", .init()), ("reverse", .init(sort: .nameDescending)),
      ("size", .init(sort: .sizeLargest)), ("RAW", .init(formats: [.raw])),
      ("JPEG", .init(formats: [.jpeg])), ("filename", .init(searchText: "*2025*")),
      ("empty", .init(searchText: "no_match_external_corpus_zzzz"))]
    var queries: [[String: Any]] = []
    for (name, query) in conditions {
      let oracle = try RustImageEngine.query(first, options: query)
      for round in 0..<3 {
        let start = ProcessInfo.processInfo.systemUptime, startCPU = Self.cpuSeconds()
        let result = try RustImageEngine.query(first, options: query, session: session)
        queries.append(["condition": name, "round": round, "matches": result.count,
          "wallSeconds": ProcessInfo.processInfo.systemUptime - start, "cpuSeconds": Self.cpuSeconds() - startCPU])
        #expect(result == oracle)
      }
    }
    report["queries"] = queries
    #expect(pool.retainedBytes <= pool.byteLimit)
    report["queryRetainedBytes"] = pool.retainedBytes
    // All DNGs, spatially distributed JPEG/GIF/video samples. No claim to decode
    // every one of the tens of thousands of JPEGs or play every source video.
    let rawPopulation = first.filter { $0.fileExtension == "dng" }
    let rawLimit = max(1, Int(env["IMAGEVIEWER_EXTERNAL_RAW_SAMPLE_LIMIT"] ?? "192") ?? 192)
    let rawStep = max(1, rawPopulation.count / rawLimit)
    var sample = rawPopulation.enumerated().filter { $0.offset.isMultiple(of: rawStep) }.prefix(rawLimit).map(\.element)
    report["rawPopulationCount"] = rawPopulation.count
    report["rawSampleLimit"] = rawLimit
    for (ext, limit) in [("jpg", 96), ("gif", 16), ("mp4", 16)] {
      let candidates = first.filter { $0.fileExtension == ext }
      let step = max(1, candidates.count / limit)
      sample += candidates.enumerated().filter { $0.offset.isMultiple(of: step) }.prefix(limit).map(\.element)
    }
    let metadataSources = Array(sample.filter { $0.fileExtension == "dng" }.prefix(8))
      + Array(sample.filter { $0.fileExtension == "jpg" }.prefix(8))
    let headers = ImagePipeline()
    let headerBegin = ProcessInfo.processInfo.systemUptime
    var originals: [ImageMetadata] = []
    for asset in metadataSources { originals.append(try await headers.metadata(for: asset.url)) }
    let coldHeaderSeconds = ProcessInfo.processInfo.systemUptime - headerBegin
    let headerReturn = ProcessInfo.processInfo.systemUptime
    for _ in 0..<3 {
      for (asset, metadata) in zip(metadataSources.reversed(), originals.reversed()) {
        #expect(try await headers.metadata(for: asset.url) == metadata)
      }
    }
    let headerState = await headers.metadataCacheSnapshot()
    #expect(headerState.hits == UInt64(metadataSources.count * 3))
    #expect(headerState.bytes <= headerState.limit && headerState.entries <= 64)
    report["metadataReuse"] = ["sampleCount":metadataSources.count, "firstPassSeconds":coldHeaderSeconds,
      "threeReturnPassesSeconds":ProcessInfo.processInfo.systemUptime - headerReturn,
      "headerRequests":headerState.reads, "cacheHits":headerState.hits,
      "accountedBytes":headerState.bytes, "byteLimit":headerState.limit] as [String: Any]
    let sampleVersions = sample.map { ImageFileVersion(url: $0.url) }
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("ExternalThumbnails.\(UUID())")
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let disk = ThumbnailDiskCache(directory: temporary)
    let pipeline = ThumbnailPipeline(diskCache: disk)
    var failures = 0, hits = 0
    var unsupportedVideos: Set<URL> = []
    let decodeStart = ProcessInfo.processInfo.systemUptime
    for (index, asset) in sample.enumerated() {
      do {
        let image = try await pipeline.browsingThumbnail(for: asset, maxPixelSize: 512)
        #expect(image.width > 0 && image.height > 0 && max(image.width,image.height) <= 512)
      } catch {
        if asset.isVideo, (try? await AVURLAsset(url: asset.url).load(.isPlayable)) == false {
          unsupportedVideos.insert(asset.url)
        } else { failures += 1 }
      }
      if index.isMultiple(of: 32) { log("thumbnails", ["completed":index+1,"total":sample.count,"failures":failures]) }
    }
    report["sampleThumbnailWallSeconds"] = ProcessInfo.processInfo.systemUptime - decodeStart
    report["sampleExtensions"] = Dictionary(grouping: sample, by: \.fileExtension).mapValues(\.count)
    report["sampleDecodeFailures"] = failures
    report["sampleNativeUnsupportedVideoCount"] = unsupportedVideos.count
    report["unsupportedVideoScope"] = "production_poster_failure_and_independent_AVURLAsset_isPlayable_false_never_counted_as_decoded"
    await pipeline.purgeCache()
    let returnStart = ProcessInfo.processInfo.systemUptime
    let decodable = sample.filter { !unsupportedVideos.contains($0.url) }
    for asset in decodable.reversed() {
      if await pipeline.cachedPreview(for: asset, maxPixelSize: 512) != nil { hits += 1 }
    }
    report["sampleReverseCacheWallSeconds"] = ProcessInfo.processInfo.systemUptime - returnStart
    report["sampleReverseCacheHits"] = hits
    #expect(failures == 0)
    #expect(hits == decodable.count, "Reverse traversal after RAM purge must use stored bitmaps for every decodable sample")
    #expect(sampleVersions == sample.map { ImageFileVersion(url: $0.url) })
    let final = try await ImageLibrary().scan(folder: source, includesVideos: true)
    let unchanged = final == first
    #expect(unchanged, "Whole source metadata must remain unchanged")
    report["sourceListingMetadataUnchanged"] = unchanged
    report["sourceIntegrityScope"] = "all_supported_nonhidden_regular_entries_size_dates_identity_before_after_plus_sample_file_versions_no_content_hash"
    report["orderedMembershipSHA256"] = SHA256.hash(data: Data(first.map { $0.url.absoluteString }.joined(separator:"\n").utf8))
      .map { String(format:"%02x",$0) }.joined()
    let memory = await pipeline.cacheSnapshot(), diskState = await disk.snapshot()
    #expect(memory.byteCount <= memory.byteLimit)
    report["thumbnailMemoryBytes"] = memory.byteCount
    report["thumbnailMemoryLimit"] = memory.byteLimit
    report["thumbnailDiskBytes"] = diskState.byteCount
    report["thumbnailDiskWrites"] = diskState.writes
    report["thumbnailDiskWrittenBytes"] = diskState.writtenBytes
    report["duplicateThumbnailWritesAvoided"] = diskState.duplicateWritesAvoided
    report["status"] = equivalent && identitiesEquivalent && failures == 0 && hits == decodable.count && unchanged ? "completed" : "failed"
    try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted,.sortedKeys])
      .write(to: output.appendingPathComponent("corpus-report.json"), options: .atomic)
    log("complete", ["count":first.count,"sample":sample.count,"failures":failures,"unsupportedVideos":unsupportedVideos.count,"cacheHits":hits,"metadataUnchanged":unchanged])
  }

  private static func cpuSeconds() -> Double {
    var usage = rusage(); getrusage(RUSAGE_SELF,&usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
      + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
  }
}
