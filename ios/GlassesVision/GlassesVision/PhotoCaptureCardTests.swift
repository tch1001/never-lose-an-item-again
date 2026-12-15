#if CAPTURE_CARD_TESTS
import Darwin
import Foundation
import Observation

@main
@MainActor
struct PhotoCaptureCardTests {
  static func main() async {
    let tests: [(String, @MainActor () async throws -> Void)] = [
      ("one card and preferred thumbnail across all 24 delivery orders", { try deliveryOrders() }),
      ("independent preview, original and processing progress", { try independentProgress() }),
      ("stable identity and order through retry, processing and JSON relaunch", lifecycleAndRelaunch),
      ("legacy previews remain retained but hidden", { try legacyMigration() }),
      ("already-numbered unknown previews remain hidden", { try numberedLegacyPreview() }),
      ("source IDs and server addresses stay attached to their own cards", sourceIdentity),
      ("reconciliation is idempotent and retains established order", { try reconciliationIsIdempotent() }),
      ("verified legacy pairs preserve cards, assets, order and server IDs", { try verifiedPairsPreserveIdentity() }),
      ("invalid and conflicting verified pairs are rejected without deletion", { try invalidVerifiedPairsRemainUnchanged() }),
    ]
    var failures: [String] = []
    for (name, test) in tests {
      do {
        try await test()
        print("PASS: \(name)")
      } catch {
        let failure = "\(name): \(error)"
        failures.append(failure)
        print("FAIL: \(failure)")
      }
    }
    print("\(tests.count - failures.count)/\(tests.count) capture-card fixtures passed; native macOS, no network or simulator.")
    if !failures.isEmpty { exit(1) }
  }

  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func expect(_ condition: @autoclosure () -> Bool, _ message: String,
    line: UInt = #line) throws {
    if !condition() { throw Failure(description: "line \(line): \(message)") }
  }

  static func request(_ id: String, order: Int?, time: TimeInterval) -> PendingPhotoRequest {
    var request = PendingPhotoRequest(id: id, requestedAt: Date(timeIntervalSince1970: time))
    request.order = order
    request.dualShot = true
    return request
  }

  static func original(_ filename: String, captureID: String? = nil,
    capturedAt: TimeInterval = 10_000, savedAt: TimeInterval = 20_000) -> PhotoUploadEntry {
    PhotoUploadEntry(id: filename, width: 3024, height: 4032, byteCount: 4,
      savedAt: Date(timeIntervalSince1970: savedAt), capturedAt: Date(timeIntervalSince1970: capturedAt),
      phase: .saved, previewCaptureID: captureID)
  }

  static func source(_ id: String, status: CatalogSource.Status = .processing,
    progress: Double = 0.6, count: Int = 2) -> CatalogSource {
    CatalogSource(id: id, filename: "server-original.heic", status: status, progress: progress,
      error: nil, createdAt: Date(timeIntervalSince1970: 30_000), processedFrames: 1, itemCount: count)
  }

  static func permutations<Element>(_ elements: [Element]) -> [[Element]] {
    guard !elements.isEmpty else { return [[]] }
    return elements.indices.flatMap { index -> [[Element]] in
      var remaining = elements
      let first = remaining.remove(at: index)
      return permutations(remaining).map { [first] + $0 }
    }
  }

  struct Delivery {
    let id: String
    let isOriginal: Bool
  }

