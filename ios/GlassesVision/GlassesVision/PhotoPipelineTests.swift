#if PHOTO_PIPELINE_TESTS
import Foundation
import Observation

@main
@MainActor
struct PhotoPipelineTests {
  static func main() async throws {
    previewPlanning()
    try previewAcknowledgements()
    try await keepLocalDuringLookup()
    try await completedSourceRefresh()
    try await cachedPhotoItems()
    try await processingRetry()
    try await processingRetryGuards()
    try await processingRetrySupersedesPoll()
    try await lostProcessingACK()
    try await processingReceipt()
    try await processingReceiptGuards()
    let suite = "PhotoPipelineTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
    let ledger = PhotoUploadLedger(defaults: defaults)
    let model = CameraModel(ledger: ledger, directory: directory)
    let fixture = PhotoPipelineSourceFixture()
    let store = PhotoPipelineStore(model: model, fetchSources: { _ in [] }, fetchSource: { url, sourceID in
      try await fixture.source(at: url, id: sourceID)
    })
    let first = PendingPhotoRequest(id: "first", requestedAt: Date(timeIntervalSince1970: 100))
    let second = PendingPhotoRequest(id: "second", requestedAt: Date(timeIntervalSince1970: 101))
    let failed = PendingPhotoRequest(id: "failed", requestedAt: Date(timeIntervalSince1970: 99), failure: "Camera busy")
    model.pendingPhotoRequests = [failed, first, second]
    model.photoTransferFraction = 0.4
    precondition(store.entries.map(\.id) == ["second", "first", "failed"])
    precondition(store.entries.first { $0.id == first.id }?.progress == nil)
    precondition(store.entries.first { $0.id == second.id }?.progress == nil)
    precondition(store.entries.last?.stage == .failed && store.entries.last?.message == "Camera busy")
    model.pendingPhotoRequests[1].previewURL = directory.appendingPathComponent("quick.jpg")
    model.pendingPhotoRequests[1].note = "Separate preview shot"
    precondition(store.entries.first { $0.id == first.id }?.previewURL?.lastPathComponent == "quick.jpg")
    precondition(store.entries.first { $0.id == first.id }?.stage == .receiving)
    precondition(store.canSkipOriginal(first.id))
    store.keepLocal(first.id)
    precondition(model.pendingPhotoRequests[1].skipOriginalUpload == true)
    precondition(!store.canSkipOriginal(first.id))
    let restored = try JSONDecoder().decode([PendingPhotoRequest].self,
      from: JSONEncoder().encode(model.pendingPhotoRequests))
    precondition(restored[1].previewURL == model.pendingPhotoRequests[1].previewURL)
    precondition(restored[1].skipOriginalUpload == true)
    model.pendingPhotoRequests[1].previewOnly = true
    precondition(!store.entries.contains { $0.id == first.id })
    precondition(!PhotoPipelineStage.previewOnly.isActive)
    model.pendingPhotoRequests[1].previewOnly = nil

    let original = try model.originalPhotoURL("first.heic")
    let originalData = Data([1, 2, 3, 4])
    try originalData.write(to: original)
    ledger.register(entry("first.heic", capturedAt: Date(timeIntervalSince1970: 999)))
    precondition(store.entries.filter { $0.id == first.id }.count == 1)
    precondition(store.entries.map(\.id) == ["second", "first", "failed"])
    precondition(store.entries.first { $0.id == first.id }?.capturedAt == first.requestedAt)
    precondition(store.entries.first { $0.id == first.id }?.originalURL == original)
    precondition(store.entries.first { $0.id == first.id }?.lowResolutionURL?.lastPathComponent == "quick.jpg")
    precondition(store.entries.first { $0.id == first.id }?.previewURL == original)
    let previewDirectory = directory.appendingPathComponent("Previews", isDirectory: true)
    try FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)
    let preview = previewDirectory.appendingPathComponent("first.jpg")
    try Data([5, 6]).write(to: preview)
    precondition(store.entries.first { $0.id == first.id }?.previewURL == preview)
    precondition(store.entries.compactMap(\.previewURL).allSatisfy(\.isFileURL))
    await store.retry(first.id)
    precondition(model.resumeCount == 1 && ledger.entries[0].phase == .waiting)
    ledger.mark("first.heic", phase: .previewing)
    precondition(store.entries.first { $0.id == first.id }?.stage == .preview)
    precondition(PhotoPipelineStage.preview.isActive)
    await store.retry(first.id)
    precondition(model.resumeCount == 1 && ledger.entries[0].phase == .previewing)
    store.keepLocal(first.id)
    ledger.markPreviewUploaded("first.heic")
    precondition(ledger.entries[0].phase == .saved)
    precondition(store.entries.first { $0.id == first.id }?.stage == .keptLocal)
    ledger.enqueue("first.heic")
    ledger.mark("first.heic", phase: .uploading)
    ledger.recordUploadProgress("first.heic", fraction: 0.43)
    ledger.setPausedForPreviews("first.heic", paused: true)
    let paused = store.entries.first { $0.id == first.id }!
    precondition(paused.originalUploadStatus == "Paused for previews")
    precondition(paused.originalUploadProgress == 0.43 && paused.stage == .uploading)
    precondition(store.entries.map(\.id) == ["second", "first", "failed"])
    ledger.setPausedForPreviews("first.heic", paused: false)
    precondition(store.entries.first { $0.id == first.id }?.originalUploadStatus == "Uploading")
    store.keepLocal(first.id)
    precondition(ledger.entries[0].phase == .uploading)
    ledger.mark("first.heic", phase: .sent)
    let uploaded = store.entries.first { $0.id == first.id }!
    precondition(uploaded.stage == .uploaded && !uploaded.stage.isActive && uploaded.itemCount == nil)
    await store.retry(first.id)
    store.keepLocal(first.id)
    precondition(ledger.entries[0].phase == .sent && model.resumeCount == 1 && store.errorMessage != nil)
    await store.retry(failed.id)
    precondition(model.resumeCount == 1 && model.pendingPhotoRequests.count == 3)
    precondition(store.errorMessage?.contains("physical camera button") == true)

