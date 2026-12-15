#if PHOTO_QUEUE_TESTS
import Foundation

@main
@MainActor
struct PhotoUploadLedgerTests {
  static func main() throws {
    processingRetry()
    processingReceipt()
    let name = "PhotoUploadLedgerTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    let ledger = PhotoUploadLedger(defaults: defaults)
    let entry = PhotoUploadEntry(id: "first.heic", width: 3024, height: 4032,
      byteCount: 1_300_000, savedAt: Date(), capturedAt: nil, phase: .saved)
    ledger.register(entry)
    ledger.register(entry)
    precondition(ledger.entries.count == 1 && ledger.pendingCount == 0)
    ledger.enqueue(entry.id)
    ledger.mark(entry.id, phase: .uploading)
    ledger.recordUploadProgress(entry.id, fraction: 0.42)
    ledger.setPausedForPreviews(entry.id, paused: true)
    precondition(ledger.entries[0].originalUploadPausedForPreviews == true)
    precondition(ledger.entries[0].originalUploadProgress == 0.42)
    let restored = PhotoUploadLedger(defaults: defaults)
    precondition(restored.next?.phase == .waiting && restored.pendingCount == 1)
    precondition(restored.entries[0].originalUploadPausedForPreviews == nil)
    restored.setPausedForPreviews(entry.id, paused: true)
    precondition(restored.entries[0].originalUploadPausedForPreviews == nil)
    restored.mark(entry.id, phase: .failed, error: "Offline")
    precondition(restored.entries[0].error == "Offline" && restored.pendingCount == 1)
    restored.keepLocal(entry.id)
    precondition(restored.pendingCount == 0 && restored.entries.count == 1)
    restored.enqueue(entry.id)
    restored.mark(entry.id, phase: .sent)
    restored.enqueue(entry.id)
    precondition(restored.pendingCount == 0 && restored.entries[0].serverReceivedAt != nil)
    restored.isPaused = true
    precondition(PhotoUploadLedger(defaults: defaults).isPaused)
    defaults.set(["legacy.heic"], forKey: "capture.pendingUploads")
    let migrated = PhotoUploadLedger(defaults: defaults)
    precondition(migrated.next?.id == "legacy.heic" && migrated.pendingCount == 1)

    let legacyJSON = Data("""
      [{"id":"old.heic","width":3024,"height":4032,"byteCount":123,"savedAt":0,"phase":"sent"}]
      """.utf8)
    let legacy = try JSONDecoder().decode([PhotoUploadEntry].self, from: legacyJSON)[0]
    precondition(legacy.serverSourceID == nil && legacy.serverBaseURL == nil && legacy.previewUploadedAt == nil)
    precondition(legacy.processingStatus == nil && legacy.processingProgress == nil && legacy.itemCount == nil)
    precondition(legacy.processingError == nil)
    precondition(legacy.previewCaptureID == nil && legacy.previewServerURL == nil)
    precondition(legacy.originalUploadPausedForPreviews == nil)

    let paired = PhotoUploadEntry(id: "paired.heic", width: 3024, height: 4032,
      byteCount: 900_000, savedAt: Date(), capturedAt: Date(), phase: .saved,
      previewCaptureID: "pair-uuid")
    ledger.register(paired)
    ledger.markPreviewUploaded(paired.id, serverURL: "https://preview.invalid")
    let pairedRestored = PhotoUploadLedger(defaults: defaults).entries.first { $0.id == paired.id }!
    precondition(pairedRestored.previewCaptureID == "pair-uuid")
    precondition(pairedRestored.previewServerURL == "https://preview.invalid")
    precondition(pairedRestored.previewUploadedAt != nil && pairedRestored.phase == .saved)

    let preview = PhotoUploadEntry(id: "preview.heic", width: 3024, height: 4032,
      byteCount: 1_000_000, savedAt: Date(), capturedAt: Date(), phase: .waiting)
    migrated.register(preview)
    migrated.mark(preview.id, phase: .previewing)
    precondition(migrated.pendingCount == 2)
    precondition(defaults.stringArray(forKey: "capture.pendingUploads")?.contains(preview.id) == true)
    migrated.enqueue(preview.id)
    precondition(migrated.entries.last?.phase == .previewing)
    let interruptedPreview = PhotoUploadLedger(defaults: defaults)
    precondition(interruptedPreview.entries.last?.phase == .waiting)
    migrated.keepLocal(preview.id)
    migrated.markPreviewUploaded(preview.id)
    precondition(migrated.entries.last?.phase == .saved && migrated.pendingCount == 1)
    precondition(migrated.entries.last?.previewUploadedAt != nil)
    migrated.enqueue(preview.id)
    migrated.mark(preview.id, phase: .uploading)
    migrated.recordUploadProgress(preview.id, fraction: 0.5)
    migrated.setPausedForPreviews(preview.id, paused: true)
    migrated.setPausedForPreviews(preview.id, paused: false)
    precondition(migrated.entries.last?.originalUploadPausedForPreviews == false)
    precondition(migrated.entries.last?.originalUploadProgress == 0.5)
    migrated.setPausedForPreviews(preview.id, paused: true)
    migrated.keepLocal(preview.id)
    precondition(migrated.entries.last?.phase == .uploading)
    migrated.markServerReceived(preview.id, sourceID: "source-one", serverBaseURL: "https://first.invalid")
    migrated.setPausedForPreviews(preview.id, paused: true)
    precondition(migrated.entries.last?.originalUploadPausedForPreviews == nil)
    let acknowledgedAt = migrated.entries.last?.serverReceivedAt
    precondition(migrated.entries.last?.processingStatus == "queued" && acknowledgedAt != nil)
    migrated.applyProcessing(preview.id, source: source("wrong-source", status: .complete, progress: 1, itemCount: 99))
    precondition(migrated.entries.last?.processingStatus == "queued")
    migrated.applyProcessing(preview.id, source: source("source-one", status: .processing, progress: 0.4, itemCount: 2))
    precondition(migrated.entries.last?.processingProgress == 0.4 && migrated.entries.last?.itemCount == 2)
    migrated.applyProcessing(preview.id, source: source("source-one", status: .complete, progress: 1, itemCount: 0))
    migrated.applyProcessing(preview.id, source: source("source-one", status: .processing, progress: 0.2, itemCount: 1))
    migrated.markServerReceived(preview.id, sourceID: "source-one", serverBaseURL: "https://first.invalid")
    migrated.keepLocal(preview.id)
    migrated.enqueue(preview.id)
    precondition(migrated.entries.last?.phase == .sent && migrated.entries.last?.processingStatus == "complete")
    precondition(migrated.entries.last?.serverReceivedAt == acknowledgedAt && migrated.entries.last?.itemCount == 0)
    let persisted = PhotoUploadLedger(defaults: defaults).entries.last!
    precondition(persisted.serverSourceID == "source-one" && persisted.serverBaseURL == "https://first.invalid")
    precondition(persisted.previewUploadedAt != nil && persisted.processingStatus == "complete")
    let originalOrder = migrated.entries.map(\.id)
    migrated.applyProcessing(preview.id, source: source("source-one", status: .complete, progress: 0.2, itemCount: 12))
    precondition(migrated.entries.last?.itemCount == 12 && migrated.entries.last?.processingProgress == 1)
    precondition(PhotoUploadLedger(defaults: defaults).entries.last?.itemCount == 12)
    migrated.applyProcessing(preview.id, source: source("wrong-source", status: .complete, progress: 1, itemCount: 99))
    migrated.applyProcessing(preview.id, source: source("source-one", status: .failed, progress: 0, itemCount: 99))
    precondition(migrated.entries.last?.itemCount == 12 && migrated.entries.last?.processingStatus == "complete")
    migrated.applyProcessing(preview.id, source: source("source-one", status: .complete, progress: 1, itemCount: 3))
    precondition(migrated.entries.last?.itemCount == 3 && migrated.entries.map(\.id) == originalOrder)
    precondition(migrated.entries.last?.serverReceivedAt == acknowledgedAt && migrated.entries.last?.previewUploadedAt == persisted.previewUploadedAt)
    migrated.applyProcessing(preview.id, source: source("source-one", status: .complete, progress: 1, itemCount: -1))
    precondition(migrated.entries.last?.itemCount == 0)
    migrated.markServerReceived(preview.id, sourceID: "source-two", serverBaseURL: "https://second.invalid")
    precondition(migrated.entries.last?.processingStatus == "queued" && migrated.entries.last?.itemCount == nil)
    migrated.applyProcessing(preview.id, source: source("source-two", status: .failed, progress: .nan, itemCount: -1))
    precondition(migrated.entries.last?.processingStatus == "failed" && migrated.entries.last?.processingError != nil)
    precondition(migrated.entries.last?.processingProgress == nil && migrated.entries.last?.itemCount == 0)
    migrated.applyProcessing(preview.id, source: source("source-two", status: .processing, progress: 0.1, itemCount: 1))
    precondition(migrated.entries.last?.processingStatus == "failed")
    precondition(PhotoUploadLedger(defaults: defaults).entries.last?.processingError != nil)
    print("Photo upload ledger, processing retry ACK guards, preview recovery, processing persistence and legacy fixtures passed.")
  }

