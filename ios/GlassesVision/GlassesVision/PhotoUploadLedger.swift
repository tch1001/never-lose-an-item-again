import Foundation
import Observation

enum PhotoUploadPhase: String, Codable, Sendable {
  case saved
  case waiting
  case previewing
  case uploading
  case failed
  case sent

  var title: String {
    switch self {
    case .saved: return "Saved on iPhone"
    case .waiting: return "Waiting to upload"
    case .previewing: return "Sending preview"
    case .uploading: return "Sending to server"
    case .failed: return "Upload failed · original retained"
    case .sent: return "Server received"
    }
  }
}

struct PhotoUploadEntry: Codable, Identifiable, Sendable {
  let id: String
  var width: Int
  var height: Int
  var byteCount: Int
  var savedAt: Date
  var capturedAt: Date?
  var phase: PhotoUploadPhase
  var error: String?
  var serverReceivedAt: Date?
  var serverSourceID: String? = nil
  var serverBaseURL: String? = nil
  var previewUploadedAt: Date? = nil
  var processingStatus: String? = nil
  var processingProgress: Double? = nil
  var itemCount: Int? = nil
  var processingError: String? = nil
  var previewCaptureID: String? = nil
  var previewServerURL: String? = nil
  var originalUploadProgress: Double? = nil
  var previewUploadProgress: Double? = nil
  var originalUploadPausedForPreviews: Bool? = nil
}

