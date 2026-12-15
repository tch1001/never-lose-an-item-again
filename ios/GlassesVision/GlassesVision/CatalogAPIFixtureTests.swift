#if CATALOG_API_TESTS
import Foundation
import CoreGraphics

@main
struct CatalogAPIFixtureTests {
  static func main() async throws {
    let url = try unwrap(CatalogAPI.serverURL(from: "fixture.invalid:8443"), "Fixture server URL")
    try expect(url.absoluteString == "https://fixture.invalid:8443", "HTTPS by default")
    try expect(CatalogAPI.serverURL(from: "https://fixture.invalid/unexpected") == nil, "Root endpoint only")

    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CatalogFixtureProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let api = CatalogAPI(baseURL: url, session: session)
    let defaults = CatalogAPI(baseURL: url)
    let readTransport = try transport(defaults, label: "session")
    let uploadTransport = try transport(defaults, label: "uploadSession")
    try expect(readTransport.configuration.timeoutIntervalForResource == 20, "Preserve read resource timeout")
    try expect(uploadTransport !== readTransport && uploadTransport.configuration.timeoutIntervalForResource >= 300,
      "Uploads use a separate long-running transport")
    let injectedRead = try transport(api, label: "session")
    let injectedUpload = try transport(api, label: "uploadSession")
    try expect(injectedRead === session && injectedUpload === session, "Preserve injected session for reads and uploads")

    let page = try await api.items(matching: CatalogFilter(query: " A+B ", category: "Tools", needsReview: true))
    try expect(page.total == 1 && page.items.first?.id == "fixture-item", "Filtered catalog response")
    try expect(page.items.first?.isLastSeenEstimated == true, "Estimated catalog date")
    try expect(api.mediaURL(page.items.first?.thumbnailUrl)?.absoluteString ==
      "https://fixture.invalid:8443/media/fixture%20crop.png", "Relative media URL")
    try expect(api.mediaURL("https://elsewhere.invalid/crop.png") == nil, "Reject cross-origin media")

    _ = try await api.items()
    let sourcePage = try await api.items(forSource: "fixture-source")
    try expect(sourcePage.total == 1 && sourcePage.categories == ["Tools"], "Source-specific catalog page")
    try expect(sourcePage.items.first?.id == "fixture-target" && sourcePage.items.first?.name == "Fixture wrench"
      && sourcePage.items.first?.reviewed == true && sourcePage.items.first?.sightingCount == 3,
      "Decode current edited merge target with multiple sightings")
    let encodedSourcePage = try await api.items(forSource: "fixture source+?")
    try expect(encodedSourcePage.items.first?.id == "fixture-target", "Encode source ID as one path component")
    let emptySourcePage = try await api.items(forSource: "fixture-photo")
    try expect(emptySourcePage.items.isEmpty && emptySourcePage.categories.isEmpty && emptySourcePage.total == 0,
      "Source with no detections returns an empty page")
    do {
      _ = try await api.items(forSource: "missing")
      throw CatalogFixtureFailure(description: "Missing source must throw")
    } catch CatalogAPIError.server(let status, let detail) {
      try expect(status == 404 && detail == "Fixture error", "Missing source preserves server error")
    }
    let cachedPage = await api.cachedItems()
    try expect(cachedPage?.value.items.first?.id == "fixture-item", "Source lookups preserve the full catalog cache")

    let detail = try await api.detail(for: "fixture-item")
    let sighting = try unwrap(detail.sightings.first, "Fixture sighting")
    try expect(sighting.isImportEstimate, "Estimated sighting date")
    try expect(sighting.videoTimeSeconds == 65.375 && sighting.videoOffset == "1:05", "Fractional playback offset")
    try expect(sighting.contextUrl == nil && sighting.bbox.count == 4, "Optional media decoding")
    try expect(sighting.normalizedBoundingBox == CGRect(x: 0, y: 0.125, width: 0.25, height: 0.5),
      "Clip normalized evidence bounds to the image")
    try expect(sighting.timestampLabel == "Estimated from import time", "Import-time evidence copy is unchanged")
    let assumed = try await api.detail(for: "assumed-camera-time")
    let cameraSighting = try unwrap(assumed.sightings.first, "Camera-time sighting")
    try expect(assumed.item.isLastSeenEstimated && !cameraSighting.isImportEstimate,
      "Assumed timezone is estimated camera time, not an import-time timestamp")
    try expect(cameraSighting.timestampLabel == "Camera time · Singapore timezone assumed", "Exact camera-time evidence label")
    try expect(cameraSighting.observedAt == sighting.observedAt, "Honor the timestamp offset, not the device timezone")
    try expect(cameraSighting.confidence == nil && cameraSighting.maskUrl == nil && cameraSighting.videoUrl == nil,
      "Imported native photo crops support nullable confidence and no masks or video")
    try expect(api.mediaURL(cameraSighting.thumbnailUrl)?.path == "/media/native-crop.png", "Use the native crop")
    try timestampLabels()
    try await outOfBandRefresh(session: session, seed: page)
    try await processingRetry(api: api)

    let edited = try await api.edit("fixture-item", name: "Fixture wrench", category: nil, reviewed: true)
    try expect(edited.reviewed && edited.name == "Fixture wrench", "Review and rename")
    let merged = try await api.merge("fixture-item", into: "fixture-target")
    try expect(merged.id == "fixture-target", "Merge returns the target")
    let sources = try await api.sources()
    try expect(sources.first?.status == .processing && sources.first?.progress == 0.35, "Actual server progress")
    let photoSource = try await api.source(for: "fixture-photo")
    try expect(photoSource.status == .complete && photoSource.itemCount == 0,
      "A completed photo with no detections is not still processing")
    try await api.uploadPhotoPreview(Data([255, 216, 255, 217]), captureID: "fixture-photo.heic")

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let video = directory.appendingPathComponent("fixture\" clip.mp4")
    let fixtureBytes = Data([0, 1, 2, 3, 255])
    try fixtureBytes.write(to: video)
    let boundary = "fixture-\(UUID().uuidString)"
    let body = try CatalogMultipart.stage(video, recordedAt: Date(timeIntervalSince1970: 0), boundary: boundary)
    defer { try? FileManager.default.removeItem(at: body) }
    let multipart = try Data(contentsOf: body)
    try expect(multipart.range(of: fixtureBytes) != nil, "Preserve file bytes")
    let readable = String(decoding: multipart, as: UTF8.self)
    try expect(readable.contains("name=\"file\"; filename=\"fixture_ clip.mp4\""), "Sanitize filename")
    try expect(readable.contains("name=\"recorded_at\"\r\n\r\n1970-01-01T00:00:00Z"), "Send optional recording start")
    try expect(readable.hasSuffix("\r\n--\(boundary)--\r\n"), "Close multipart body")
    let uploaded = try await api.uploadVideo(at: video, recordedAt: nil)
    try expect(uploaded.id == "fixture-upload", "Upload uses injected fixture session")
    for merge in [false, true] {
      for fails in [false, true] {
        try await mutationRace(session: session, merge: merge, fails: fails)
      }
    }
    try await missingDetail(session: session, seed: detail, superseded: false)
    try await missingDetail(session: session, seed: detail, superseded: true)
    print("Catalog API, processing-only retry, source items, import provenance/cache refresh, upload transport, edit/merge races and guarded 404 fixtures passed.")
  }