  private static func processingRetry() {
    let suite = "PhotoProcessingRetry.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let ledger = PhotoUploadLedger(defaults: defaults)
    let server = "https://first.invalid"
    ledger.register(PhotoUploadEntry(id: "retry.heic", width: 1, height: 1, byteCount: 1, savedAt: Date(), phase: .saved))
    ledger.markPreviewUploaded("retry.heic", serverURL: server)
    ledger.markServerReceived("retry.heic", sourceID: "photo", serverBaseURL: server)
    ledger.applyProcessing("retry.heic", source: source("photo", status: .failed, progress: 0.4, itemCount: 2))
    let failed = ledger.entries[0]
    let queued = source("photo", status: .queued, progress: .nan, itemCount: -1)
    ledger.applyProcessing("retry.heic", source: queued)
    precondition(ledger.entries[0].processingStatus == "failed")
    precondition(!ledger.applyProcessingRetry("retry.heic", source: queued, serverBaseURL: "https://wrong.invalid"))
    precondition(!ledger.applyProcessingRetry("retry.heic", source: source("wrong", status: .queued, progress: 0, itemCount: 0), serverBaseURL: server))
    for status in [CatalogSource.Status.failed, .complete] {
      precondition(!ledger.applyProcessingRetry("retry.heic", source: source("photo", status: status, progress: 1, itemCount: 99), serverBaseURL: server))
    }
    ledger.mark("retry.heic", phase: .saved)
    precondition(!ledger.applyProcessingRetry("retry.heic", source: queued, serverBaseURL: server))
    ledger.markServerReceived("retry.heic", sourceID: "photo", serverBaseURL: server)
    precondition(ledger.applyProcessingRetry("retry.heic", source: queued, serverBaseURL: server))
    let retried = PhotoUploadLedger(defaults: defaults).entries[0]
    precondition(retried.processingStatus == "queued" && retried.processingProgress == nil && retried.itemCount == 0)
    precondition(retried.processingError == nil && retried.phase == .sent && ledger.pendingCount == 0)
    precondition(retried.id == failed.id && retried.savedAt == failed.savedAt && retried.serverReceivedAt == failed.serverReceivedAt)
    precondition(retried.previewUploadedAt == failed.previewUploadedAt && retried.originalUploadProgress == 1)
    precondition(!ledger.applyProcessingRetry("retry.heic", source: queued, serverBaseURL: server))
    ledger.applyProcessing("retry.heic", source: source("photo", status: .failed, progress: 0, itemCount: 0))
    let processing = source("photo", status: .processing, progress: 0.3, itemCount: 1)
    precondition(ledger.applyProcessingRetry("retry.heic", source: processing, serverBaseURL: server))
    precondition(ledger.entries[0].processingStatus == "processing" && ledger.entries[0].processingProgress == 0.3)
    ledger.applyProcessing("retry.heic", source: source("photo", status: .complete, progress: 1, itemCount: 3))
    precondition(!ledger.applyProcessingRetry("retry.heic", source: queued, serverBaseURL: server))
    precondition(ledger.entries[0].processingStatus == "complete" && ledger.entries[0].itemCount == 3)
  }

