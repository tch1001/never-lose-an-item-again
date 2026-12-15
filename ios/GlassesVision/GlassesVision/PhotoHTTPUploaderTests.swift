#if PHOTO_HTTP_UPLOAD_TESTS
import Foundation

@main
struct PhotoHTTPUploaderTests {
  static func main() async throws {
    guard CommandLine.arguments.count == 2, let url = URL(string: CommandLine.arguments[1]) else {
      fatalError("Pass the localhost URL printed by tests/photo_http_server.py")
    }
    let api = CatalogAPI(baseURL: url)
    let previewProgress = UploadProgressRecorder()
    try await api.uploadPhotoPreview(Data(repeating: 66, count: 256 * 1024), captureID: "preview") {
      previewProgress.record($0)
    }
    try previewProgress.validate(intermediate: false)
    try await api.uploadPhotoPreview(Data(repeating: 66, count: 1024), captureID: "legacy")

    let originalProgress = UploadProgressRecorder()
    let source = try await api.uploadOriginalPhoto(Data(repeating: 66, count: 8 * 1024 * 1024),
      captureID: "original", capturedAt: Date(timeIntervalSince1970: 1_750_000_000.125)) {
      originalProgress.record($0)
    }
    try expect(source == "source-original", "Original receipt")
    try originalProgress.validate(intermediate: true)
    let unknownDate = try await api.uploadOriginalPhoto(Data(repeating: 66, count: 1024),
      captureID: "no-date", capturedAt: nil, progress: { _ in })
    try expect(unknownDate == "source-no-date", "Unknown date is omitted")
    let retry = try await api.uploadOriginalPhoto(Data([66]), captureID: "retry", capturedAt: nil, progress: { _ in })
    try expect(retry == "source-retry", "Deduplicated receipt does not require requeue")

    for status in [409, 413, 503] {
      do {
        _ = try await api.uploadOriginalPhoto(Data([66]), captureID: String(status), capturedAt: nil, progress: { _ in })
        throw UploadFixtureError("Expected HTTP rejection")
      } catch CatalogAPIError.server(let received, let detail) {
        try expect(received == status && detail == "Fixture rejection", "Preserve HTTP error")
      }
    }
    for name in ["malformed", "missing-queued", "empty-source"] {
      do {
        _ = try await api.uploadOriginalPhoto(Data([66]), captureID: name, capturedAt: nil, progress: { _ in })
        throw UploadFixtureError("Expected receipt rejection")
      } catch CatalogAPIError.unexpectedResponse {}
    }
    do {
      try await api.uploadPhotoPreview(Data([66]), captureID: "mismatch")
      throw UploadFixtureError("Expected capture mismatch rejection")
    } catch CatalogAPIError.unexpectedResponse {}
    try await localValidation(api)
    try await cancellation(api)
    try await transportFailures(api, url: url)
    try await previewPreemption(url: url)
    try await heldOriginals(url: url)
    try await pausedCancellation(url: url)
    try await previewCleanup(url: url)
    try expect(PhotoUploadPriorityScheduler.shared.registeredOriginalCount == 0, "All upload delegates unregister")
    print("Photo HTTP fixtures passed: progress, receipts, bounds, errors, redirects, cancellation, timeout and same-request preview preemption.")
    print("Measured callbacks: preview=\(previewProgress.values.count), original=\(originalProgress.values.count)")
  }