@Observable
@MainActor
final class PhotoUploadLedger {
  private(set) var entries: [PhotoUploadEntry]
  var isPaused: Bool {
    didSet { defaults.set(isPaused, forKey: "capture.uploadsPaused") }
  }
  @ObservationIgnored private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    entries = defaults.data(forKey: "capture.uploadLedger")
      .flatMap { try? JSONDecoder().decode([PhotoUploadEntry].self, from: $0) } ?? []
    isPaused = defaults.bool(forKey: "capture.uploadsPaused")
    for filename in defaults.stringArray(forKey: "capture.pendingUploads") ?? []
      where filename == (filename as NSString).lastPathComponent && !entries.contains(where: { $0.id == filename }) {
      entries.append(PhotoUploadEntry(id: filename, width: 0, height: 0,
        byteCount: 0, savedAt: Date(), capturedAt: nil, phase: .waiting))
    }
    entries = entries.map { entry in
      var restored = entry
      if restored.phase == .uploading || restored.phase == .previewing { restored.phase = .waiting }
      if restored.phase != .sent { restored.originalUploadProgress = nil }
      if restored.previewUploadedAt == nil { restored.previewUploadProgress = nil }
      restored.originalUploadPausedForPreviews = nil
      return restored
    }
    persist()
  }

  var pendingCount: Int { entries.filter { [.waiting, .previewing, .uploading, .failed].contains($0.phase) }.count }
  var next: PhotoUploadEntry? { entries.first { [.waiting, .failed].contains($0.phase) } }

  func register(_ entry: PhotoUploadEntry) {
    if let index = entries.firstIndex(where: { $0.id == entry.id }) {
      if entries[index].width == 0 || entries[index].byteCount == 0 {
        entries[index].width = entry.width
        entries[index].height = entry.height
        entries[index].byteCount = entry.byteCount
        persist()
      }
      return
    }
    entries.append(entry)
    persist()
  }

  func enqueue(_ id: String) {
    update(id) { entry in
      guard entry.phase != .sent && entry.phase != .uploading && entry.phase != .previewing else { return }
      entry.phase = .waiting
      entry.error = nil
      entry.originalUploadProgress = nil
      entry.originalUploadPausedForPreviews = nil
    }
  }

  func mark(_ id: String, phase: PhotoUploadPhase, error: String? = nil) {
    update(id) { entry in
      entry.phase = phase
      entry.error = error
      entry.originalUploadPausedForPreviews = nil
      if phase == .uploading { entry.originalUploadProgress = 0 }
      if phase == .previewing { entry.previewUploadProgress = 0 }
      if phase == .sent { entry.serverReceivedAt = Date() }
    }
  }

  func markPreviewUploaded(_ id: String, serverURL: String? = nil, at date: Date = Date()) {
    update(id) {
      $0.previewUploadedAt = date
      $0.previewServerURL = serverURL
      $0.previewUploadProgress = 1
    }
  }

  func markServerReceived(_ id: String, sourceID: String, serverBaseURL: String) {
    update(id) { entry in
      if entry.serverSourceID != sourceID || entry.serverBaseURL != serverBaseURL {
        entry.processingStatus = CatalogSource.Status.queued.rawValue
        entry.processingProgress = nil
        entry.itemCount = nil
        entry.processingError = nil
      }
      entry.phase = .sent
      entry.error = nil
      entry.serverReceivedAt = entry.serverReceivedAt ?? Date()
      entry.serverSourceID = sourceID
      entry.serverBaseURL = serverBaseURL
      entry.originalUploadProgress = 1
      entry.originalUploadPausedForPreviews = nil
    }
  }

  func setPausedForPreviews(_ id: String, paused: Bool) {
    guard let entry = entries.first(where: { $0.id == id }), entry.phase == .uploading,
      (entry.originalUploadPausedForPreviews == true) != paused else { return }
    update(id) { $0.originalUploadPausedForPreviews = paused }
  }

  func recordUploadProgress(_ id: String, fraction: Double, preview: Bool = false) {
    guard fraction.isFinite, let entry = entries.first(where: { $0.id == id }),
      entry.phase == (preview ? .previewing : .uploading) else { return }
    let value = min(1, max(0, fraction))
    let previous = (preview ? entry.previewUploadProgress : entry.originalUploadProgress) ?? 0
    guard value == 1 || abs(value - previous) >= 0.01 else { return }
    update(id) {
      if preview { $0.previewUploadProgress = value } else { $0.originalUploadProgress = value }
    }
  }

  func applyProcessing(_ id: String, source: CatalogSource) {
    guard let current = entries.first(where: { $0.id == id }), current.phase == .sent,
      current.serverSourceID == source.id else { return }
    if current.processingStatus == CatalogSource.Status.complete.rawValue {
      guard source.status == .complete, current.itemCount != max(0, source.itemCount) else { return }
      update(id) { $0.itemCount = max(0, source.itemCount) }
      return
    }
    update(id) { entry in
      guard entry.phase == .sent, entry.serverSourceID == source.id,
        entry.processingStatus != CatalogSource.Status.complete.rawValue,
        entry.processingStatus != CatalogSource.Status.failed.rawValue else { return }
      entry.processingStatus = source.status.rawValue
      entry.processingProgress = source.progress.isFinite ? min(1, max(0, source.progress)) : nil
      entry.itemCount = max(0, source.itemCount)
      entry.processingError = source.status == .failed
        ? (source.error ?? "The server could not process this photo.") : source.error
    }
  }

  func keepLocal(_ id: String) {
    update(id) { entry in
      guard [.waiting, .saved, .failed, .previewing].contains(entry.phase) else { return }
      entry.phase = .saved
      entry.error = nil
      entry.originalUploadProgress = nil
      entry.originalUploadPausedForPreviews = nil
    }
  }

  @discardableResult
  func applyProcessingRetry(_ id: String, source: CatalogSource, serverBaseURL: String) -> Bool {
    guard source.status.isPending else { return false }
    return syncProcessingReceipt(id, source: source, serverBaseURL: serverBaseURL)
  }

  @discardableResult
  func syncProcessingReceipt(_ id: String, source: CatalogSource, serverBaseURL: String) -> Bool {
    guard let current = entries.first(where: { $0.id == id }), current.phase == .sent,
      current.processingStatus == CatalogSource.Status.failed.rawValue,
      current.serverSourceID == source.id, current.serverBaseURL == serverBaseURL else { return false }
    update(id) {
      if source.status == .failed {
        $0.processingError = source.error ?? "The server could not process this photo."
        return
      }
      $0.processingStatus = source.status.rawValue
      $0.processingProgress = source.progress.isFinite ? min(1, max(0, source.progress)) : nil
      $0.itemCount = max(0, source.itemCount)
      $0.processingError = source.error
    }
    return true
  }

  private func update(_ id: String, change: (inout PhotoUploadEntry) -> Void) {
    guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
    change(&entries[index])
    persist()
  }

  private func persist() {
    if let data = try? JSONEncoder().encode(entries) {
      defaults.set(data, forKey: "capture.uploadLedger")
    }
    defaults.set(entries.filter { [.waiting, .previewing, .uploading, .failed].contains($0.phase) }.map(\.id),
      forKey: "capture.pendingUploads")
  }
}