  private static func processingRetry(api: CatalogAPI) async throws {
    for (sourceID, status) in [("retry photo+?/#", CatalogSource.Status.queued),
      ("retry-queued", .queued), ("retry-processing", .processing)] {
      let source = try await api.retryProcessing(for: sourceID)
      try expect(source.id == sourceID && source.status == status && source.error == nil,
        "Retry decodes a plain source response, including idempotent queued/processing ACKs")
    }
    for sourceID in ["retry-complete", "retry-video"] {
      do {
        _ = try await api.retryProcessing(for: sourceID)
        throw CatalogFixtureFailure(description: "Complete and non-photo retry must fail")
      } catch CatalogAPIError.server(let status, let detail) {
        try expect(status == 409 && detail == "Only failed camera photos can be retried.",
          "Preserve actionable retry conflict details")
      }
    }
    do {
      _ = try await api.retryProcessing(for: "retry-unavailable")
      throw CatalogFixtureFailure(description: "An older server without retry must fail")
    } catch CatalogAPIError.server(let status, _) {
      try expect(status == 404, "A missing retry endpoint returns its error without falling back to upload")
    }
    let cached = await api.cachedItems()
    try expect(cached?.value.items.first?.id == "fixture-item", "Retry preserves instant cached catalog")
  }

  private static func timestampLabels() throws {
    for (provenance, label, estimated) in [
      ("exif_assumed_asia_singapore", "Camera time · Singapore timezone assumed", true),
      ("import_time", "Estimated from import time", true),
      ("phone_receipt", "Time received by iPhone", false),
      ("capture_time", nil, false),
      (nil, "Recording time unavailable", false),
    ] as [(String?, String?, Bool)] {
      let item = CatalogItem(id: "timestamp", name: "Tool", suggestedName: "Tool", category: "Tools",
        reviewed: false, thumbnailUrl: nil, firstSeen: Date(), lastSeen: Date(), sightingCount: 1,
        timestampProvenance: provenance)
      let sighting = CatalogSighting(id: "timestamp", itemId: item.id, sourceId: "source", observedAt: Date(),
        timestampProvenance: provenance, videoTimeSeconds: nil, thumbnailUrl: nil, contextUrl: nil, maskUrl: nil,
        videoUrl: nil, bbox: [], confidence: nil)
      try expect(item.isLastSeenEstimated == estimated && sighting.timestampLabel == label, "Distinct timestamp provenance labels")
      try expect(sighting.isImportEstimate == (provenance == "import_time"), "Only import-time sightings are import estimates")
    }
  }