  private static func source(_ id: String, status: CatalogSource.Status, progress: Double, itemCount: Int) -> CatalogSource {
    CatalogSource(id: id, filename: "preview.heic", status: status, progress: progress, error: nil,
      createdAt: Date(), processedFrames: 1, itemCount: itemCount)
  }

  private static func processingReceipt() {
    for status in [CatalogSource.Status.queued, .processing, .complete, .failed] {
      let suite = "PhotoProcessingReceipt.\(UUID().uuidString)"
      let defaults = UserDefaults(suiteName: suite)!
      defer { defaults.removePersistentDomain(forName: suite) }
      let ledger = PhotoUploadLedger(defaults: defaults)
      let server = "https://first.invalid"
      ledger.register(PhotoUploadEntry(id: "receipt.heic", width: 1, height: 1, byteCount: 1, savedAt: Date(), phase: .saved))
      ledger.markPreviewUploaded("receipt.heic", serverURL: server)
      ledger.markServerReceived("receipt.heic", sourceID: "photo", serverBaseURL: server)
      ledger.applyProcessing("receipt.heic", source: source("photo", status: .failed, progress: 0.4, itemCount: 2))
      let before = ledger.entries[0]
      let receipt = CatalogSource(id: "photo", filename: "photo.heic", status: status, progress: 0.8,
        error: status == .failed ? "Server sign-in expired. Sign in and retry." : nil,
        createdAt: Date(), processedFrames: 8, itemCount: 12)
      ledger.applyProcessing("receipt.heic", source: receipt)
      precondition(ledger.entries[0].processingStatus == "failed" && ledger.entries[0].processingError == before.processingError)
      precondition(!ledger.syncProcessingReceipt("receipt.heic", source: receipt, serverBaseURL: "https://wrong.invalid"))
      precondition(!ledger.syncProcessingReceipt("receipt.heic", source: source("wrong", status: status, progress: 1, itemCount: 99), serverBaseURL: server))
      ledger.mark("receipt.heic", phase: .saved)
      precondition(!ledger.syncProcessingReceipt("receipt.heic", source: receipt, serverBaseURL: server))
      ledger.markServerReceived("receipt.heic", sourceID: "photo", serverBaseURL: server)
      precondition(ledger.syncProcessingReceipt("receipt.heic", source: receipt, serverBaseURL: server))
      let restored = PhotoUploadLedger(defaults: defaults).entries[0]
      precondition(restored.processingStatus == status.rawValue && restored.phase == .sent)
      precondition(restored.id == before.id && restored.savedAt == before.savedAt && restored.capturedAt == before.capturedAt)
      precondition(restored.previewUploadedAt == before.previewUploadedAt && restored.serverReceivedAt == before.serverReceivedAt)
      precondition(ledger.pendingCount == 0 && restored.originalUploadProgress == 1)
      if status == .failed {
        precondition(restored.processingError == receipt.error && restored.processingProgress == before.processingProgress)
        precondition(restored.itemCount == before.itemCount)
      } else {
        precondition(restored.processingError == nil && restored.processingProgress == 0.8 && restored.itemCount == 12)
        precondition(!ledger.syncProcessingReceipt("receipt.heic", source: source("photo", status: .failed, progress: 0, itemCount: 0), serverBaseURL: server))
      }
    }
  }
}
#endif