    for index in 0..<9 {
      let filename = "poll-\(index).heic"
      ledger.register(entry(filename, capturedAt: Date(timeIntervalSince1970: Double(200 + index))))
      ledger.markServerReceived(filename, sourceID: "source-\(index)",
        serverBaseURL: index.isMultiple(of: 2) ? "https://first.invalid" : "https://second.invalid")
    }
    ledger.register(entry("invalid.heic", capturedAt: nil))
    ledger.markServerReceived("invalid.heic", sourceID: "invalid", serverBaseURL: "not a valid address")
    store.errorMessage = nil
    let refresh = Task { await store.refresh() }
    do {
      try await fixture.waitForFour()
      await store.refresh()
      let initial = await fixture.snapshot()
      precondition(initial.calls.count == 4 && initial.maximumActive == 4)
      ledger.markServerReceived("poll-4.heic", sourceID: "replacement", serverBaseURL: "https://replacement.invalid")
    } catch {
      await fixture.release()
      await refresh.value
      throw error
    }
    await fixture.release()
    await refresh.value
    let completed = await fixture.snapshot()
    precondition(completed.calls.count == 9 && completed.maximumActive == 4)
    precondition(completed.calls.contains("first.invalid/source-0") && completed.calls.contains("second.invalid/source-1"))
    precondition(store.errorMessage == nil)
    let complete = store.entries.first { $0.id == "poll-0" }!
    precondition(complete.stage == .complete && complete.itemCount == 0)
    precondition(complete.sourceID == "source-0" && complete.serverBaseURL?.host == "first.invalid")
    let processingFailure = store.entries.first { $0.id == "poll-1" }!
    precondition(processingFailure.stage == .failed && processingFailure.message == "Detector failed")
    precondition(store.entries.first { $0.id == "poll-2" }?.message?.contains("Could not check processing") == true)
    precondition(store.entries.first { $0.id == "poll-3" }?.message?.contains("different photo") == true)
    precondition(store.entries.first { $0.id == "invalid" }?.message?.contains("valid saved server address") == true)
    let replacement = ledger.entries.first { $0.id == "poll-4.heic" }!
    precondition(replacement.serverSourceID == "replacement" && replacement.processingProgress == nil)
    let active = store.entries.first { $0.id == "poll-5" }!
    precondition(active.stage == .processing && active.progress == 0.6 && active.itemCount == 2)
    await store.retry("poll-1")
    store.keepLocal("poll-1")
    precondition(model.resumeCount == 1 && ledger.entries.first { $0.id == "poll-1.heic" }?.phase == .sent)
    precondition(store.errorMessage?.contains("Use Retry processing instead") == true)
    await store.refresh()
    let repeated = await fixture.snapshot()
    precondition(repeated.calls.count == 16)
    precondition(repeated.calls.filter { $0.hasSuffix("/source-0") }.count == 1)
    precondition(repeated.calls.filter { $0.hasSuffix("/source-1") }.count == 1)
    precondition(repeated.calls.contains("replacement.invalid/replacement"))
    let retainedOriginal = try Data(contentsOf: original)
    precondition(retainedOriginal == originalData)
    precondition(FileManager.default.fileExists(atPath: preview.path))
    precondition(store.entries.map(\.capturedAt) == store.entries.map(\.capturedAt).sorted(by: >))
    print("Photo pipeline fixtures passed: processing-only retries and races, preview planning/ACKs, identity, batched completed counts and cached item refresh.")
  }

  private static func processingRetry() async throws {
    let fixture = ProcessingRetryFixture()
    defer { fixture.cleanup() }
    let ledger = fixture.ledger
    let store = fixture.store
    let initial = ledger.entries[0]
    let cardIDs = store.entries.map(\.id)
    let dates = store.entries.map(\.capturedAt)
    precondition(store.canRetryProcessing(fixture.cardID) && !store.canRetry(fixture.cardID))
    precondition(store.entries.first { $0.id == fixture.cardID }?.message == "Sign in on the server, then retry processing.")
    await fixture.posts.set(catalogSource("photo", count: 0, status: .queued), for: fixture.key)
    await fixture.posts.hold()
    let retry = Task { await store.retryProcessing(fixture.cardID) }
    try await fixture.posts.waitForReads(1)
    precondition(store.isRetryingProcessing(fixture.cardID) && store.isRetryingProcessing("retry.heic"))
    precondition(ledger.entries[0].processingStatus == "failed" && ledger.entries[0].processingError == initial.processingError)
    await store.retryProcessing("retry.heic")
    await store.retryProcessing("retry")
    await store.refresh()
    let posts = await fixture.posts.calls
    let polls = await fixture.polls.calls
    precondition(posts == [fixture.key] && polls.isEmpty)
    precondition(ledger.pendingCount == 0 && fixture.model.resumeCount == 0)
    await fixture.posts.release()
    await retry.value
    precondition(!store.isRetryingProcessing(fixture.cardID) && !store.canRetryProcessing(fixture.cardID))
    precondition(ledger.entries[0].processingStatus == "queued" && ledger.entries[0].processingError == nil)
    precondition(ledger.entries[0].phase == .sent && ledger.entries[0].originalUploadProgress == 1)
    precondition(ledger.entries[0].serverReceivedAt == initial.serverReceivedAt && ledger.entries[0].previewUploadedAt == initial.previewUploadedAt)
    precondition(PhotoUploadLedger(defaults: fixture.defaults).entries[0].processingStatus == "queued")
    await store.retryProcessing(fixture.cardID)
    let afterACK = await fixture.posts.calls
    precondition(afterACK == posts)
    await fixture.polls.set(catalogSource("photo", count: 1, status: .processing), for: fixture.key)
    await store.refresh()
    precondition(ledger.entries[0].processingStatus == "processing")
    await fixture.polls.set(catalogSource("photo", count: 3), for: fixture.key)
    await store.refresh()
    precondition(ledger.entries[0].processingStatus == "complete" && ledger.entries[0].itemCount == 3)
    precondition(!store.canRetryProcessing(fixture.cardID) && store.errorMessage == nil)
    precondition(store.entries.map(\.id) == cardIDs && store.entries.map(\.capturedAt) == dates)
    precondition(fixture.model.resumeCount == 0 && ledger.pendingCount == 0)
  }

  private static func processingRetryGuards() async throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    for scenario in ["offline", "conflict", "notFound", "cancel", "transportCancel", "wrongSource", "wrongStatus",
      "sourceChanged", "serverChanged", "staleError", "phaseChanged", "completed", "processing"] {
      let fixture = ProcessingRetryFixture()
      defer { fixture.cleanup() }
      let ledger = fixture.ledger
      let store = fixture.store
      let response = catalogSource(scenario == "wrongSource" ? "wrong" : "photo", count: 0,
        status: scenario == "wrongStatus" ? .complete : .queued)
      await fixture.posts.set(response, for: fixture.key)
      await fixture.polls.fail(fixture.key)
      if scenario == "offline" || scenario == "staleError" {
        await fixture.posts.fail(fixture.key)
      } else if scenario == "conflict" {
        await fixture.posts.fail(fixture.key, error: CatalogAPIError.server(status: 409, detail: "Only camera photos can be retried."))
      } else if scenario == "notFound" {
        await fixture.posts.fail(fixture.key, error: CatalogAPIError.server(status: 404, detail: "Not Found"))
      } else if scenario == "transportCancel" {
        await fixture.posts.fail(fixture.key, error: URLError(.cancelled))
      }
      await fixture.posts.hold()
      let retry = Task { await store.retryProcessing(fixture.cardID) }
      try await fixture.posts.waitForReads(1)
      switch scenario {
      case "cancel": retry.cancel()
      case "sourceChanged", "staleError":
        ledger.markServerReceived("retry.heic", sourceID: "replacement", serverBaseURL: fixture.server)
        ledger.applyProcessing("retry.heic", source: catalogSource("replacement", count: 7, status: .failed))
      case "serverChanged":
        ledger.markServerReceived("retry.heic", sourceID: "photo", serverBaseURL: "https://other.invalid")
        ledger.applyProcessing("retry.heic", source: catalogSource("photo", count: 7, status: .failed))
      case "phaseChanged": ledger.mark("retry.heic", phase: .saved)
      case "completed", "processing":
        ledger.applyProcessingRetry("retry.heic", source: catalogSource("photo", count: 1, status: .processing), serverBaseURL: fixture.server)
        if scenario == "completed" { ledger.applyProcessing("retry.heic", source: catalogSource("photo", count: 7)) }
      default: break
      }
      let beforeResponse = try encoder.encode(ledger.entries)
      await fixture.posts.release()
      await retry.value
      let afterResponse = try encoder.encode(ledger.entries)
      precondition(beforeResponse == afterResponse, "Retry must not mutate ledger for \(scenario)")
      precondition(!store.isRetryingProcessing(fixture.cardID) && fixture.model.resumeCount == 0)
      let receiptCalls = await fixture.polls.calls
      precondition(receiptCalls.count == (["offline", "conflict"].contains(scenario) ? 1 : 0))
      switch scenario {
      case "offline": precondition(store.errorMessage?.contains("Tailscale") == true)
      case "conflict": precondition(store.errorMessage?.contains("Only camera photos can be retried.") == true)
      case "notFound": precondition(store.errorMessage?.contains("server is up to date") == true)
      case "wrongSource": precondition(store.errorMessage?.contains("different photo") == true)
      case "wrongStatus": precondition(store.errorMessage?.contains("did not confirm") == true)
      default: precondition(store.errorMessage == nil)
      }
      if ["cancel", "transportCancel", "offline", "conflict", "notFound"].contains(scenario) {
        precondition(store.canRetryProcessing(fixture.cardID))
        await fixture.posts.set(catalogSource("photo", count: 1, status: .processing), for: fixture.key)
        await store.retryProcessing(fixture.cardID)
        precondition(ledger.entries[0].processingStatus == "processing" && store.errorMessage == nil)
        let calls = await fixture.posts.calls
        precondition(calls.count == 2)
      }
    }
    for scenario in ["preCancelled", "uploadFailure", "invalidServer", "missingSource"] {
      let fixture = ProcessingRetryFixture()
      defer { fixture.cleanup() }
      switch scenario {
      case "uploadFailure": fixture.ledger.mark("retry.heic", phase: .failed)
      case "invalidServer": fixture.ledger.markServerReceived("retry.heic", sourceID: "photo", serverBaseURL: "not a valid server")
      case "missingSource": fixture.ledger.markServerReceived("retry.heic", sourceID: "", serverBaseURL: fixture.server)
      default: break
      }
      if scenario == "invalidServer" || scenario == "missingSource" {
        fixture.ledger.applyProcessing("retry.heic", source: catalogSource(scenario == "missingSource" ? "" : "photo", count: 0, status: .failed))
      }
      let before = try encoder.encode(fixture.ledger.entries)
      let task = Task {
        if scenario == "preCancelled" { withUnsafeCurrentTask { $0?.cancel() } }
        await fixture.store.retryProcessing(fixture.cardID)
      }
      await task.value
      let calls = await fixture.posts.calls
      let after = try encoder.encode(fixture.ledger.entries)
      precondition(calls.isEmpty && before == after && fixture.model.resumeCount == 0)
    }
  }

  private static func processingRetrySupersedesPoll() async throws {
    for pollFails in [false, true] {
      let fixture = ProcessingRetryFixture()
      defer { fixture.cleanup() }
      let queued = catalogSource("photo", count: 0, status: .queued)
      fixture.ledger.applyProcessingRetry("retry.heic", source: queued, serverBaseURL: fixture.server)
      await fixture.polls.set(catalogSource("photo", count: 2, status: .failed), for: fixture.key)
      if pollFails { await fixture.polls.fail(fixture.key) }
      await fixture.polls.hold()
      let poll = Task { await fixture.store.refresh() }
      try await fixture.polls.waitForReads(1)
      fixture.ledger.applyProcessing("retry.heic", source: catalogSource("photo", count: 2, status: .failed))
      await fixture.posts.set(queued, for: fixture.key)
      await fixture.store.retryProcessing(fixture.cardID)
      precondition(fixture.ledger.entries[0].processingStatus == "queued")
      await fixture.polls.release()
      await poll.value
      precondition(fixture.ledger.entries[0].processingStatus == "queued")
      precondition(fixture.store.entries.first { $0.id == fixture.cardID }?.message == nil)
      await fixture.polls.set(catalogSource("photo", count: 3), for: fixture.key)
      await fixture.store.refresh()
      precondition(fixture.ledger.entries[0].processingStatus == "complete" && fixture.model.resumeCount == 0)
    }
  }

  private static func lostProcessingACK() async throws {
    for cancelled in [false, true] {
      let fixture = ProcessingRetryFixture()
      defer { fixture.cleanup() }
      let before = fixture.ledger.entries[0]
      let cardIDs = fixture.store.entries.map(\.id)
      if cancelled {
        await fixture.posts.set(catalogSource("photo", count: 0, status: .queued), for: fixture.key)
        await fixture.posts.hold()
        let retry = Task { await fixture.store.retryProcessing(fixture.cardID) }
        try await fixture.posts.waitForReads(1)
        retry.cancel()
        await fixture.posts.release()
        await retry.value
      } else {
        await fixture.posts.fail(fixture.key, error: URLError(.networkConnectionLost))
        await fixture.polls.fail(fixture.key)
        await fixture.store.retryProcessing(fixture.cardID)
      }
      precondition(fixture.ledger.entries[0].processingStatus == "failed")
      let failedReads = await fixture.polls.calls
      precondition(failedReads.count == (cancelled ? 0 : 1))
      await fixture.posts.fail(fixture.key, error: CatalogAPIError.server(status: 409, detail: "Source is already complete."))
      await fixture.polls.set(catalogSource("photo", count: 7), for: fixture.key)
      await fixture.store.retryProcessing(fixture.cardID)
      let posts = await fixture.posts.calls
      let reads = await fixture.polls.calls
      precondition(posts == [fixture.key, fixture.key] && reads.count == failedReads.count + 1)
      let recovered = PhotoUploadLedger(defaults: fixture.defaults).entries[0]
      precondition(recovered.processingStatus == "complete" && recovered.itemCount == 7 && recovered.processingError == nil)
      precondition(recovered.phase == .sent && recovered.serverReceivedAt == before.serverReceivedAt)
      precondition(recovered.previewUploadedAt == before.previewUploadedAt && fixture.ledger.pendingCount == 0)
      precondition(fixture.model.resumeCount == 0 && fixture.store.errorMessage == nil)
      precondition(fixture.store.entries.map(\.id) == cardIDs && !fixture.store.canRetryProcessing(fixture.cardID))
    }
  }

  private static func processingReceipt() async throws {
    let failures: [(Error, CatalogSource.Status)] = [
      (URLError(.timedOut), .queued),
      (URLError(.networkConnectionLost), .processing),
      (CatalogAPIError.server(status: 409, detail: "Already complete"), .complete),
      (CatalogAPIError.server(status: 503, detail: nil), .queued),
      (CatalogAPIError.unexpectedResponse, .processing),
      (URLError(.timedOut), .failed),
    ]
    for (failure, status) in failures {
      let fixture = ProcessingRetryFixture()
      defer { fixture.cleanup() }
      let before = fixture.ledger.entries[0]
      await fixture.posts.fail(fixture.key, error: failure)
      await fixture.polls.set(catalogSource("photo", count: 9, status: status,
        error: status == .failed ? "Sign-in expired; sign in on the server." : nil), for: fixture.key)
      await fixture.polls.hold()
      let retry = Task { await fixture.store.retryProcessing(fixture.cardID) }
      try await fixture.polls.waitForReads(1)
      precondition(fixture.store.isRetryingProcessing(fixture.cardID))
      precondition(fixture.ledger.entries[0].processingStatus == "failed")
      await fixture.store.retryProcessing("retry.heic")
      await fixture.store.refresh()
      let posts = await fixture.posts.calls
      let reads = await fixture.polls.calls
      precondition(posts == [fixture.key] && reads == [fixture.key])
      await fixture.polls.release()
      await retry.value
      let recovered = fixture.ledger.entries[0]
      precondition(recovered.processingStatus == status.rawValue && recovered.phase == .sent)
      precondition(!fixture.store.isRetryingProcessing(fixture.cardID) && fixture.model.resumeCount == 0)
      let finalPosts = await fixture.posts.calls
      let finalReads = await fixture.polls.calls
      precondition(finalPosts == posts && finalReads == reads)
      if status == .failed {
        precondition(recovered.itemCount == before.itemCount && recovered.processingProgress == before.processingProgress)
        precondition(recovered.processingError == "Sign-in expired; sign in on the server.")
        precondition(fixture.store.entries.first { $0.id == fixture.cardID }?.message == recovered.processingError)
        precondition(fixture.store.canRetryProcessing(fixture.cardID))
      } else {
        precondition(recovered.itemCount == 9 && recovered.processingError == nil && fixture.store.errorMessage == nil)
      }
    }
  }

  private static func processingReceiptGuards() async throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    for scenario in ["cancel", "transportCancel", "sourceChanged", "serverChanged", "phaseChanged",
      "advanced", "staleError", "wrongSource", "readFailure"] {
      let fixture = ProcessingRetryFixture()
      defer { fixture.cleanup() }
      await fixture.posts.fail(fixture.key, error: CatalogAPIError.server(status: 409, detail: "Already complete"))
      await fixture.polls.set(catalogSource(scenario == "wrongSource" ? "wrong" : "photo", count: 9), for: fixture.key)
      if ["staleError", "readFailure"].contains(scenario) { await fixture.polls.fail(fixture.key) }
      if scenario == "transportCancel" { await fixture.polls.fail(fixture.key, error: URLError(.cancelled)) }
      await fixture.polls.hold()
      let retry = Task { await fixture.store.retryProcessing(fixture.cardID) }
      try await fixture.polls.waitForReads(1)
      switch scenario {
      case "cancel": retry.cancel()
      case "sourceChanged", "staleError":
        fixture.ledger.markServerReceived("retry.heic", sourceID: "replacement", serverBaseURL: fixture.server)
        fixture.ledger.applyProcessing("retry.heic", source: catalogSource("replacement", count: 7, status: .failed))
      case "serverChanged":
        fixture.ledger.markServerReceived("retry.heic", sourceID: "photo", serverBaseURL: "https://other.invalid")
        fixture.ledger.applyProcessing("retry.heic", source: catalogSource("photo", count: 7, status: .failed))
      case "phaseChanged": fixture.ledger.mark("retry.heic", phase: .saved)
      case "advanced":
        fixture.ledger.syncProcessingReceipt("retry.heic", source: catalogSource("photo", count: 2), serverBaseURL: fixture.server)
      default: break
      }
      let before = try encoder.encode(fixture.ledger.entries)
      await fixture.polls.release()
      await retry.value
      let after = try encoder.encode(fixture.ledger.entries)
      precondition(before == after, "Receipt must not mutate ledger for \(scenario)")
      precondition(!fixture.store.isRetryingProcessing(fixture.cardID) && fixture.model.resumeCount == 0)
      let posts = await fixture.posts.calls
      let reads = await fixture.polls.calls
      precondition(posts == [fixture.key] && reads == [fixture.key])
      switch scenario {
      case "wrongSource": precondition(fixture.store.errorMessage?.contains("different photo") == true)
      case "readFailure": precondition(fixture.store.errorMessage?.contains("Server status could not be confirmed") == true)
      default: precondition(fixture.store.errorMessage == nil)
      }
    }
  }

  @MainActor
  private final class ProcessingRetryFixture {
    let suite: String
    let defaults: UserDefaults
    let ledger: PhotoUploadLedger
    let model: CameraModel
    let store: PhotoPipelineStore
    let posts: PhotoCatalogReadFixture<CatalogSource>
    let polls: PhotoCatalogReadFixture<CatalogSource>
    let server = "https://first.invalid"
    let cardID = "8FF11C3F-8804-493D-9F8A-A45C35A4E532"
    var key: String { server + "/photo" }

    init() {
      let suite = "ProcessingRetryFixture.\(UUID().uuidString)"
      let defaults = UserDefaults(suiteName: suite)!
      let ledger = PhotoUploadLedger(defaults: defaults)
      let model = CameraModel(ledger: ledger, directory: URL(fileURLWithPath: "/unused"))
      let posts = PhotoCatalogReadFixture<CatalogSource>()
      let polls = PhotoCatalogReadFixture<CatalogSource>()
      self.suite = suite
      self.defaults = defaults
      self.ledger = ledger
      self.model = model
      self.posts = posts
      self.polls = polls
      store = PhotoPipelineStore(model: model, fetchSources: { _ in [] }, retrySource: { url, sourceID in
        try await posts.load(url.absoluteString + "/" + sourceID)
      }, fetchSource: { url, sourceID in
        try await polls.load(url.absoluteString + "/" + sourceID)
      })
      ledger.register(entry("retry.heic", capturedAt: Date(timeIntervalSince1970: 100)))
      ledger.markPreviewUploaded("retry.heic", serverURL: server)
      ledger.markServerReceived("retry.heic", sourceID: "photo", serverBaseURL: server)
      ledger.applyProcessing("retry.heic", source: catalogSource("photo", count: 2, status: .failed,
        error: "Sign in on the server, then retry processing."))
      var card = PendingPhotoRequest(id: cardID, requestedAt: Date(timeIntervalSince1970: 100))
      card.originalFilename = "retry.heic"
      card.order = 1
      var other = PendingPhotoRequest(id: "other", requestedAt: Date(timeIntervalSince1970: 101))
      other.order = 2
      model.pendingPhotoRequests = [card, other]
    }

    func cleanup() { defaults.removePersistentDomain(forName: suite) }
  }

  private static func completedSourceRefresh() async throws {
    let suite = "CompletedSourceRefresh.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let ledger = PhotoUploadLedger(defaults: defaults)
    let model = CameraModel(ledger: ledger, directory: URL(fileURLWithPath: "/unused"))
    let firstServer = "https://first.invalid"
    let secondServer = "https://second.invalid"
    for index in 0..<42 {
      let filename = "completed-\(index).heic"
      let sourceID = "source-\(index == 41 ? 0 : index)"
      ledger.register(entry(filename, capturedAt: Date(timeIntervalSince1970: Double(index))))
      ledger.markServerReceived(filename, sourceID: sourceID, serverBaseURL: index == 41 ? secondServer : firstServer)
      ledger.applyProcessing(filename, source: catalogSource(sourceID, count: 0))
      var card = PendingPhotoRequest(id: "paired-\(index)", requestedAt: Date(timeIntervalSince1970: Double(index)))
      card.originalFilename = filename
      card.order = index
      model.pendingPhotoRequests.append(card)
    }
    let fixture = PhotoCatalogReadFixture<[CatalogSource]>()
    let clock = PhotoPipelineTestClock()
    let store = PhotoPipelineStore(model: model, fetchSources: { url in
      try await fixture.load(url.absoluteString)
    }, now: { clock.now }, fetchSource: { _, _ in
      preconditionFailure("Completed sources must not be polled individually")
    })
    let originalIDs = store.entries.map(\.id)
    let originalDates = store.entries.map(\.capturedAt)
    let originalLedgerIDs = ledger.entries.map(\.id)
    let receivedAt = ledger.entries[0].serverReceivedAt
    let imported = (0..<41).filter { $0 != 2 }.map { index in
      catalogSource("source-\(index)", count: index == 0 ? 12 : 9,
        status: index == 3 ? .processing : (index == 4 ? .failed : .complete))
    }
    await fixture.set(imported, for: firstServer)
    await fixture.set([catalogSource("source-0", count: 3)], for: secondServer)
    await store.refresh()
    let firstCalls = await fixture.calls
    precondition(firstCalls.count == 2 && Set(firstCalls) == [firstServer, secondServer])
    precondition(ledger.entries[0].itemCount == 12 && ledger.entries[1].itemCount == 9)
    precondition(ledger.entries[41].itemCount == 3)
    precondition([2, 3, 4].allSatisfy { ledger.entries[$0].itemCount == 0 })
    precondition(ledger.entries.allSatisfy { $0.processingStatus == "complete" && $0.phase == .sent })
    for _ in 0..<10 { await store.refresh() }
    clock.advance(59)
    await store.refresh()
    let throttledCalls = await fixture.calls
    precondition(throttledCalls.count == 2)
    await fixture.set([catalogSource("source-0", count: 4)], for: firstServer)
    clock.advance(1)
    await store.refresh()
    let timedCalls = await fixture.calls
    precondition(timedCalls.count == 4 && ledger.entries[0].itemCount == 4)
    await fixture.set([catalogSource("source-0", count: 6)], for: firstServer)
    await store.refresh(forceCompleted: true)
    let forcedCalls = await fixture.calls
    precondition(forcedCalls.count == 6 && ledger.entries[0].itemCount == 6)
    await fixture.fail(firstServer)
    await store.refresh(forceCompleted: true)
    await store.refresh()
    let failedCalls = await fixture.calls
    precondition(failedCalls.count == 8 && ledger.entries[0].itemCount == 6 && store.errorMessage == nil)
    precondition(store.entries.allSatisfy { $0.message == nil })
    await fixture.set(imported, for: firstServer)
    await fixture.hold()
    let stale = Task { await store.refresh(forceCompleted: true) }
    try await fixture.waitForReads(2)
    ledger.markServerReceived("completed-0.heic", sourceID: "source-0", serverBaseURL: "https://replacement.invalid")
    ledger.applyProcessing("completed-0.heic", source: catalogSource("source-0", count: 7))
    ledger.markServerReceived("completed-1.heic", sourceID: "replacement", serverBaseURL: firstServer)
    ledger.applyProcessing("completed-1.heic", source: catalogSource("replacement", count: 8))
    await fixture.release()
    await stale.value
    precondition(ledger.entries[0].itemCount == 7 && ledger.entries[1].itemCount == 8)
    await fixture.set([catalogSource("source-0", count: 99)], for: "https://replacement.invalid")
    await fixture.hold()
    let cancelled = Task { await store.refresh(forceCompleted: true) }
    try await fixture.waitForReads(3)
    cancelled.cancel()
    await fixture.release()
    await cancelled.value
    precondition(ledger.entries[0].itemCount == 7)
    let beforeRetry = await fixture.calls.count
    await store.refresh()
    let afterRetry = await fixture.calls.count
    precondition(afterRetry == beforeRetry + 3 && ledger.entries[0].itemCount == 99)
    await fixture.hold()
    let overlapping = Task { await store.refresh(forceCompleted: true) }
    try await fixture.waitForReads(3)
    await store.refresh(forceCompleted: true)
    await fixture.release()
    await overlapping.value
    let beforeCoalesced = await fixture.calls.count
    await store.refresh()
    let afterCoalesced = await fixture.calls.count
    precondition(afterCoalesced == beforeCoalesced + 3)
    precondition(store.entries.map(\.id) == originalIDs && store.entries.map(\.capturedAt) == originalDates)
    precondition(ledger.entries.map(\.id) == originalLedgerIDs && ledger.entries[0].serverReceivedAt == receivedAt)
    precondition(PhotoUploadLedger(defaults: defaults).entries[0].itemCount == 99)
  }

  private static func cachedPhotoItems() async throws {
    let server = URL(string: "https://first.invalid")!
    let fixture = PhotoCatalogReadFixture<CatalogPage>()
    let items = PipelinePhotoItems { _, sourceID in try await fixture.load(sourceID) }
    let original = PhotoPipelineEntry(id: "paired", previewURL: nil, capturedAt: Date(), stage: .complete,
      progress: nil, itemCount: 1, message: nil, sourceID: "source", serverBaseURL: server)
    let imported = PhotoPipelineEntry(id: original.id, previewURL: nil, capturedAt: original.capturedAt, stage: .complete,
      progress: nil, itemCount: 2, message: nil, sourceID: "source", serverBaseURL: server)
    await fixture.set(catalogPage(["old"]), for: "source")
    await fixture.hold()
    let initial = Task { await items.load(original) }
    try await fixture.waitForReads(1)
    precondition(items.itemCount(for: original) == 1 && items.snapshot(for: original)?.isLoading == true)
    await fixture.release()
    await initial.value
    await items.load(original)
    let cachedCalls = await fixture.calls.count
    precondition(cachedCalls == 1 && items.snapshot(for: original)?.items?.map(\.id) == ["old"])
    await fixture.set(catalogPage(["second", "first"]), for: "source")
    await fixture.hold()
    let refresh = Task { await items.load(imported) }
    try await fixture.waitForReads(1)
    precondition(items.itemCount(for: imported) == 2)
    precondition(items.snapshot(for: imported)?.items?.map(\.id) == ["old"])
    await fixture.release()
    await refresh.value
    precondition(items.snapshot(for: imported)?.items?.map(\.id) == ["first", "second"])
    await fixture.set(catalogPage(["new-a", "new-b"]), for: "source")
    await items.load(imported, force: true)
    precondition(items.snapshot(for: imported)?.items?.map(\.id) == ["new-a", "new-b"])
    await fixture.set(catalogPage(["stale"]), for: "source")
    await fixture.hold()
    let stale = Task { await items.load(imported, force: true) }
    try await fixture.waitForReads(1)
    items.invalidate(serverBaseURL: server)
    precondition(items.revision == 1 && items.itemCount(for: imported) == 2)
    precondition(items.snapshot(for: imported)?.items?.map(\.id) == ["new-a", "new-b"])
    await fixture.release()
    await stale.value
    precondition(items.snapshot(for: imported)?.items?.map(\.id) == ["new-a", "new-b"])
    precondition(items.snapshot(for: imported)?.loadedAt == nil && items.snapshot(for: imported)?.isLoading == false)
    await fixture.fail("source")
    await items.load(imported)
    precondition(items.itemCount(for: imported) == 2 && items.snapshot(for: imported)?.error != nil)
    precondition(items.snapshot(for: imported)?.items?.map(\.id) == ["new-a", "new-b"])
    await fixture.set(catalogPage([]), for: "source")
    await items.load(imported)
    precondition(items.itemCount(for: imported) == 0 && items.snapshot(for: imported)?.error == nil)
    var otherServer = imported
    otherServer.serverBaseURL = URL(string: "https://second.invalid")!
    precondition(items.snapshot(for: otherServer) == nil && items.itemCount(for: otherServer) == 2)
  }

  private static func catalogSource(_ id: String, count: Int,
    status: CatalogSource.Status = .complete, error: String? = nil) -> CatalogSource {
    CatalogSource(id: id, filename: "photo.heic", status: status, progress: 1, error: error,
      createdAt: Date(timeIntervalSince1970: 0), processedFrames: 1, itemCount: count)
  }

  private static func catalogPage(_ ids: [String]) -> CatalogPage {
    CatalogPage(items: ids.map {
      CatalogItem(id: $0, name: $0, suggestedName: $0, category: "Tools", reviewed: false,
        thumbnailUrl: "/media/\($0).png", firstSeen: Date(), lastSeen: Date(), sightingCount: 1,
        timestampProvenance: "exif_assumed_asia_singapore")
    }, categories: ["Tools"], total: ids.count)
  }

  private static func previewPlanning() {
    let serverURL = "https://first.invalid"
    var paired = PendingPhotoRequest(id: "8FF11C3F-8804-493D-9F8A-A45C35A4E532", requestedAt: Date())
    paired.originalFilename = "paired.heic"
    paired.previewURL = URL(fileURLWithPath: "/quick/paired.jpg")
    paired.dualShot = true
    var missingLow = PendingPhotoRequest(id: "missing-low", requestedAt: Date())
    missingLow.originalFilename = "missing-low.heic"
    missingLow.dualShot = true
    var legacy = PendingPhotoRequest(id: "legacy", requestedAt: Date())
    legacy.originalFilename = "legacy.heic"
    legacy.previewURL = URL(fileURLWithPath: "/quick/legacy.jpg")
    var imported = PendingPhotoRequest(id: "imported", requestedAt: Date())
    imported.originalFilename = "imported.heic"
    var kept = PendingPhotoRequest(id: "kept", requestedAt: Date())
    kept.originalFilename = "kept.heic"
    kept.previewURL = URL(fileURLWithPath: "/quick/kept.jpg")
    kept.skipOriginalUpload = true
    let cards = [paired, missingLow, legacy, imported, kept]
    let originals = [
      PhotoUploadEntry(id: "paired.heic", width: 1, height: 1, byteCount: 1, savedAt: Date(),
        phase: .waiting, previewCaptureID: paired.id),
      PhotoUploadEntry(id: "missing-low.heic", width: 1, height: 1, byteCount: 1, savedAt: Date(),
        phase: .waiting, previewCaptureID: missingLow.id),
      PhotoUploadEntry(id: "legacy.heic", width: 1, height: 1, byteCount: 1, savedAt: Date(), phase: .failed),
      PhotoUploadEntry(id: "imported.heic", width: 1, height: 1, byteCount: 1, savedAt: Date(), phase: .waiting),
      PhotoUploadEntry(id: "single-shot.heic", width: 1, height: 1, byteCount: 1, savedAt: Date(), phase: .waiting),
      PhotoUploadEntry(id: "kept.heic", width: 1, height: 1, byteCount: 1, savedAt: Date(), phase: .saved),
      PhotoUploadEntry(id: "unqueued.heic", width: 1, height: 1, byteCount: 1, savedAt: Date(), phase: .saved),
    ]
    let plans = PhotoPreviewUploads.plans(cards: cards, originals: originals,
      serverURL: serverURL, includeUnqueuedPreviews: true)
    precondition(Set(plans.map(\.captureID)) == [paired.id, "legacy.heic", "imported.heic", "single-shot.heic", "kept.heic"])
    precondition(plans.count == Set(plans.map(\.captureID)).count)
    precondition(plans.first { $0.captureID == paired.id }?.source == .preview(paired.previewURL!))
    precondition(plans.first { $0.captureID == "legacy.heic" }?.source == .preview(legacy.previewURL!))
    precondition(plans.first { $0.captureID == "imported.heic" }?.source == .original("imported.heic"))
    precondition(plans.first { $0.captureID == "single-shot.heic" }?.source == .original("single-shot.heic"))
    precondition(!plans.contains { $0.captureID == missingLow.id || $0.captureID == "unqueued.heic" })
    precondition(!PhotoPreviewUploads.canStartOriginal(originals[5], uploadsPaused: false))
    let manual = PhotoPreviewUploads.plans(cards: cards, originals: originals,
      serverURL: serverURL, includeUnqueuedPreviews: false)
    precondition(Set(manual.map(\.captureID)) == [paired.id, "legacy.heic", "imported.heic", "single-shot.heic"])

    let scheduler = PhotoUploadPriorityScheduler()
    let task = PlannedOriginalTask()
    let original = scheduler.registerOriginal(task)
    let reservations = plans.map { _ in scheduler.reservePreview() }
    precondition(task.calls == ["resume", "suspend"] && original.isPaused)
    for reservation in reservations.dropLast() { reservation.release() }
    precondition(original.isPaused && task.calls == ["resume", "suspend"])
    reservations.last?.release()
    precondition(!original.isPaused && task.calls == ["resume", "suspend", "resume"])
    original.finish()
  }

  private static func previewAcknowledgements() throws {
    let suite = "PhotoPreviewAcknowledgements.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let ledger = PhotoUploadLedger(defaults: defaults)
    let firstServer = "https://first.invalid"
    let secondServer = "https://second.invalid"
    var legacy = PendingPhotoRequest(id: "legacy", requestedAt: Date())
    legacy.originalFilename = "legacy.heic"
    legacy.previewURL = URL(fileURLWithPath: "/quick/legacy.jpg")
    legacy.previewUploadError = "Early preview failed"
    var paired = PendingPhotoRequest(id: "8FF11C3F-8804-493D-9F8A-A45C35A4E532", requestedAt: Date())
    paired.originalFilename = "paired.heic"
    paired.previewURL = URL(fileURLWithPath: "/quick/paired.jpg")
    paired.skipOriginalUpload = true
    var cards = [legacy, paired]
    ledger.register(PhotoUploadEntry(id: "legacy.heic", width: 1, height: 1, byteCount: 1,
      savedAt: Date(), phase: .waiting))
    ledger.register(PhotoUploadEntry(id: "paired.heic", width: 1, height: 1, byteCount: 1,
      savedAt: Date(), phase: .saved, previewCaptureID: paired.id))
    let receivedAt = Date(timeIntervalSince1970: 1234)
    PhotoPreviewUploads.acknowledge("legacy.heic", serverURL: firstServer, at: receivedAt,
      cards: &cards, ledger: ledger)
    precondition(cards[0].previewUploadedAt == receivedAt && cards[0].previewUploadError == nil)
    precondition(cards[0].previewUploadProgress == 1 && cards[0].previewServerURL == firstServer)
    precondition(ledger.entries[0].previewUploadedAt == receivedAt && ledger.entries[0].previewServerURL == firstServer)
    precondition(ledger.entries[0].phase == .waiting && cards[1].previewUploadedAt == nil)
    PhotoPreviewUploads.acknowledge(paired.id, serverURL: firstServer, at: receivedAt,
      cards: &cards, ledger: ledger)
    precondition(cards[1].previewUploadedAt == receivedAt && ledger.entries[1].previewUploadedAt == receivedAt)
    precondition(ledger.entries[1].phase == .saved && cards[1].skipOriginalUpload == true)
    precondition(PhotoPreviewUploads.plans(cards: cards, originals: ledger.entries,
      serverURL: firstServer, includeUnqueuedPreviews: true).isEmpty)
    precondition(Set(PhotoPreviewUploads.plans(cards: cards, originals: ledger.entries,
      serverURL: secondServer, includeUnqueuedPreviews: true).map(\.captureID)) == ["legacy.heic", paired.id])
    precondition(PhotoPreviewUploads.isAcknowledged("legacy.heic", serverURL: firstServer,
      cards: [legacy, paired], originals: ledger.entries))
    precondition(PhotoPreviewUploads.isAcknowledged("legacy.heic", serverURL: firstServer,
      cards: cards, originals: []))
    var unknownServer = ledger.entries[0]
    unknownServer.previewServerURL = nil
    precondition(!PhotoPreviewUploads.isAcknowledged("legacy.heic", serverURL: firstServer,
      cards: [legacy], originals: [unknownServer]))
    cards[0].previewUploadedAt = nil
    cards[0].previewServerURL = secondServer
    cards[0].previewUploadProgress = 0.25
    let model = CameraModel(ledger: ledger, directory: URL(fileURLWithPath: "/unused"))
    model.pendingPhotoRequests = cards
    let row = PhotoPipelineStore(model: model).entries.first { $0.id == legacy.id }!
    precondition(row.previewUploadStatus == "Uploading" && row.previewUploadProgress == 0.25)
    model.pendingPhotoRequests[0].previewUploadProgress = nil
    model.pendingPhotoRequests[0].previewUploadError = "New server unavailable"
    let failedRow = PhotoPipelineStore(model: model).entries.first { $0.id == legacy.id }!
    precondition(failedRow.previewUploadStatus == "Upload failed · kept on iPhone" && failedRow.previewUploadProgress == nil)
  }

  private static func keepLocalDuringLookup() async throws {
    let suite = "KeepLocalDuringLookup.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let ledger = PhotoUploadLedger(defaults: defaults)
    ledger.register(PhotoUploadEntry(id: "lookup.heic", width: 1, height: 1, byteCount: 1,
      savedAt: Date(), phase: .failed))
    for fails in [false, true] {
      ledger.mark("lookup.heic", phase: .failed)
      let snapshot = ledger.entries[0]
      precondition(PhotoPreviewUploads.canStartOriginal(snapshot, uploadsPaused: false))
      let lookup = PhotoReceiptLookupFixture()
      let decision = Task { @MainActor in
        _ = try? await lookup.sourceID(fails: fails)
        return PhotoPreviewUploads.canStartOriginal(ledger.entries.first { $0.id == snapshot.id },
          uploadsPaused: ledger.isPaused)
      }
      await lookup.waitForRequest()
      ledger.keepLocal(snapshot.id)
      await lookup.release()
      let shouldPost = await decision.value
      precondition(!shouldPost && ledger.entries[0].phase == .saved)
    }
    ledger.enqueue("lookup.heic")
    precondition(!PhotoPreviewUploads.canStartOriginal(ledger.entries[0], uploadsPaused: true))
    ledger.markServerReceived("lookup.heic", sourceID: "received", serverBaseURL: "https://first.invalid")
    precondition(!PhotoPreviewUploads.canStartOriginal(ledger.entries[0], uploadsPaused: false))
  }

  private static func entry(_ id: String, capturedAt: Date?) -> PhotoUploadEntry {
    PhotoUploadEntry(id: id, width: 3024, height: 4032, byteCount: 4,
      savedAt: Date(timeIntervalSince1970: 300), capturedAt: capturedAt, phase: .saved)
  }
}