  private static func previewPreemption(url: URL) async throws {
    let originalAPI = CatalogAPI(baseURL: url)
    let previewAPI = CatalogAPI(baseURL: url)
    let progress = UploadProgressRecorder()
    let pauses = UploadPauseRecorder()
    let original = Task {
      try await originalAPI.uploadOriginalPhoto(Data(repeating: 66, count: 8 * 1024 * 1024),
        captureID: "preempt-original", capturedAt: nil, onPauseChanged: { pauses.record($0) }) {
        progress.record($0)
      }
    }
    defer { original.cancel() }
    try await waitForStat(url, "preempt-original-bytes", atLeast: 16 * 1024)
    let firstReservation = previewAPI.reservePhotoPreview()
    let secondReservation = originalAPI.reservePhotoPreview()
    defer { firstReservation.release(); secondReservation.release() }
    try expect(originalAPI.isPhotoUploadPaused && previewAPI.isPhotoUploadPaused, "Shared coordinator across API instances")
    try await waitUntil("Active original pause event") { pauses.values.last == true }
    try expect((progress.values.last ?? 0) < 1, "Suspend before original body is entirely sent")

    let firstPreview = Task {
      try await previewAPI.uploadPhotoPreview(Data(repeating: 66, count: 256 * 1024), captureID: "preempt-preview-one")
    }
    let secondPreview = Task {
      try await originalAPI.uploadPhotoPreview(Data(repeating: 66, count: 256 * 1024), captureID: "preempt-preview-two")
    }
    defer { firstPreview.cancel(); secondPreview.cancel() }
    try await waitForStat(url, "preempt-preview-one-body-complete", atLeast: 1)
    try await waitForStat(url, "preempt-preview-two-body-complete", atLeast: 1)
    firstReservation.release()
    secondReservation.release()
    try expect(originalAPI.isPhotoUploadPaused, "Default preview reservations survive external reservation release")

    let pausedBytes = try await settledOriginalBytes(url)
    try expect(pausedBytes > 0 && pausedBytes < 8 * 1024 * 1024, "Buffered bytes drain before suspended original stalls")
    _ = try await stats(url, path: "release/preempt-preview-one")
    try await firstPreview.value
    try expect(originalAPI.isPhotoUploadPaused, "One remaining preview ACK keeps original paused")
    try await Task.sleep(for: .milliseconds(200))
    let heldStats = try await stats(url)
    try expect(heldStats["preempt-original-bytes"] == pausedBytes, "Original stays stopped until every preview finishes")

    _ = try await stats(url, path: "release/preempt-preview-two")
    try await secondPreview.value
    let source = try await original.value
    try expect(source == "source-preempt-original", "Same request resumes through validated server receipt")
    try await waitUntil("Resume notification") { pauses.values.last == false }
    try expect(pauses.values == [false, true, false], "One pause and resume despite overlapping previews")
    try progress.validate(intermediate: true)
    let finalStats = try await stats(url)
    try expect(finalStats["preempt-original-requests"] == 1
      && finalStats["preempt-original-bytes"] == 8 * 1024 * 1024, "Exactly one complete original request, no reupload")
    try expect(!originalAPI.isPhotoUploadPaused, "Preview ACKs release all reservations")
  }

  private static func heldOriginals(url: URL) async throws {
    for cancel in [false, true] {
      let api = CatalogAPI(baseURL: url)
      let reservation = api.reservePhotoPreview()
      defer { reservation.release() }
      let name = cancel ? "held-cancel" : "held-original"
      let pauses = UploadPauseRecorder()
      let original = Task {
        try await api.uploadOriginalPhoto(Data(repeating: 66, count: 1024), captureID: name, capturedAt: nil,
          onPauseChanged: { pauses.record($0) }, progress: { _ in })
      }
      defer { original.cancel() }
      try await waitUntil("Initial held state") { pauses.values == [true] }
      try await api.uploadPhotoPreview(Data([66]), captureID: "held-preview-\(cancel)")
      let heldStats = try await stats(url)
      try expect(heldStats["\(name)-requests", default: 0] == 0, "Reserved original never starts a request")
      if cancel {
        original.cancel()
        do {
          _ = try await original.value
          throw UploadFixtureError("Expected held cancellation")
        } catch {
          try expect(CatalogAPIError.wasCancelled(error), "Held cancellation resumes continuation")
        }
        try expect(PhotoUploadPriorityScheduler.shared.registeredOriginalCount == 0, "Held cancellation unregisters")
      }
      reservation.release()
      if !cancel {
        let source = try await original.value
        try expect(source == "source-held-original", "Held original starts after last reservation")
      }
      try await waitUntil("Held pause clears") { pauses.values == [true, false] }
      let finalStats = try await stats(url)
      try expect(finalStats["\(name)-requests", default: 0] == (cancel ? 0 : 1), "No canceled held task restarts")
    }
  }

  private static func pausedCancellation(url: URL) async throws {
    let api = CatalogAPI(baseURL: url)
    let pauses = UploadPauseRecorder()
    let original = Task {
      try await api.uploadOriginalPhoto(Data(repeating: 66, count: 8 * 1024 * 1024), captureID: "paused-cancel",
        capturedAt: nil, onPauseChanged: { pauses.record($0) }, progress: { _ in })
    }
    defer { original.cancel() }
    try await waitForStat(url, "paused-cancel-bytes", atLeast: 16 * 1024)
    let reservation = api.reservePhotoPreview()
    defer { reservation.release() }
    try await waitUntil("Original pauses before cancel") { pauses.values.last == true }
    original.cancel()
    do {
      _ = try await original.value
      throw UploadFixtureError("Expected suspended cancellation")
    } catch {
      try expect(CatalogAPIError.wasCancelled(error), "Suspended original cancellation reaches caller")
    }
    try expect(PhotoUploadPriorityScheduler.shared.registeredOriginalCount == 0, "Suspended cancellation unregisters")
    reservation.release()
    try await waitUntil("Canceled pause resets") { pauses.values.last == false }
    let finalStats = try await stats(url)
    try expect(finalStats["paused-cancel-requests"] == 1, "Canceled original is never reuploaded")
  }

