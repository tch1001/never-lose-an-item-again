import Foundation
import CoreGraphics

struct CatalogItem: Identifiable, Codable, Sendable {
  let id: String
  let name: String
  let suggestedName: String
  let category: String
  let reviewed: Bool
  let thumbnailUrl: String?
  let firstSeen: Date
  let lastSeen: Date
  let sightingCount: Int
  let timestampProvenance: String?

  var isLastSeenEstimated: Bool {
    timestampProvenance == "import_time" || timestampProvenance == "exif_assumed_asia_singapore"
  }
}

struct CatalogSighting: Identifiable, Codable, Sendable {
  let id: String
  let itemId: String
  let sourceId: String
  let observedAt: Date
  let timestampProvenance: String?
  let videoTimeSeconds: Double?
  let thumbnailUrl: String?
  let contextUrl: String?
  let maskUrl: String?
  let videoUrl: String?
  let bbox: [Double]
  let confidence: Double?

  var isImportEstimate: Bool { timestampProvenance == "import_time" }

  var timestampLabel: String? {
    switch timestampProvenance {
    case "exif_assumed_asia_singapore": return "Camera time · Singapore timezone assumed"
    case "import_time": return "Estimated from import time"
    case "phone_receipt": return "Time received by iPhone"
    case nil: return "Recording time unavailable"
    default: return nil
    }
  }

  var normalizedBoundingBox: CGRect? {
    guard bbox.count == 4, bbox.allSatisfy(\.isFinite), bbox[2] > 0, bbox[3] > 0 else { return nil }
    let left = max(0, bbox[0])
    let top = max(0, bbox[1])
    let right = min(1, bbox[0] + bbox[2])
    let bottom = min(1, bbox[1] + bbox[3])
    guard left < right, top < bottom else { return nil }
    return CGRect(x: left, y: top, width: right - left, height: bottom - top)
  }

  var videoOffset: String? {
    guard let seconds = videoTimeSeconds, seconds.isFinite,
          seconds >= 0, seconds < Double(Int.max) else { return nil }
    let wholeSeconds = Int(seconds)
    let minutes = wholeSeconds / 60 % 60
    let remainder = wholeSeconds % 60
    let hours = wholeSeconds / 3600
    if hours > 0 {
      return String(format: "%lld:%02lld:%02lld", hours, minutes, remainder)
    }
    return String(format: "%lld:%02lld", minutes, remainder)
  }
}

struct CatalogSource: Identifiable, Decodable, Sendable {
  enum Status: String, Decodable, Sendable {
    case queued, processing, complete, failed

    var isPending: Bool { self == .queued || self == .processing }
  }

  let id: String
  let filename: String
  let status: Status
  let progress: Double
  let error: String?
  let createdAt: Date
  let processedFrames: Int
  let itemCount: Int
}

struct CatalogPage: Codable, Sendable {
  let items: [CatalogItem]
  let categories: [String]
  let total: Int

  func matching(_ filter: CatalogFilter) -> CatalogPage {
    let query = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
    let matches = items.filter { item in
      (!filter.needsReview || !item.reviewed)
        && (filter.category == nil || filter.category == item.category)
        && (query.isEmpty || [item.name, item.suggestedName, item.category].contains {
          $0.localizedCaseInsensitiveContains(query)
        })
    }
    return CatalogPage(items: matches, categories: categories, total: matches.count)
  }
}

struct CatalogItemDetail: Codable, Sendable {
  let item: CatalogItem
  let sightings: [CatalogSighting]
}

struct CatalogFilter: Equatable, Sendable {
  var query = ""
  var category: String?
  var needsReview = false
}

struct CatalogAPI: Sendable {
  private struct ServerError: Decodable { let detail: String }