@Observable
@MainActor
final class CameraModel {
  let photoUploads: PhotoUploadLedger
  var pendingPhotoRequests: [PendingPhotoRequest] = []
  var photoTransferFraction = 0.0
  private(set) var resumeCount = 0
  private let directory: URL

  init(ledger: PhotoUploadLedger, directory: URL) {
    photoUploads = ledger
    self.directory = directory
  }

  func originalPhotoURL(_ filename: String) throws -> URL {
    guard filename == (filename as NSString).lastPathComponent else { throw CocoaError(.fileReadInvalidFileName) }
    return directory.appendingPathComponent(filename)
  }

  func photoPreviewURL(_ filename: String) -> URL? {
    let preview = directory.appendingPathComponent("Previews", isDirectory: true)
      .appendingPathComponent((filename as NSString).deletingPathExtension + ".jpg")
    return FileManager.default.fileExists(atPath: preview.path) ? preview : nil
  }

  func resumePhotoUploads() async { resumeCount += 1 }
}

private final class PlannedOriginalTask: PhotoUploadPriorityTask, @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [String] = []
  var calls: [String] { lock.withLock { recorded } }
  func suspend() { lock.withLock { recorded.append("suspend") } }
  func resume() { lock.withLock { recorded.append("resume") } }
}

private actor PhotoReceiptLookupFixture {
  private var pending: CheckedContinuation<Void, Never>?
  private var started: CheckedContinuation<Void, Never>?

  func sourceID(fails: Bool) async throws -> String? {
    await withCheckedContinuation { continuation in
      pending = continuation
      started?.resume()
      started = nil
    }
    if fails { throw URLError(.notConnectedToInternet) }
    return nil
  }

  func waitForRequest() async {
    if pending != nil { return }
    await withCheckedContinuation { started = $0 }
  }

  func release() {
    pending?.resume()
    pending = nil
  }
}