  private static func outOfBandRefresh(session: URLSession, seed: CatalogPage) async throws {
    let url = URL(string: "https://import-\(UUID().uuidString).invalid")!
    let api = CatalogAPI(baseURL: url, session: session)
    let key = url.absoluteString + "/catalog-page-v1"
    let generation = await CatalogCache.shared.generation(for: key)
    await CatalogCache.shared.store(seed, key: key, generation: generation)
    for status in [200, 503] {
      await CatalogFixtureProtocol.readGate.hold(status: status)
      let read = Task { try await api.items() }
      do {
        try await CatalogFixtureProtocol.readGate.waitForReads(1)
        let cached = await api.cachedItems()
        try expect(cached?.value.items.first?.id == (status == 200 ? "fixture-item" : "imported-item"),
          "Cached catalog remains immediately readable while refreshing")
      } catch {
        await CatalogFixtureProtocol.readGate.release()
        throw error
      }
      await CatalogFixtureProtocol.readGate.release()
      do {
        let fresh = try await read.value
        try expect(status == 200 && fresh.items.first?.id == "imported-item", "Refresh includes out-of-band import")
      } catch CatalogAPIError.server(let responseStatus, _) {
        try expect(responseStatus == 503 && status == 503, "Refresh can fail without evicting saved catalog")
      }
      let saved = await api.cachedItems()
      try expect(saved?.value.items.first?.id == "imported-item", "Fresh imported catalog is retained, including after offline refresh")
    }
    await clearFixtureCache(url)
  }

  private static func transport(_ api: CatalogAPI, label: String) throws -> URLSession {
    try unwrap(Mirror(reflecting: api).children.first { $0.label == label }?.value as? URLSession,
      "Catalog transport \(label)")
  }