  static let defaultServer = Bundle.main.object(forInfoDictionaryKey: "CatalogServerURL") as? String ?? ""
  static let serverPreference = "catalog.serviceBaseURL"
  static let suggestedCategories = [
    "Electronics", "Keys & wallets", "Kitchen", "Clothing",
    "Tools", "Personal", "Furniture", "Other",
  ]

  let baseURL: URL
  private let session: URLSession
  private let uploadSession: URLSession
  private let photoUploadScheduler: PhotoUploadPriorityScheduler
  private var pageCacheKey: String { baseURL.absoluteString + "/catalog-page-v1" }
  private func detailCacheKey(_ id: String) -> String { baseURL.absoluteString + "/catalog-detail-v1/" + id }
  private static let transport: URLSession = {
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 8
    configuration.timeoutIntervalForResource = 20
    configuration.httpMaximumConnectionsPerHost = 4
    return URLSession(configuration: configuration)
  }()
  private static let uploadTransport: URLSession = {
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 300
    configuration.timeoutIntervalForResource = 600
    configuration.httpMaximumConnectionsPerHost = 4
    return URLSession(configuration: configuration)
  }()

  init(
    baseURL: URL, session: URLSession? = nil,
    photoUploadScheduler: PhotoUploadPriorityScheduler = .shared
  ) {
    self.baseURL = baseURL
    self.session = session ?? Self.transport
    self.uploadSession = session ?? Self.uploadTransport
    self.photoUploadScheduler = photoUploadScheduler
  }

  static func serverURL(from text: String) -> URL? {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let address = value.contains("://") ? value : "https://\(value)"
    guard !value.isEmpty,
          let components = URLComponents(string: address),
          let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
          let host = components.host, !host.isEmpty, !host.contains(where: \.isWhitespace),
          components.user == nil, components.password == nil,
          components.query == nil, components.fragment == nil,
          components.path.isEmpty || components.path == "/",
          components.port.map({ (1...65535).contains($0) }) ?? true
    else { return nil }
    return components.url
  }

  func mediaURL(_ location: String?) -> URL? {
    guard let location, !location.isEmpty,
          let url = URL(string: location, relativeTo: baseURL)?.absoluteURL,
          url.scheme?.lowercased() == baseURL.scheme?.lowercased(),
          url.host?.lowercased() == baseURL.host?.lowercased(),
          url.port == baseURL.port,
          url.user == nil, url.password == nil else { return nil }
    return url
  }

  func items(matching filter: CatalogFilter = CatalogFilter()) async throws -> CatalogPage {
    let generation = await CatalogCache.shared.generation(for: pageCacheKey)
    var query: [URLQueryItem] = []
    let term = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
    if !term.isEmpty { query.append(URLQueryItem(name: "q", value: term)) }
    if let category = filter.category { query.append(URLQueryItem(name: "category", value: category)) }
    if filter.needsReview { query.append(URLQueryItem(name: "reviewed", value: "false")) }
    let page: CatalogPage = try await send(request(path: ["api", "items"], query: query))
    try Task.checkCancellation()
    let isCurrent: Bool
    if filter == CatalogFilter() {
      isCurrent = await CatalogCache.shared.store(page, key: pageCacheKey, generation: generation)
    } else {
      isCurrent = await CatalogCache.shared.isCurrent(generation, key: pageCacheKey)
    }
    guard isCurrent else { throw CancellationError() }
    return page
  }

  func items(forSource sourceID: String) async throws -> CatalogPage {
    let generation = await CatalogCache.shared.generation(for: pageCacheKey)
    let page: CatalogPage = try await send(request(path: ["api", "sources", sourceID, "items"]))
    try Task.checkCancellation()
    guard await CatalogCache.shared.isCurrent(generation, key: pageCacheKey) else {
      throw CancellationError()
    }
    return page
  }