private actor PhotoPipelineSourceFixture {
  private var holding = true
  private var pending: [CheckedContinuation<Void, Never>] = []
  private var calls: [String] = []
  private var active = 0
  private var maximumActive = 0

  func source(at url: URL, id: String) async throws -> CatalogSource {
    calls.append("\(url.host ?? "")/\(id)")
    active += 1
    maximumActive = max(maximumActive, active)
    defer { active -= 1 }
    if holding { await withCheckedContinuation { pending.append($0) } }
    if id == "source-2" { throw CatalogAPIError.server(status: 400, detail: "Unknown source") }
    let status: CatalogSource.Status = id == "source-0" ? .complete : (id == "source-1" ? .failed : .processing)
    return CatalogSource(id: id == "source-3" ? "wrong" : id, filename: "fixture.heic",
      status: status, progress: status == .complete ? 1 : 0.6, error: status == .failed ? "Detector failed" : nil,
      createdAt: Date(), processedFrames: 1, itemCount: status == .complete ? 0 : 2)
  }

  func waitForFour() async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while active < 4 {
      guard ContinuousClock.now < deadline else { throw CocoaError(.coderInvalidValue) }
      try await Task.sleep(for: .milliseconds(1))
    }
  }

  func snapshot() -> (calls: [String], maximumActive: Int) { (calls, maximumActive) }

  func release() {
    holding = false
    let continuations = pending
    pending.removeAll()
    for continuation in continuations { continuation.resume() }
  }
}

private final class PhotoPipelineTestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var date = Date(timeIntervalSince1970: 100)
  var now: Date { lock.withLock { date } }
  func advance(_ interval: TimeInterval) { lock.withLock { date.addTimeInterval(interval) } }
}

private actor PhotoCatalogReadFixture<Value: Sendable> {
  private var values: [String: Result<Value, Error>] = [:]
  private var holding = false
  private var pending: [CheckedContinuation<Void, Never>] = []
  private(set) var calls: [String] = []

  func set(_ value: Value, for key: String) { values[key] = .success(value) }
  func fail(_ key: String, error: Error = URLError(.notConnectedToInternet)) { values[key] = .failure(error) }
  func hold() { holding = true }

  func load(_ key: String) async throws -> Value {
    calls.append(key)
    let value = values[key]!
    if holding { await withCheckedContinuation { pending.append($0) } }
    return try value.get()
  }

  func waitForReads(_ count: Int) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while pending.count < count {
      guard ContinuousClock.now < deadline else { throw CocoaError(.coderInvalidValue) }
      try await Task.sleep(for: .milliseconds(1))
    }
  }

  func release() {
    holding = false
    let continuations = pending
    pending.removeAll()
    for continuation in continuations { continuation.resume() }
  }
}
#endif