  private static func mutationRace(session: URLSession, merge: Bool, fails: Bool) async throws {
    let url = URL(string: "https://\(fails ? "failed-" : "race-")\(UUID().uuidString).invalid")!
    let api = CatalogAPI(baseURL: url, session: session)
    _ = try await api.items()
    _ = try await api.detail(for: "fixture-item")
    _ = try await api.detail(for: "fixture-target")
    await CatalogFixtureProtocol.readGate.hold()
    let reads = [
      Task { _ = try await api.items() },
      Task { _ = try await api.items(matching: CatalogFilter(query: " A+B ", category: "Tools", needsReview: true)) },
      Task { _ = try await api.detail(for: "fixture-item") },
      Task { _ = try await api.detail(for: "fixture-target") },
      Task { _ = try await api.items(forSource: "fixture-source") },
    ]
    do {
      try await CatalogFixtureProtocol.readGate.waitForReads(5)
      var mutationFailed = false
      do {
        if merge {
          _ = try await api.merge("fixture-item", into: "fixture-target")
        } else {
          _ = try await api.edit("fixture-item", name: "Fixture wrench", category: nil, reviewed: true)
        }
      } catch CatalogAPIError.server(let status, _) where fails && status == 500 {
        mutationFailed = true
      }
      try expect(mutationFailed == fails, "Expected mutation outcome")
    } catch {
      await CatalogFixtureProtocol.readGate.release()
      throw error
    }
    await CatalogFixtureProtocol.readGate.release()
    for (index, read) in reads.enumerated() {
      let shouldCancel = !fails && (merge || index != 3)
      do {
        try await read.value
        try expect(!shouldCancel, "Superseded GET must not return its old response")
      } catch is CancellationError {
        try expect(shouldCancel, "Failed mutations and unrelated keys must preserve reads")
      }
    }
    let page = await api.cachedItems()
    let source = await api.cachedDetail(for: "fixture-item")
    let target = await api.cachedDetail(for: "fixture-target")
    try expect((page == nil) == !fails && (source == nil) == !fails, "Old reads cannot resurrect invalidated cache")
    try expect((target == nil) == (merge && !fails), "Merge invalidates both details; edit preserves unrelated detail")
    _ = try await api.items()
    _ = try await api.detail(for: "fixture-item")
    let fresh = await api.cachedItems()
    try expect(fresh != nil, "Reads after invalidation can populate the cache")
    await clearFixtureCache(url)
  }

  private static func missingDetail(session: URLSession, seed: CatalogItemDetail, superseded: Bool) async throws {
    let url = URL(string: "https://missing-\(UUID().uuidString).invalid")!
    let api = CatalogAPI(baseURL: url, session: session)
    let key = url.absoluteString + "/catalog-detail-v1/fixture-item"
    let generation = await CatalogCache.shared.generation(for: key)
    await CatalogCache.shared.store(seed, key: key, generation: generation)
    await CatalogFixtureProtocol.readGate.hold(status: 404)
    let read = Task { try await api.detail(for: "fixture-item") }
    do {
      try await CatalogFixtureProtocol.readGate.waitForReads(1)
      if superseded {
        let edited = try await api.edit("fixture-item", name: "Fixture wrench", category: nil, reviewed: true)
        let current = await CatalogCache.shared.generation(for: key)
        await CatalogCache.shared.store(CatalogItemDetail(item: edited, sightings: []), key: key, generation: current)
      }
    } catch {
      await CatalogFixtureProtocol.readGate.release()
      throw error
    }
    await CatalogFixtureProtocol.readGate.release()
    do {
      _ = try await read.value
      throw CatalogFixtureFailure(description: "Missing detail must throw")
    } catch is CancellationError {
      try expect(superseded, "Old 404 becomes cancellation")
    } catch CatalogAPIError.server(let status, _) {
      try expect(status == 404 && !superseded, "Current 404 reaches the UI")
    }
    let cached = await api.cachedDetail(for: "fixture-item")
    try expect(superseded ? cached?.value.item.name == "Fixture wrench" : cached == nil,
      "Only a current 404 removes the cached detail")
    await clearFixtureCache(url)
  }

  private static func clearFixtureCache(_ url: URL) async {
    await CatalogCache.shared.invalidate(keys: ["/catalog-page-v1", "/catalog-detail-v1/fixture-item",
      "/catalog-detail-v1/fixture-target"].map { url.absoluteString + $0 })
  }

  static func expect(_ condition: @autoclosure () -> Bool, _ description: String) throws {
    if !condition() { throw CatalogFixtureFailure(description: description) }
  }

  static func unwrap<Value>(_ value: Value?, _ description: String) throws -> Value {
    guard let value else { throw CatalogFixtureFailure(description: description) }
    return value
  }
}

private struct CatalogFixtureFailure: Error, CustomStringConvertible {
  let description: String
}