  func detail(for id: String) async throws -> CatalogItemDetail {
    let key = detailCacheKey(id)
    let generation = await CatalogCache.shared.generation(for: key)
    let detail: CatalogItemDetail
    do {
      detail = try await send(request(path: ["api", "items", id]))
    } catch {
      if case CatalogAPIError.server(status: 404, detail: _) = error {
        try Task.checkCancellation()
        guard await CatalogCache.shared.remove(key: key, generation: generation) else {
          throw CancellationError()
        }
      }
      throw error
    }
    try Task.checkCancellation()
    guard await CatalogCache.shared.store(detail, key: key, generation: generation) else {
      throw CancellationError()
    }
    return detail
  }

  func cachedItems() async -> CatalogSnapshot<CatalogPage>? {
    await CatalogCache.shared.load(CatalogPage.self, key: pageCacheKey)
  }

  func cachedDetail(for id: String) async -> CatalogSnapshot<CatalogItemDetail>? {
    await CatalogCache.shared.load(CatalogItemDetail.self, key: detailCacheKey(id))
  }

  func edit(_ id: String, name: String?, category: String?, reviewed: Bool?) async throws -> CatalogItem {
    struct Edit: Encodable {
      let name: String?
      let category: String?
      let reviewed: Bool?
    }

    var request = try self.request(path: ["api", "items", id], method: "PATCH")
    try setJSON(Edit(name: name, category: category, reviewed: reviewed), on: &request)
    let item: CatalogItem = try await send(request)
    await CatalogCache.shared.invalidate(keys: [pageCacheKey, detailCacheKey(id)])
    return item
  }

  func merge(_ id: String, into target: String) async throws -> CatalogItem {
    struct Merge: Encodable { let targetItemId: String }

    var request = try self.request(path: ["api", "items", id, "merge"], method: "POST")
    try setJSON(Merge(targetItemId: target), on: &request)
    let item: CatalogItem = try await send(request)
    await CatalogCache.shared.invalidate(keys: [pageCacheKey, detailCacheKey(id), detailCacheKey(target)])
    return item
  }

  func sources() async throws -> [CatalogSource] {
    struct Sources: Decodable { let sources: [CatalogSource] }

    let response: Sources = try await send(request(path: ["api", "sources"]))
    return response.sources
  }

  func uploadVideo(at fileURL: URL, recordedAt: Date?) async throws -> CatalogSource {
    let boundary = "GlassesVision-\(UUID().uuidString)"
    var request = try self.request(path: ["api", "videos"], method: "POST")
    request.timeoutInterval = 300
    request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

    let staging = Task.detached(priority: .userInitiated) {
      try CatalogMultipart.stage(fileURL, recordedAt: recordedAt, boundary: boundary)
    }
    let body = try await withTaskCancellationHandler {
      try await staging.value
    } onCancel: {
      staging.cancel()
    }
    defer { try? FileManager.default.removeItem(at: body) }
    try Task.checkCancellation()
    let (data, response) = try await uploadSession.upload(for: request, fromFile: body)
    return try decode(data, response: response)
  }

  func source(for id: String) async throws -> CatalogSource {
    try await send(request(path: ["api", "sources", id]))
  }

  func retryProcessing(for sourceID: String) async throws -> CatalogSource {
    try Task.checkCancellation()
    let source: CatalogSource = try await send(request(path: ["api", "sources", sourceID, "retry"], method: "POST"))
    try Task.checkCancellation()
    return source
  }

  func reservePhotoPreview() -> PhotoUploadPriorityScheduler.PreviewReservation {
    photoUploadScheduler.reservePreview()
  }

  var isPhotoUploadPaused: Bool { photoUploadScheduler.isPaused }