  static func deliveryOrders() throws {
    let deliveries = [Delivery(id: "first", isOriginal: false), Delivery(id: "first", isOriginal: true),
      Delivery(id: "second", isOriginal: false), Delivery(id: "second", isOriginal: true)]
    for order in permutations(deliveries) {
      let fixture = try Fixture()
      defer { fixture.cleanup() }
      fixture.model.pendingPhotoRequests = [request("first", order: 1, time: 100),
        request("second", order: 2, time: 101)]
      let store = fixture.store()
      var originals: Set<String> = []
      var previews: Set<String> = []
      try expect(store.entries.map(\.id) == ["second", "first"], "button presses must immediately create two fixed cards")
      for delivery in order {
        let index = fixture.model.pendingPhotoRequests.firstIndex { $0.id == delivery.id }!
        if delivery.isOriginal {
          let filename = delivery.id + ".heic"
          let originalURL = try fixture.write(filename, data: Data([1, 2, 3, 4]))
          fixture.ledger.register(original(filename, capturedAt: delivery.id == "first" ? 50_000 : -50_000))
          fixture.reconcile()
          let row = store.entries.first { $0.id == delivery.id }!
          try expect(row.previewURL == originalURL, "original must replace the low thumbnail before a derived thumbnail exists")
          try expect(row.originalURL == originalURL, "full image remains independently available")
          _ = try fixture.write("Previews/\(delivery.id).jpg", data: Data([5, 6]))
          originals.insert(delivery.id)
        } else {
          let lowURL = try fixture.write("QuickPreviews/\(delivery.id).jpg", data: Data([7, 8]))
          fixture.model.pendingPhotoRequests[index].previewURL = lowURL
          fixture.model.pendingPhotoRequests[index].previewCapturedAt = Date(timeIntervalSince1970: -90_000)
          previews.insert(delivery.id)
        }
        let rows = store.entries
        try expect(rows.map(\.id) == ["second", "first"], "delivery order or EXIF must not add, remove, rename or reorder cards")
        try expect(rows.map(\.capturedAt) == [101, 100].map { Date(timeIntervalSince1970: $0) },
          "card dates must remain button times")
        for row in rows {
          let lowURL = fixture.directory.appendingPathComponent("QuickPreviews/\(row.id).jpg")
          let highURL = fixture.directory.appendingPathComponent("Previews/\(row.id).jpg")
          let expectedThumbnail: URL? = originals.contains(row.id) ? highURL : (previews.contains(row.id) ? lowURL : nil)
          try expect(row.previewURL == expectedThumbnail, "late low-res delivery must never replace an available high-res thumbnail")
          try expect(row.lowResolutionURL == (previews.contains(row.id) ? lowURL : nil), "each low-res asset stays on its own card")
        }
      }
      try expect(fixture.model.pendingPhotoRequests.count == 2 && fixture.ledger.entries.count == 2,
        "low and high delivery must retain exactly two durable requests")
    }
  }