private final class CatalogFixtureProtocol: URLProtocol {
  static let readGate = CatalogReadGate()
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    do {
      let url = try CatalogAPIFixtureTests.unwrap(request.url, "Request URL")
      let payload = try reply(for: url)
      Task {
        let status: Int
        if request.httpMethod == "GET" {
          status = url.path == "/api/sources/missing/items" ? 404 : await Self.readGate.responseStatus()
        } else if ["/api/sources/retry-complete/retry", "/api/sources/retry-video/retry"].contains(url.path) {
          status = 409
        } else if url.path == "/api/sources/retry-unavailable/retry" {
          status = 404
        } else {
          status = url.host?.hasPrefix("failed-") == true ? 500 : 200
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
          headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let failure = status == 409 ? "{\"detail\":\"Only failed camera photos can be retried.\"}" : "{\"detail\":\"Fixture error\"}"
        client?.urlProtocol(self, didLoad: Data((status == 200 ? payload : failure).utf8))
        client?.urlProtocolDidFinishLoading(self)
      }
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }

  private func reply(for url: URL) throws -> String {
    if request.httpMethod == "POST", url.lastPathComponent == "retry" {
      try CatalogAPIFixtureTests.expect(request.httpBody?.isEmpty != false && request.httpBodyStream == nil,
        "Processing retry has no JSON, multipart or original-photo body")
      try CatalogAPIFixtureTests.expect(url.query == nil && url.fragment == nil
        && request.value(forHTTPHeaderField: "Accept") == "application/json", "Retry is an unfiltered JSON source request")
      let encodedPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath
      let sourceID: String
      if encodedPath == "/api/sources/retry%20photo%2B%3F%2F%23/retry" {
        sourceID = "retry photo+?/#"
      } else {
        sourceID = url.deletingLastPathComponent().lastPathComponent
        try CatalogAPIFixtureTests.expect(["retry-queued", "retry-processing", "retry-complete", "retry-video", "retry-unavailable"].contains(sourceID),
          "Retry source ID must be encoded as one path component")
      }
      let status = sourceID == "retry-processing" ? "processing" : "queued"
      return """
        {"id":"\(sourceID)","filename":"Photo","status":"\(status)","progress":0,
         "error":null,"created_at":"2026-12-14T00:00:00Z","processed_frames":0,"item_count":0}
        """
    }
    switch (request.httpMethod, url.path) {
    case ("GET", "/api/items"):
      let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery
      try CatalogAPIFixtureTests.expect(query == nil || query == "q=A%2BB&category=Tools&reviewed=false", "Encoded search filters")
      if url.host?.hasPrefix("import-") == true {
        return "{\"items\":[\(item(id: "imported-item", provenance: "exif_assumed_asia_singapore"))],\"categories\":[\"Tools\"],\"total\":1}"
      }
      return """
        {"items":[\(item())],"categories":["Tools"],"total":1}
        """
    case ("GET", "/api/items/fixture-item"):
      return """
        {
          "item": \(item()),
          "sightings": [{
            "id":"fixture-sighting", "item_id":"fixture-item", "source_id":"fixture-source",
            "observed_at":"2026-12-13T00:00:00.125000+00:00", "timestamp_provenance":"import_time",
            "video_time_seconds":65.375, "thumbnail_url":null, "context_url":null, "mask_url":null,
            "video_url":"/media/fixture.mp4", "bbox":[-0.125,0.125,0.375,0.5], "confidence":null
          }]
        }
        """
    case ("GET", "/api/items/fixture-target"):
      return "{\"item\":\(item(id: "fixture-target")),\"sightings\":[]}"
    case ("GET", "/api/items/assumed-camera-time"):
      return """
        {"item":\(item(id: "assumed-camera-time", provenance: "exif_assumed_asia_singapore")),
         "sightings":[{"id":"native-sighting","item_id":"assumed-camera-time","source_id":"fixture-photo",
          "observed_at":"2026-12-13T08:00:00.125000+08:00","timestamp_provenance":"exif_assumed_asia_singapore",
          "video_time_seconds":null,"thumbnail_url":"/media/native-crop.png","context_url":null,"mask_url":null,
          "video_url":null,"bbox":[0.1,0.1,0.5,0.5],"confidence":null}]}
        """
    case ("PATCH", "/api/items/fixture-item"):
      let body = try jsonBody()
      try CatalogAPIFixtureTests.expect(body["name"] as? String == "Fixture wrench", "Send edited name")
      try CatalogAPIFixtureTests.expect(body["reviewed"] as? Bool == true, "Send review state")
      try CatalogAPIFixtureTests.expect(body["category"] == nil, "Omit unchanged category")
      return item(name: "Fixture wrench", reviewed: true)
    case ("POST", "/api/items/fixture-item/merge"):
      let body = try jsonBody()
      try CatalogAPIFixtureTests.expect(body["target_item_id"] as? String == "fixture-target", "Snake-case merge target")
      return item(id: "fixture-target")
    case ("GET", "/api/sources"):
      return """
        {"sources":[{
          "id":"fixture-source", "filename":"fixture.mp4", "status":"processing", "progress":0.35,
          "error":null, "created_at":"2026-12-13T00:00:00Z", "processed_frames":2, "item_count":1
        }]}
        """
    case ("GET", "/api/sources/fixture-photo"):
      return """
        {"id":"fixture-photo", "filename":"Photo", "status":"complete", "progress":1,
         "error":null, "created_at":"2026-12-14T00:00:00Z", "processed_frames":1, "item_count":0}
        """
    case ("GET", "/api/sources/fixture-source/items"), ("GET", "/api/sources/fixture source+?/items"):
      try CatalogAPIFixtureTests.expect(url.query == nil, "Source lookup has no search filters")
      if url.path.contains("fixture source") {
        try CatalogAPIFixtureTests.expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ==
          "/api/sources/fixture%20source%2B%3F/items", "Percent-encode source ID")
      }
      return """
        {"items":[\(item(id: "fixture-target", name: "Fixture wrench", reviewed: true, sightingCount: 3))],
         "categories":["Tools"],"total":1}
        """
    case ("GET", "/api/sources/fixture-photo/items"):
      return "{\"items\":[],\"categories\":[],\"total\":0}"
    case ("GET", "/api/sources/missing/items"):
      return "{}"
    case ("PUT", "/api/photo-previews/fixture-photo.heic"):
      try CatalogAPIFixtureTests.expect(request.value(forHTTPHeaderField: "Content-Type") == "image/jpeg",
        "Preview is a JPEG, not the original")
      return "{\"capture_id\":\"fixture-photo.heic\",\"preview_url\":\"/media/preview.jpg\"}"
    case ("POST", "/api/videos"):
      try CatalogAPIFixtureTests.expect(request.timeoutInterval == 300, "Upload request timeout")
      try CatalogAPIFixtureTests.expect(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true,
        "Upload multipart content type")
      return """
        {"id":"fixture-upload", "filename":"fixture.mp4", "status":"queued", "progress":0,
         "error":null, "created_at":"2026-12-13T00:00:00Z", "processed_frames":0, "item_count":0}
        """
    default:
      throw CatalogFixtureFailure(description: "Unexpected route \(request.httpMethod ?? "") \(url.path)")
    }
  }