  func uploadPhotoPreview(
    _ data: Data, captureID: String, progress: @escaping @Sendable (Double) -> Void = { _ in }
  ) async throws {
    let reservation = reservePhotoPreview()
    defer { reservation.release() }
    try Task.checkCancellation()
    guard !data.isEmpty, data.count <= 256 * 1024 else {
      throw CatalogAPIError.server(status: 413, detail: "Preview must contain JPEG data, at most 256 KiB.")
    }
    var request = try self.request(path: ["api", "photo-previews", captureID], method: "PUT")
    request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
    struct PreviewReceipt: Decodable { let captureId: String }
    let (body, response) = try await PhotoHTTPUploader.upload(for: request, from: data,
      configuration: uploadSession.configuration, requestTimeout: 30, resourceTimeout: 60,
      priority: .preview, scheduler: photoUploadScheduler, progress: progress)
    try Task.checkCancellation()
    let receipt: PreviewReceipt = try decode(body, response: response)
    guard receipt.captureId == captureID else { throw CatalogAPIError.unexpectedResponse }
  }

  func uploadOriginalPhoto(
    _ data: Data, captureID: String, capturedAt: Date?,
    onPauseChanged: (@Sendable (Bool) -> Void)? = nil,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> String {
    guard !data.isEmpty, data.count <= 8 * 1024 * 1024 else {
      throw CatalogAPIError.server(status: 413, detail: "Photo must contain JPEG data, at most 8 MiB.")
    }
    var request = try self.request(path: ["api", "photos", captureID], method: "POST")
    request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
    if let capturedAt {
      let milliseconds = capturedAt.timeIntervalSince1970 * 1000
      guard milliseconds.isFinite, milliseconds >= 0, milliseconds < 253_402_300_800_000 else {
        throw CatalogAPIError.server(status: 422, detail: "Invalid photo capture timestamp.")
      }
      request.setValue(String(milliseconds), forHTTPHeaderField: "X-Captured-At-Unix-Milliseconds")
    }
    struct PhotoReceipt: Decodable {
      let sourceId: String
      let queuedForInference: Bool
    }
    let (body, response) = try await PhotoHTTPUploader.upload(for: request, from: data,
      configuration: uploadSession.configuration, scheduler: photoUploadScheduler,
      onPauseChanged: onPauseChanged, progress: progress)
    try Task.checkCancellation()
    let receipt: PhotoReceipt = try decode(body, response: response)
    guard !receipt.sourceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw CatalogAPIError.unexpectedResponse
    }
    return receipt.sourceId
  }

  func uploadedPhotoSourceID(_ captureID: String) async throws -> String? {
    struct Receipt: Decodable { let sourceId: String? }
    let receipt: Receipt = try await send(request(path: ["api", "photo-previews", captureID]))
    return receipt.sourceId
  }

  private func request(
    path: [String], query: [URLQueryItem] = [], method: String = "GET"
  ) throws -> URLRequest {
    guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
      throw CatalogAPIError.invalidURL
    }
    let pathCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    let escaped = try path.map { component in
      guard !component.isEmpty, component != ".", component != "..",
            let value = component.addingPercentEncoding(withAllowedCharacters: pathCharacters) else {
        throw CatalogAPIError.invalidURL
      }
      return value
    }
    components.percentEncodedPath = "/" + escaped.joined(separator: "/")
    components.queryItems = query.isEmpty ? nil : query
    if let encodedQuery = components.percentEncodedQuery {
      components.percentEncodedQuery = encodedQuery.replacingOccurrences(of: "+", with: "%2B")
    }
    guard let url = components.url else { throw CatalogAPIError.invalidURL }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
    request.httpMethod = method
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    return request
  }

  private func setJSON<Body: Encodable>(_ body: Body, on request: inout URLRequest) throws {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    request.httpBody = try encoder.encode(body)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
  }

  private func send<Response: Decodable>(_ request: URLRequest) async throws -> Response {
    let started = ProcessInfo.processInfo.systemUptime
    let (data, response) = try await session.data(for: request)
    let result: Response = try decode(data, response: response)
    NSLog("[Catalog] %@ %.3fs, %d bytes", request.url?.path ?? "request",
      ProcessInfo.processInfo.systemUptime - started, data.count)
    return result
  }

  private func decode<Response: Decodable>(_ data: Data, response: URLResponse) throws -> Response {
    guard let http = response as? HTTPURLResponse else { throw CatalogAPIError.unexpectedResponse }
    guard (200..<300).contains(http.statusCode) else {
      let detail = try? JSONDecoder().decode(ServerError.self, from: data).detail
      throw CatalogAPIError.server(status: http.statusCode, detail: detail)
    }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let wholeSeconds = ISO8601DateFormatter()
    wholeSeconds.formatOptions = .withInternetDateTime
    decoder.dateDecodingStrategy = .custom { decoder in
      let container = try decoder.singleValueContainer()
      let timestamp = try container.decode(String.self)
      if let date = fractional.date(from: timestamp) ?? wholeSeconds.date(from: timestamp) { return date }
      throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO 8601 timestamp")
    }
    do {
      return try decoder.decode(Response.self, from: data)
    } catch {
      throw CatalogAPIError.unexpectedResponse
    }
  }
}