  private static func previewCleanup(url: URL) async throws {
    let api = CatalogAPI(baseURL: url)
    for name in ["mismatch", "503", "disconnect", "redirect", "large-response", "unknown-response", ""] {
      do {
        try await api.uploadPhotoPreview(Data([66]), captureID: name)
        throw UploadFixtureError("Expected preview failure")
      } catch is UploadFixtureError {
        throw UploadFixtureError("Expected preview failure: \(name)")
      } catch {}
      try expect(!api.isPhotoUploadPaused, "Failed preview releases reservation: \(name)")
    }
    do {
      try await api.uploadPhotoPreview(Data(), captureID: "empty-preview")
      throw UploadFixtureError("Expected empty preview rejection")
    } catch CatalogAPIError.server {}
    try expect(!api.isPhotoUploadPaused, "Validation failure releases preview reservation")
    let preview = Task { try await api.uploadPhotoPreview(Data([66]), captureID: "cancel-preview") }
    defer { preview.cancel() }
    try await waitForStat(url, "cancel-preview-body-complete", atLeast: 1)
    try expect(api.isPhotoUploadPaused, "Preview awaits server ACK after body finishes")
    preview.cancel()
    do {
      try await preview.value
      throw UploadFixtureError("Expected preview cancellation")
    } catch {
      try expect(CatalogAPIError.wasCancelled(error), "Preview cancellation reaches caller")
    }
    try expect(!api.isPhotoUploadPaused, "Canceled preview releases reservation")
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await api.uploadPhotoPreview(Data([66]), captureID: "cancelled-preview")
    }
    do {
      try await cancelled.value
      throw UploadFixtureError("Expected preview cancellation before start")
    } catch is CancellationError {}
    try expect(!api.isPhotoUploadPaused, "Pre-canceled preview releases reservation")
  }

  private static func stats(_ url: URL, path: String = "stats") async throws -> [String: Int] {
    let (data, _) = try await URLSession.shared.data(from: url.appendingPathComponent(path))
    return try JSONDecoder().decode([String: Int].self, from: data)
  }

  private static func waitForStat(_ url: URL, _ key: String, atLeast minimum: Int) async throws {
    try await waitUntil("Server stat \(key)") {
      let snapshot = try await stats(url)
      return snapshot[key, default: 0] >= minimum
    }
  }

  private static func waitUntil(_ message: String, condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while try await !condition() {
      guard ContinuousClock.now < deadline else { throw UploadFixtureError("Timed out: \(message)") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  private static func settledOriginalBytes(_ url: URL) async throws -> Int {
    var previous = -1
    var stableSamples = 0
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
      let snapshot = try await stats(url)
      let current = snapshot["preempt-original-bytes", default: 0]
      stableSamples = current == previous ? stableSamples + 1 : 0
      if stableSamples == 3 { return current }
      previous = current
      try await Task.sleep(for: .milliseconds(100))
    }
    throw UploadFixtureError("Original did not settle while suspended")
  }

  private static func localValidation(_ api: CatalogAPI) async throws {
    for data in [Data(), Data(repeating: 66, count: 8 * 1024 * 1024 + 1)] {
      do {
        _ = try await api.uploadOriginalPhoto(data, captureID: "invalid", capturedAt: nil, progress: { _ in })
        throw UploadFixtureError("Expected size rejection")
      } catch CatalogAPIError.server(let status, _) {
        try expect(status == 413, "Original size bound")
      }
    }
    do {
      try await api.uploadPhotoPreview(Data(repeating: 66, count: 256 * 1024 + 1), captureID: "invalid")
      throw UploadFixtureError("Expected preview size rejection")
    } catch CatalogAPIError.server(let status, _) {
      try expect(status == 413, "Preview size bound")
    }
    for seconds in [-1.0, Double.nan, Double.infinity, 253_402_300_800] {
      do {
        _ = try await api.uploadOriginalPhoto(Data([66]), captureID: "invalid",
          capturedAt: Date(timeIntervalSince1970: seconds), progress: { _ in })
        throw UploadFixtureError("Expected timestamp rejection")
      } catch CatalogAPIError.server(let status, _) {
        try expect(status == 422, "Timestamp validation")
      }
    }
  }

  private static func cancellation(_ api: CatalogAPI) async throws {
    for name in ["cancel", "cancel-body"] {
      let progress = UploadProgressRecorder()
      let upload = Task {
        try await api.uploadOriginalPhoto(Data(repeating: 66, count: name == "cancel" ? 1024 : 8 * 1024 * 1024),
          captureID: name, capturedAt: nil) { progress.record($0) }
      }
      try await Task.sleep(for: .milliseconds(100))
      let started = Date()
      upload.cancel()
      do {
        _ = try await upload.value
        throw UploadFixtureError("Expected upload cancellation")
      } catch {
        try expect(CatalogAPIError.wasCancelled(error), "Cancellation reaches the caller")
      }
      try expect(Date().timeIntervalSince(started) < 1, "Cancellation promptly resumes once")
      let recorded = progress.values
      try await Task.sleep(for: .milliseconds(50))
      try expect(progress.values == recorded, "Progress stops after cancellation")
    }
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await api.uploadOriginalPhoto(Data([66]), captureID: "cancelled", capturedAt: nil, progress: { _ in })
    }
    do {
      _ = try await cancelled.value
      throw UploadFixtureError("Expected cancellation before start")
    } catch is CancellationError {}
  }

  private static func transportFailures(_ api: CatalogAPI, url: URL) async throws {
    for name in ["large-response", "unknown-response"] {
      do {
        _ = try await api.uploadOriginalPhoto(Data([66]), captureID: name, capturedAt: nil, progress: { _ in })
        throw UploadFixtureError("Expected response size rejection")
      } catch let error as URLError {
        try expect(error.code == .dataLengthExceedsMaximum, "Bound response bytes even without Content-Length")
      }
    }
    var request = URLRequest(url: url.appendingPathComponent("api/photos/timeout"))
    request.httpMethod = "POST"
    request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
    let started = Date()
    do {
      _ = try await PhotoHTTPUploader.upload(for: request, from: Data([66]), requestTimeout: 0.2,
        resourceTimeout: 1, progress: { _ in })
      throw UploadFixtureError("Expected bounded timeout")
    } catch let error as URLError {
      try expect(error.code == .timedOut && Date().timeIntervalSince(started) < 2, "Finite transport timer")
    }
    do {
      _ = try await api.uploadOriginalPhoto(Data([66]), captureID: "disconnect", capturedAt: nil, progress: { _ in })
      throw UploadFixtureError("Expected connection error")
    } catch is URLError {}
    do {
      _ = try await api.uploadOriginalPhoto(Data([66]), captureID: "redirect", capturedAt: nil, progress: { _ in })
      throw UploadFixtureError("Expected redirect rejection")
    } catch CatalogAPIError.server(let status, _) {
      try expect(status == 307, "Redirect cannot forward photo bytes")
    }
    let (data, _) = try await URLSession.shared.data(from: url.appendingPathComponent("stats"))
    let stats = try JSONDecoder().decode([String: Int].self, from: data)
    try expect(stats["leaked"] == 0, "No redirected body was sent")
  }

  static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw UploadFixtureError(message) }
  }
}

private struct UploadFixtureError: Error {
  let message: String
  init(_ message: String) { self.message = message }
}

private final class UploadProgressRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [Double] = []
  var values: [Double] { lock.withLock { recorded } }
  func record(_ value: Double) { lock.withLock { recorded.append(value) } }

  func validate(intermediate: Bool) throws {
    let snapshot = values
    try PhotoHTTPUploaderTests.expect(!snapshot.isEmpty && snapshot.last == 1, "Actual body bytes reach 100%")
    try PhotoHTTPUploaderTests.expect(snapshot.allSatisfy { $0.isFinite && $0 > 0 && $0 <= 1 }, "Progress is bounded")
    try PhotoHTTPUploaderTests.expect(zip(snapshot, snapshot.dropFirst()).allSatisfy { $0 < $1 }, "Progress is monotonic")
    if intermediate {
      try PhotoHTTPUploaderTests.expect(snapshot.contains { $0 > 0 && $0 < 1 }, "Real intermediate body progress")
    }
  }
}

private final class UploadPauseRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [Bool] = []
  var values: [Bool] { lock.withLock { recorded } }
  func record(_ value: Bool) { lock.withLock { recorded.append(value) } }
}
#endif