  private func item(id: String = "fixture-item", name: String = "Fixture tool", reviewed: Bool = false,
    sightingCount: Int = 1, provenance: String = "import_time") -> String {
    """
    {
      "id":"\(id)", "name":"\(name)", "suggested_name":"tool", "category":"Tools",
      "reviewed":\(reviewed), "thumbnail_url":"/media/fixture%20crop.png", "timestamp_provenance":"\(provenance)",
      "first_seen":"2026-12-13T00:00:00Z", "last_seen":"2026-12-13T00:00:00.125000+00:00", "sighting_count":\(sightingCount)
    }
    """
  }

  private func jsonBody() throws -> [String: Any] {
    var data = request.httpBody ?? Data()
    if data.isEmpty, let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }
      let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
      defer { buffer.deallocate() }
      var size = stream.read(buffer, maxLength: 256)
      while size > 0 {
        data.append(buffer, count: size)
        size = stream.read(buffer, maxLength: 256)
      }
    }
    let decoded = try JSONSerialization.jsonObject(with: data)
    return try CatalogAPIFixtureTests.unwrap(decoded as? [String: Any], "JSON request body")
  }
}

private actor CatalogReadGate {
  private var holding = false
  private var status = 200
  private var pending: [CheckedContinuation<Void, Never>] = []

  func hold(status: Int = 200) {
    holding = true
    self.status = status
  }

  func responseStatus() async -> Int {
    guard holding else { return 200 }
    let response = status
    await withCheckedContinuation { pending.append($0) }
    return response
  }

  func waitForReads(_ count: Int) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while pending.count < count {
      guard ContinuousClock.now < deadline else {
        throw CatalogFixtureFailure(description: "Timed out waiting for fixture GETs")
      }
      try await Task.sleep(for: .milliseconds(1))
    }
  }

  func release() {
    holding = false
    let waiting = pending
    pending.removeAll()
    for continuation in waiting { continuation.resume() }
  }
}
#endif