  static func independentProgress() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    var first = request("first", order: 1, time: 100)
    first.previewURL = try fixture.write("QuickPreviews/first.jpg")
    first.previewUploadProgress = 0.25
    var second = request("second", order: 2, time: 101)
    second.previewURL = try fixture.write("QuickPreviews/second.jpg")
    second.previewUploadProgress = 0.8
    fixture.model.pendingPhotoRequests = [first, second]
    fixture.model.photoTransferFraction = 0.97
    let store = fixture.store()
    try expect(store.entries.allSatisfy { $0.progress == nil && $0.originalUploadProgress == nil },
      "unidentified glasses byte progress must not be assigned to any card")
    for identifier in ["first", "second"] {
      fixture.ledger.register(original(identifier + ".heic"))
      fixture.ledger.mark(identifier + ".heic", phase: .uploading)
    }
    fixture.reconcile()
    fixture.ledger.recordUploadProgress("first.heic", fraction: 0.6)
    fixture.ledger.recordUploadProgress("second.heic", fraction: 0.1)
    var firstRow = store.entries.first { $0.id == "first" }!
    var secondRow = store.entries.first { $0.id == "second" }!
    try expect(firstRow.previewUploadProgress == 0.25 && firstRow.originalUploadProgress == 0.6,
      "first card must expose two independent upload fractions")
    try expect(secondRow.previewUploadProgress == 0.8 && secondRow.originalUploadProgress == 0.1,
      "second card must not inherit first-card progress")
    fixture.model.pendingPhotoRequests[0].previewUploadProgress = 1
    try expect(store.entries.first { $0.id == "first" }?.previewUploadStatus == "Confirming…",
      "100% request bytes is not a server acknowledgement")
    fixture.ledger.markPreviewUploaded("first.heic")
    fixture.ledger.recordUploadProgress("first.heic", fraction: 1)
    firstRow = store.entries.first { $0.id == "first" }!
    try expect(firstRow.previewUploadProgress == 1 && firstRow.previewUploadStatus == "Uploaded",
      "acknowledged low upload must finish independently")
    try expect(firstRow.originalUploadStatus == "Confirming…" && firstRow.stage == .uploading,
      "original upload must await its own acknowledgement")
    fixture.ledger.markServerReceived("first.heic", sourceID: "source-first", serverBaseURL: "https://first.invalid")
    fixture.ledger.applyProcessing("first.heic", source: source("source-first", progress: 0.35))
    firstRow = store.entries.first { $0.id == "first" }!
    secondRow = store.entries.first { $0.id == "second" }!
    try expect(firstRow.stage == .processing && firstRow.progress == 0.35 && firstRow.originalUploadProgress == 1,
      "processing must not overwrite either upload fraction")
    try expect(secondRow.stage == .uploading && secondRow.progress == nil
      && secondRow.previewUploadProgress == 0.8 && secondRow.originalUploadProgress == 0.1,
      "other-card processing and acknowledgement must not leak")
    fixture.model.pendingPhotoRequests[1].previewUploadError = "offline"
    try expect(store.entries.first { $0.id == "second" }?.previewUploadStatus == "Upload failed · kept on iPhone",
      "preview failure must have its own status")
    try expect(store.entries.first { $0.id == "second" }?.originalUploadStatus == "Uploading",
      "preview failure must not fail the original")
  }

  static func lifecycleAndRelaunch() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    var first = request("press-stable", order: 41, time: 800)
    first.previewURL = try fixture.write("QuickPreviews/press-stable.jpg")
    first.previewCapturedAt = Date(timeIntervalSince1970: -200_000)
    first.previewUploadedAt = Date(timeIntervalSince1970: 900)
    first.previewServerURL = "https://source.invalid"
    first.skipOriginalUpload = true
    fixture.model.pendingPhotoRequests = [first, request("next-press", order: 42, time: 100)]
    _ = try fixture.write("renamed-original.heic", data: Data([9, 8, 7, 6]))
    fixture.ledger.register(original("renamed-original.heic", captureID: first.id, capturedAt: 999_999))
    fixture.reconcile()
    let store = fixture.store()
    let expectedIDs = ["next-press", "press-stable"]
    try expect(store.entries.map(\.id) == expectedIDs, "established order must take precedence over button or EXIF date sorting")
    try expect(fixture.model.pendingPhotoRequests[0].originalFilename == "renamed-original.heic",
      "previewCaptureID must join a differently named original to the existing card")
    fixture.ledger.mark("renamed-original.heic", phase: .failed, error: "offline")
    try expect(store.canRetry(first.id), "retry must resolve card ID to its persisted filename")
    await store.retry(first.id)
    try expect(fixture.model.resumeCount == 1 && fixture.ledger.entries[0].phase == .waiting,
      "retry must enqueue the original once")
    fixture.ledger.mark("renamed-original.heic", phase: .uploading)
    fixture.ledger.recordUploadProgress("renamed-original.heic", fraction: 0.4)
    let pendingData = try JSONEncoder().encode(fixture.model.pendingPhotoRequests)
    let restoredRequests = try JSONDecoder().decode([PendingPhotoRequest].self, from: pendingData)
    let restoredLedger = PhotoUploadLedger(defaults: fixture.defaults)
    let restoredModel = CameraModel(ledger: restoredLedger, directory: fixture.directory)
    restoredModel.pendingPhotoRequests = PhotoCaptureCards.reconcile(restoredRequests, originals: restoredLedger.entries)
    let restoredStore = PhotoPipelineStore(model: restoredModel, fetchSource: { _, _ in throw Failure(description: "unexpected network call") })
    try expect(restoredStore.entries.map(\.id) == expectedIDs, "JSON relaunch must preserve IDs and order")
    let restoredFirst = restoredModel.pendingPhotoRequests.first { $0.id == first.id }!
    try expect(restoredFirst.order == 41 && restoredFirst.requestedAt == first.requestedAt
      && restoredFirst.previewCapturedAt == first.previewCapturedAt && restoredFirst.originalFilename == "renamed-original.heic",
      "relaunch must keep button date, EXIF date and filename as separate durable fields")
    try expect(restoredFirst.previewURL == first.previewURL && restoredFirst.previewUploadedAt == first.previewUploadedAt
      && restoredFirst.previewServerURL == first.previewServerURL && restoredFirst.skipOriginalUpload == true,
      "preview provenance and skip choice must survive JSON")
    try expect(restoredLedger.entries[0].phase == .waiting && restoredLedger.entries[0].originalUploadProgress == nil,
      "interrupted upload must restart without stale in-flight progress")
    restoredLedger.markServerReceived("renamed-original.heic", sourceID: "server-source", serverBaseURL: "https://source.invalid")
    restoredLedger.applyProcessing("renamed-original.heic", source: source("server-source", status: .complete, progress: 1, count: 0))
    let complete = restoredStore.entries.first { $0.id == first.id }!
    try expect(complete.stage == .complete && complete.itemCount == 0 && complete.sourceID == "server-source",
      "zero-item completion must retain the same request and exact server source")
    try expect(restoredStore.entries.map(\.id) == expectedIDs && !restoredStore.canRetry(first.id),
      "completion must not reorder or allow duplicate original upload")
    let completedLedger = PhotoUploadLedger(defaults: fixture.defaults)
    let completedModel = CameraModel(ledger: completedLedger, directory: fixture.directory)
    completedModel.pendingPhotoRequests = try JSONDecoder().decode([PendingPhotoRequest].self,
      from: JSONEncoder().encode(restoredModel.pendingPhotoRequests))
    let completedStore = PhotoPipelineStore(model: completedModel)
    let reloadedComplete = completedStore.entries.first { $0.id == first.id }!
    try expect(completedStore.entries.map(\.id) == expectedIDs && reloadedComplete.sourceID == "server-source"
      && reloadedComplete.itemCount == 0 && reloadedComplete.stage == .complete,
      "completed source identity and count must survive a second relaunch")
  }

  static func legacyMigration() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    var unknown = request("unknown-preview", order: nil, time: 50)
    unknown.previewOnly = true
    unknown.previewURL = try fixture.write("QuickPreviews/unknown-preview.jpg", data: Data([4, 5, 6]))
    var paired = request("paired-preview", order: nil, time: 60)
    paired.previewOnly = true
    paired.failure = "Previous session ended"
    paired.previewURL = try fixture.write("QuickPreviews/paired-preview.jpg")
    let payload = try JSONEncoder().encode([unknown, paired, request("awaiting-original", order: nil, time: 70)])
    let legacyJSON = try JSONSerialization.jsonObject(with: payload) as! [[String: Any]]
    try expect(legacyJSON.allSatisfy { $0["order"] == nil && $0["originalFilename"] == nil && $0["hiddenFromTimeline"] == nil },
      "fixture must exercise legacy JSON without new persistence fields")
    fixture.model.pendingPhotoRequests = try JSONDecoder().decode([PendingPhotoRequest].self, from: payload)
    fixture.ledger.register(original("legacy-full.heic", captureID: paired.id))
    fixture.reconcile()
    let store = fixture.store()
    try expect(Set(store.entries.map(\.id)) == ["awaiting-original", "paired-preview"],
      "only an unassociated legacy preview should disappear from the main feed")
    try expect(fixture.model.pendingPhotoRequests.count == 3, "migration must not delete retained diagnostic records")
    let retained = fixture.model.pendingPhotoRequests.first { $0.id == unknown.id }!
    let joined = fixture.model.pendingPhotoRequests.first { $0.id == paired.id }!
    try expect(retained.hiddenFromTimeline == true && retained.previewURL == unknown.previewURL,
      "hidden unknown preview must retain its local asset reference")
    try expect(joined.hiddenFromTimeline == false && joined.previewOnly == nil && joined.failure == nil,
      "known original must restore its existing legacy card")
    let retainedBytes = try Data(contentsOf: unknown.previewURL!)
    try expect(retainedBytes == Data([4, 5, 6]), "migration must not delete or rewrite the unknown asset")
    fixture.model.pendingPhotoRequests = try JSONDecoder().decode([PendingPhotoRequest].self,
      from: JSONEncoder().encode(fixture.model.pendingPhotoRequests))
    fixture.reconcile()
    try expect(store.entries.count == 2 && fixture.model.pendingPhotoRequests.count == 3,
      "hidden legacy record must stay retained and hidden after relaunch")
  }

  static func numberedLegacyPreview() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    var unknown = request("numbered-unknown", order: 9, time: 50)
    unknown.previewOnly = true
    unknown.previewURL = try fixture.write("QuickPreviews/numbered-unknown.jpg")
    fixture.model.pendingPhotoRequests = [unknown, request("real-press", order: 10, time: 51)]
    fixture.reconcile()
    try expect(fixture.store().entries.map(\.id) == ["real-press"],
      "legacy preview classification must not depend on whether order was already assigned")
    try expect(fixture.model.pendingPhotoRequests.count == 2 && fixture.model.pendingPhotoRequests[0].order == 9,
      "hiding a numbered unknown must preserve the diagnostic record and its assigned order")
    try expect(FileManager.default.fileExists(atPath: unknown.previewURL!.path), "hiding must retain the preview file")
  }

  static func sourceIdentity() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    fixture.model.pendingPhotoRequests = [request("one", order: 1, time: 100), request("two", order: 2, time: 101)]
    for identifier in ["one", "two"] {
      fixture.ledger.register(original("stored-\(identifier).heic", captureID: identifier))
      fixture.ledger.markServerReceived("stored-\(identifier).heic", sourceID: "source-\(identifier)",
        serverBaseURL: "https://\(identifier).invalid")
    }
    fixture.reconcile()
    let responses = ["source-one": source("source-one", status: .complete, progress: 1, count: 0),
      "source-two": source("source-two", progress: 0.7, count: 3)]
    let store = PhotoPipelineStore(model: fixture.model, fetchSources: { _ in [] }, fetchSource: { url, sourceID in
      guard url.host == sourceID.replacingOccurrences(of: "source-", with: "") + ".invalid",
        let response = responses[sourceID] else { throw Failure(description: "source polled on the wrong server") }
      return response
    })
    fixture.ledger.applyProcessing("stored-one.heic", source: source("source-two", status: .complete, count: 99))
    try expect(fixture.ledger.entries.first { $0.id == "stored-one.heic" }?.itemCount == nil,
      "a different photo's source must not update the first card")
    await store.refresh()
    let first = store.entries.first { $0.id == "one" }!
    let second = store.entries.first { $0.id == "two" }!
    try expect(first.sourceID == "source-one" && first.serverBaseURL?.host == "one.invalid"
      && first.stage == .complete && first.itemCount == 0, "first card must retain its source, server and legitimate zero result")
    try expect(second.sourceID == "source-two" && second.serverBaseURL?.host == "two.invalid"
      && second.stage == .processing && second.progress == 0.7 && second.itemCount == 3,
      "second card must keep independent processing results")
    await store.retry("one")
    try expect(fixture.model.resumeCount == 0 && store.errorMessage != nil, "retry cannot create another source for an acknowledged photo")
    fixture.model.pendingPhotoRequests[0].previewURL = try fixture.write("QuickPreviews/one.jpg")
    fixture.reconcile()
    try expect(store.entries.first { $0.id == "one" }?.sourceID == "source-one",
      "late low-res delivery must preserve the original server source")
  }

  static func reconciliationIsIdempotent() throws {
    var existing = request("existing", order: 100, time: 500)
    existing.originalFilename = "renamed.heic"
    let originals = [original("renamed.heic", capturedAt: -500), original("imported.heic", capturedAt: -1000)]
    let first = PhotoCaptureCards.reconcile([existing, request("press", order: 101, time: 1)], originals: originals)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let snapshot = try encoder.encode(first)
    let repeated = PhotoCaptureCards.reconcile(first, originals: originals.reversed())
    let repeatedData = try encoder.encode(repeated)
    try expect(snapshot == repeatedData, "reconciling again in a different original order must be idempotent")
    try expect(first.count == 3 && first.first { $0.id == "existing" }?.order == 100
      && first.first { $0.id == "press" }?.order == 101 && first.first { $0.id == "imported" }?.order == 102,
      "migration must append missing cards without renumbering or renaming established cards")
    try expect(first.first { $0.id == "existing" }?.requestedAt == existing.requestedAt,
      "reconciliation must not replace button date with original metadata")
  }

  static let firstVerifiedID = "11111111-1111-4111-8111-111111111111"
  static let secondVerifiedID = "22222222-2222-4222-8222-222222222222"
  static let unknownVerifiedID = "33333333-3333-4333-8333-333333333333"

  static func verifiedPairsPreserveIdentity() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let identifiers = [firstVerifiedID, secondVerifiedID, unknownVerifiedID]
    var legacy: [PendingPhotoRequest] = []
    for (index, identifier) in identifiers.enumerated() {
      var card = request(identifier, order: 41 + index, time: 900 - Double(index))
      card.previewURL = try fixture.write("QuickPreviews/\(identifier).jpg", data: Data([UInt8(index), 9]))
      card.previewOnly = true
      card.hiddenFromTimeline = true
      card.failure = "Legacy association unknown"
      card.note = "Retained for diagnosis"
      legacy.append(card)
    }
    for filename in ["audited-first.heic", "audited-second.heic"] {
      _ = try fixture.write(filename, data: Data([1, 2, 3, 4]))
      fixture.ledger.register(original(filename, capturedAt: filename == "audited-first.heic" ? -90_000 : 90_000))
      fixture.ledger.markServerReceived(filename, sourceID: "source-\(filename)", serverBaseURL: "https://audit.invalid")
    }
    let pairs = [firstVerifiedID: "audited-first.heic", secondVerifiedID: "audited-second.heic"]
    let paired = PhotoCaptureCards.applyingVerifiedPairs(pairs, to: legacy, originals: fixture.ledger.entries)
    try expect(paired.count == legacy.count && paired.map(\.id) == legacy.map(\.id)
      && paired.map(\.order) == legacy.map(\.order) && paired.map(\.requestedAt) == legacy.map(\.requestedAt),
      "audited matching must preserve all existing records, IDs, order and button dates")
    try expect(legacy.allSatisfy { $0.originalFilename == nil && $0.hiddenFromTimeline == true },
      "pure matching must not mutate its input requests")
    for (index, card) in paired.enumerated() {
      try expect(card.previewURL == legacy[index].previewURL, "audited mapping must retain every original low-res asset reference")
      let retainedBytes = try Data(contentsOf: card.previewURL!)
      try expect(retainedBytes == Data([UInt8(index), 9]), "audited mapping must not modify or delete retained low-res bytes")
      if index < 2 {
        try expect(card.originalFilename == pairs[card.id] && card.hiddenFromTimeline == false
          && card.previewOnly == nil && card.failure == nil && card.note == nil,
          "only verified cards may become visible and clear association failures")
      } else {
        try expect(card.originalFilename == nil && card.hiddenFromTimeline == true && card.previewOnly == true
          && card.failure == legacy[index].failure && card.note == legacy[index].note,
          "unverified records must remain retained without invented associations")
      }
    }
    fixture.model.pendingPhotoRequests = PhotoCaptureCards.reconcile(paired, originals: fixture.ledger.entries)
    let store = fixture.store()
    try expect(store.entries.map(\.id) == [secondVerifiedID, firstVerifiedID],
      "verified originals must reuse existing card order without standalone duplicate rows")
    for row in store.entries {
      try expect(row.sourceID == "source-\(pairs[row.id]!)" && row.serverBaseURL?.host == "audit.invalid",
        "the original's server source must follow its verified card without changing")
    }
    try expect(fixture.model.pendingPhotoRequests.count == 3 && fixture.ledger.entries.count == 2,
      "unverified records and both server ledger entries must survive migration")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let before = try encoder.encode(fixture.model.pendingPhotoRequests)
    let reapplied = PhotoCaptureCards.applyingVerifiedPairs(pairs,
      to: fixture.model.pendingPhotoRequests, originals: fixture.ledger.entries)
    let after = try encoder.encode(reapplied)
    try expect(before == after, "reapplying the same explicit audit must be idempotent")
  }

  static func invalidVerifiedPairsRemainUnchanged() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    var first = request(firstVerifiedID, order: 1, time: 100)
    first.previewURL = try fixture.write("QuickPreviews/first.jpg")
    first.previewOnly = true
    first.hiddenFromTimeline = true
    var second = request(secondVerifiedID, order: 2, time: 101)
    second.previewURL = try fixture.write("QuickPreviews/second.jpg")
    second.previewOnly = true
    second.hiddenFromTimeline = true
    _ = try fixture.write("available.heic")
    let ledgerEntries = [original("available.heic")]
    let requests = [first, second]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let baseline = try encoder.encode(requests)
    let rejectedPairs = [
      [firstVerifiedID: "available.heic", secondVerifiedID: "available.heic"],
      [firstVerifiedID: "../available.heic"],
      [firstVerifiedID: "/tmp/available.heic"],
      [firstVerifiedID: "subdirectory/available.heic"],
      [firstVerifiedID: "unknown.heic"],
      [unknownVerifiedID: "available.heic"],
      ["not-a-uuid": "available.heic"],
    ]
    for pairs in rejectedPairs {
      let result = PhotoCaptureCards.applyingVerifiedPairs(pairs, to: requests, originals: ledgerEntries)
      let encodedResult = try encoder.encode(result)
      try expect(encodedResult == baseline, "duplicate target, unsafe path or unknown mappings must leave all cards unchanged: \(pairs)")
    }
    var invalidID = request("not-a-uuid", order: 3, time: 102)
    invalidID.previewURL = first.previewURL
    let invalidRequests = requests + [invalidID]
    let invalidIDResult = PhotoCaptureCards.applyingVerifiedPairs([invalidID.id: "available.heic"],
      to: invalidRequests, originals: ledgerEntries)
    try expect(invalidIDResult.allSatisfy { $0.originalFilename == nil }, "an existing non-UUID legacy record cannot authorize a mapping")
    let noPreview = request(unknownVerifiedID, order: 4, time: 103)
    let missingPreviewResult = PhotoCaptureCards.applyingVerifiedPairs([noPreview.id: "available.heic"],
      to: requests + [noPreview], originals: ledgerEntries)
    try expect(missingPreviewResult.allSatisfy { $0.originalFilename == nil }, "a request without a low-res asset cannot be audited as a preview pair")
    second.originalFilename = "available.heic"
    let occupied = [first, second]
    let occupiedResult = PhotoCaptureCards.applyingVerifiedPairs([first.id: "available.heic"],
      to: occupied, originals: ledgerEntries)
    let occupiedBaseline = try encoder.encode(occupied)
    let occupiedOutput = try encoder.encode(occupiedResult)
    try expect(occupiedOutput == occupiedBaseline, "an original already assigned to another card cannot be stolen")
    let mixedResult = PhotoCaptureCards.applyingVerifiedPairs([first.id: "available.heic", second.id: "unknown.heic"],
      to: requests, originals: ledgerEntries)
    try expect(mixedResult[0].originalFilename == "available.heic" && mixedResult[1].originalFilename == nil
      && mixedResult[1].hiddenFromTimeline == true, "an unrelated invalid audit entry must not prevent an independent valid mapping")
    try expect(FileManager.default.fileExists(atPath: first.previewURL!.path)
      && FileManager.default.fileExists(atPath: second.previewURL!.path), "all rejected-pair assets must remain retained")
  }

  @MainActor
  final class Fixture {
    let suite: String
    let defaults: UserDefaults
    let directory: URL
    let ledger: PhotoUploadLedger
    let model: CameraModel

    init() throws {
      suite = "PhotoCaptureCardTests.\(UUID().uuidString)"
      defaults = UserDefaults(suiteName: suite)!
      directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      ledger = PhotoUploadLedger(defaults: defaults)
      model = CameraModel(ledger: ledger, directory: directory)
    }

    func store() -> PhotoPipelineStore {
      PhotoPipelineStore(model: model, fetchSource: { _, _ in throw Failure(description: "unexpected network call") })
    }

    func reconcile() {
      model.pendingPhotoRequests = PhotoCaptureCards.reconcile(model.pendingPhotoRequests, originals: ledger.entries)
    }

    func write(_ filename: String, data: Data = Data([1, 2])) throws -> URL {
      let url = directory.appendingPathComponent(filename)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url)
      return url
    }

    func cleanup() {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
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
    guard let original = try? originalPhotoURL(filename) else { return nil }
    let preview = original.deletingLastPathComponent().appendingPathComponent("Previews", isDirectory: true)
      .appendingPathComponent(original.deletingPathExtension().lastPathComponent + ".jpg")
    return FileManager.default.fileExists(atPath: preview.path) ? preview : nil
  }

  func resumePhotoUploads() async { resumeCount += 1 }
}
#endif
