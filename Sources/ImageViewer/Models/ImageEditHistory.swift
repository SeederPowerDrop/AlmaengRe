import Foundation

/// Only adjustment values are retained; history never retains decoded pixels.
struct ImageEditHistory {
  struct Entry {
    var asset: ImageAsset
    var undo: [ImageAdjustments] = []
    var redo: [ImageAdjustments] = []
    var saved = ImageAdjustments.identity
  }
  private(set) var entries: [URL: Entry] = [:]
  // Navigation should only inspect outstanding edits, even after thousands of saved copies.
  private(set) var dirtyURLs: Set<URL> = []
  var firstDirtyAsset: ImageAsset? {
    guard let url = dirtyURLs.min(by: { $0.path < $1.path }) else { return nil }
    return entries[url]?.asset
  }

  private mutating func update(_ entry: Entry, current: ImageAdjustments) {
    let url = entry.asset.url
    entries[url] = entry
    if current == entry.saved { dirtyURLs.remove(url) }
    else { dirtyURLs.insert(url) }
  }

  private var gestureURL: URL?
  private var recordedGesture = false

  mutating func beginGesture(_ url: URL?) { gestureURL = url; recordedGesture = false }
  mutating func endGesture() { gestureURL = nil; recordedGesture = false }

  mutating func record(_ asset: ImageAsset, before: ImageAdjustments, after: ImageAdjustments) {
    guard before != after else { return }
    var entry = entries[asset.url] ?? Entry(asset: asset)
    entry.asset = asset
    if gestureURL != asset.url || !recordedGesture {
      entry.undo.append(before)
      if entry.undo.count > 50 { entry.undo.removeFirst(entry.undo.count - 50) }
    }
    if gestureURL == asset.url { recordedGesture = true }
    entry.redo.removeAll()
    update(entry, current: after)
  }

  mutating func undo(_ asset: ImageAsset, current: ImageAdjustments) -> ImageAdjustments? {
    endGesture()
    guard var entry = entries[asset.url], let value = entry.undo.popLast() else { return nil }
    entry.redo.append(current)
    update(entry, current: value)
    return value
  }

  mutating func redo(_ asset: ImageAsset, current: ImageAdjustments) -> ImageAdjustments? {
    endGesture()
    guard var entry = entries[asset.url], let value = entry.redo.popLast() else { return nil }
    entry.undo.append(current)
    update(entry, current: value)
    return value
  }

  mutating func markSaved(_ asset: ImageAsset, value: ImageAdjustments, replacedOriginal: Bool) {
    endGesture()
    if replacedOriginal { remove(asset.url) }
    else {
      var entry = entries[asset.url] ?? Entry(asset: asset)
      entry.saved = value
      update(entry, current: value)
    }
  }

  mutating func discard(_ asset: ImageAsset) -> ImageAdjustments {
    endGesture()
    guard var entry = entries[asset.url] else { return .identity }
    entry.undo.removeAll(); entry.redo.removeAll()
    if entry.saved == .identity { remove(asset.url) }
    else { update(entry, current: entry.saved) }
    return entry.saved
  }

  mutating func remove(_ url: URL) {
    dirtyURLs.remove(url)
    entries.removeValue(forKey: url)
  }

  mutating func remap(_ mapping: [URL: URL]) {
    endGesture()
    let prior = entries
    let previouslyDirty = dirtyURLs
    for source in mapping.keys { remove(source) }
    for (source, destination) in mapping {
      guard var entry = prior[source] else { continue }
      entry.asset = entry.asset.replacingURL(destination)
      entries[destination] = entry
      if previouslyDirty.contains(source) { dirtyURLs.insert(destination) }
      else { dirtyURLs.remove(destination) }
    }
  }

}

struct UnsavedImageEdits: Identifiable {
  let id = UUID()
  let asset: ImageAsset
}

enum UnsavedEditDecision { case save, discard, cancel }