enum CatalogAPIError: LocalizedError {
  case invalidURL
  case unexpectedResponse
  case server(status: Int, detail: String?)

  var errorDescription: String? {
    switch self {
    case .invalidURL:
      return "The catalog address is invalid."
    case .unexpectedResponse:
      return "The catalog service sent a response the app couldn’t read."
    case .server(let status, let detail):
      switch status {
      case 404: return "This catalog entry is no longer available."
      case 413: return detail ?? "This file is larger than the server’s upload limit."
      case 400, 409, 415, 422: return detail ?? "The catalog service couldn’t complete the request."
      case 500...599: return "The catalog service is having trouble. Try again in a moment."
      default: return "The catalog service couldn’t complete the request."
      }
    }
  }

  static func message(for error: Error) -> String {
    if let error = error as? URLError {
      if error.code == .cancelled { return "The request was canceled." }
      return "The catalog service couldn’t be reached. Open Tailscale and check that this iPhone is connected to the same tailnet as the server, then try again."
    }
    return error.localizedDescription
  }

  static func wasCancelled(_ error: Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
  }
}

enum CatalogMultipart {
  static func stage(_ source: URL, recordedAt: Date?, boundary: String) throws -> URL {
    let hasAccess = source.startAccessingSecurityScopedResource()
    defer { if hasAccess { source.stopAccessingSecurityScopedResource() } }
    let body = FileManager.default.temporaryDirectory.appendingPathComponent("\(boundary).upload")
    guard FileManager.default.createFile(atPath: body.path, contents: nil) else {
      throw CocoaError(.fileWriteUnknown)
    }

    do {
      let destination = try FileHandle(forWritingTo: body)
      defer { try? destination.close() }
      if let recordedAt {
        let timestamp = ISO8601DateFormatter().string(from: recordedAt)
        try destination.write(contentsOf: Data(
          "--\(boundary)\r\nContent-Disposition: form-data; name=\"recorded_at\"\r\n\r\n\(timestamp)\r\n".utf8
        ))
      }

      let fileName = source.lastPathComponent
        .components(separatedBy: CharacterSet(charactersIn: "\"\\").union(.controlCharacters))
        .joined(separator: "_")
      let contentType: String
      switch source.pathExtension.lowercased() {
      case "mov": contentType = "video/quicktime"
      case "mp4", "m4v": contentType = "video/mp4"
      default: contentType = "application/octet-stream"
      }
      let header = "--\(boundary)\r\n"
        + "Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n"
        + "Content-Type: \(contentType)\r\n\r\n"
      try destination.write(contentsOf: Data(header.utf8))

      let input = try FileHandle(forReadingFrom: source)
      defer { try? input.close() }
      while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty {
        try Task.checkCancellation()
        try destination.write(contentsOf: chunk)
      }
      try Task.checkCancellation()
      try destination.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
      return body
    } catch {
      try? FileManager.default.removeItem(at: body)
      throw error
    }
  }
}
