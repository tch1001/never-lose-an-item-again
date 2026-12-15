import Foundation
import Observation

@Observable
@MainActor
final class PipelinePhotoItems {
  struct Key: Hashable {
    let photoID: String
    let sourceID: String
    let serverBaseURL: URL

    init?(entry: PhotoPipelineEntry) {
      guard let sourceID = entry.sourceID, !sourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        let serverBaseURL = entry.serverBaseURL,
        CatalogAPI.serverURL(from: serverBaseURL.absoluteString) != nil else { return nil }
      photoID = entry.id
      self.sourceID = sourceID
      self.serverBaseURL = serverBaseURL
    }
  }

  struct Snapshot {
    var items: [CatalogItem]?
    var stage: PhotoPipelineStage?
    var reportedCount: Int?
    var loadedAt: Date?
    var requestID: UUID?
    var error: String?

    var isLoading: Bool { requestID != nil }
  }

  private var snapshots: [Key: Snapshot] = [:]
  @ObservationIgnored private let fetchItems: @Sendable (URL, String) async throws -> CatalogPage
  private(set) var revision = 0

  init(fetchItems: @escaping @Sendable (URL, String) async throws -> CatalogPage = { serverBaseURL, sourceID in
    try await CatalogAPI(baseURL: serverBaseURL).items(forSource: sourceID)
  }) {
    self.fetchItems = fetchItems
  }

  func snapshot(for entry: PhotoPipelineEntry) -> Snapshot? {
    guard let key = Key(entry: entry) else { return nil }
    return snapshots[key]
  }

  func itemCount(for entry: PhotoPipelineEntry) -> Int? {
    guard let snapshot = snapshot(for: entry), snapshot.loadedAt != nil,
      snapshot.stage == entry.stage, snapshot.reportedCount == entry.itemCount else { return entry.itemCount }
    return snapshot.items?.count ?? entry.itemCount
  }

  func invalidate(serverBaseURL: URL) {
    for key in Array(snapshots.keys) where Self.sameServer(key.serverBaseURL, serverBaseURL) {
      snapshots[key]?.loadedAt = nil
      snapshots[key]?.requestID = nil
      snapshots[key]?.error = nil
    }
    revision += 1
  }

  func load(_ entry: PhotoPipelineEntry, force: Bool = false) async {
    guard let key = Key(entry: entry), !Task.isCancelled else { return }
    var snapshot = snapshots[key] ?? Snapshot()
    if !force, snapshot.stage == entry.stage, snapshot.reportedCount == entry.itemCount,
      snapshot.error == nil, let loadedAt = snapshot.loadedAt,
      Date().timeIntervalSince(loadedAt) < 60 { return }

    let requestID = UUID()
    snapshot.requestID = requestID
    snapshot.error = nil
    snapshots[key] = snapshot
    trimCache(keeping: key)
    defer {
      if snapshots[key]?.requestID == requestID { snapshots[key]?.requestID = nil }
    }

    do {
      let page = try await fetchItems(key.serverBaseURL, key.sourceID)
      try Task.checkCancellation()
      guard snapshots[key]?.requestID == requestID else { return }
      let items = page.items.sorted {
        let comparison = $0.name.localizedStandardCompare($1.name)
        return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
      }
      snapshots[key] = Snapshot(items: items, stage: entry.stage,
        reportedCount: entry.itemCount, loadedAt: Date())
    } catch {
      guard !CatalogAPIError.wasCancelled(error), !Task.isCancelled,
        snapshots[key]?.requestID == requestID else { return }
      snapshots[key]?.error = CatalogAPIError.message(for: error)
    }
  }

  private func trimCache(keeping key: Key) {
    let excess = snapshots.count - 40
    guard excess > 0 else { return }
    let candidates = snapshots.keys.filter { $0 != key && snapshots[$0]?.isLoading != true }.sorted {
      (snapshots[$0]?.loadedAt ?? .distantPast) < (snapshots[$1]?.loadedAt ?? .distantPast)
    }
    for candidate in candidates.prefix(excess) { snapshots.removeValue(forKey: candidate) }
  }

  private static func sameServer(_ first: URL, _ second: URL) -> Bool {
    let firstScheme = first.scheme?.lowercased()
    let secondScheme = second.scheme?.lowercased()
    let firstPort = first.port ?? (firstScheme == "https" ? 443 : 80)
    let secondPort = second.port ?? (secondScheme == "https" ? 443 : 80)
    return firstScheme == secondScheme && first.host?.lowercased() == second.host?.lowercased()
      && firstPort == secondPort
  }
}

enum PhotoPipelineStage: String, Sendable {
  case receiving, preview, previewOnly, waiting, uploading, uploaded, processing, complete, failed, keptLocal

  var title: String {
    switch self {
    case .receiving: return "Receiving photo"
    case .preview: return "Uploading preview"
    case .previewOnly: return "Preview shot"
    case .waiting: return "Waiting to upload"
    case .uploading: return "Uploading original"
    case .uploaded: return "Uploaded"
    case .processing: return "Processing photo"
    case .complete: return "Complete"
    case .failed: return "Failed"
    case .keptLocal: return "Original kept on iPhone"
    }
  }

  var isActive: Bool {
    switch self {
    case .receiving, .preview, .waiting, .uploading, .processing: return true
    case .uploaded, .complete, .failed, .keptLocal, .previewOnly: return false
    }
  }
}

struct PhotoPipelineEntry: Identifiable, Sendable {
  let id: String
  let previewURL: URL?
  let capturedAt: Date
  let stage: PhotoPipelineStage
  let progress: Double?
  let itemCount: Int?
  let message: String?
  var sourceID: String? = nil
  var serverBaseURL: URL? = nil
  var originalURL: URL? = nil
  var lowResolutionURL: URL? = nil
  var previewUploadProgress: Double? = nil
  var originalUploadProgress: Double? = nil
  var previewUploadStatus: String? = nil
  var originalUploadStatus: String? = nil
}

struct PendingPhotoRequest: Identifiable, Codable, Sendable {
  let id: String
  let requestedAt: Date
  var failure: String?
  var previewURL: URL? = nil
  var previewCapturedAt: Date? = nil
  var previewUploadedAt: Date? = nil
  var previewServerURL: String? = nil
  var note: String? = nil
  var skipOriginalUpload: Bool? = nil
  var previewOnly: Bool? = nil
  var dualShot: Bool? = nil
  var originalFilename: String? = nil
  var order: Int? = nil
  var hiddenFromTimeline: Bool? = nil
  var previewUploadProgress: Double? = nil
  var previewUploadError: String? = nil

  init(id: String = UUID().uuidString, requestedAt: Date = Date(), failure: String? = nil) {
    self.id = id
    self.requestedAt = requestedAt
    self.failure = failure
  }
}

enum PhotoPreviewUploads {
  struct Key: Hashable, Sendable {
    let captureID: String
    let serverURL: String
  }

  enum Source: Equatable, Sendable {
    case preview(URL)
    case original(String)
  }

  struct Plan: Equatable, Sendable {
    let captureID: String
    let source: Source
  }

  static func original(for card: PendingPhotoRequest, in originals: [PhotoUploadEntry]) -> PhotoUploadEntry? {
    originals.first { $0.id == card.originalFilename }
      ?? originals.first { $0.previewCaptureID == card.id }
  }

  static func cardIndex(for captureID: String, cards: [PendingPhotoRequest], originals: [PhotoUploadEntry]) -> Int? {
    if let original = originals.first(where: { ($0.previewCaptureID ?? $0.id) == captureID }),
      let index = cards.firstIndex(where: { $0.originalFilename == original.id }) { return index }
    return cards.firstIndex { $0.id == captureID || $0.originalFilename == captureID }
  }

  static func isAcknowledged(
    _ captureID: String, serverURL: String, cards: [PendingPhotoRequest], originals: [PhotoUploadEntry]
  ) -> Bool {
    if let original = originals.first(where: { ($0.previewCaptureID ?? $0.id) == captureID }),
      original.previewUploadedAt != nil, original.previewServerURL == serverURL { return true }
    guard let index = cardIndex(for: captureID, cards: cards, originals: originals) else { return false }
    return cards[index].previewUploadedAt != nil && cards[index].previewServerURL == serverURL
  }

  static func canStartOriginal(_ entry: PhotoUploadEntry?, uploadsPaused: Bool) -> Bool {
    guard let entry, !uploadsPaused else { return false }
    return [.waiting, .failed].contains(entry.phase)
  }

  static func plans(
    cards: [PendingPhotoRequest], originals: [PhotoUploadEntry], serverURL: String,
    includeUnqueuedPreviews: Bool
  ) -> [Plan] {
    var plans: [Plan] = []
    var scheduled: Set<String> = []
    for card in cards where card.hiddenFromTimeline != true {
      let original = original(for: card, in: originals)
      guard includeUnqueuedPreviews || canStartOriginal(original, uploadsPaused: false),
        let previewURL = card.previewURL else { continue }
      let captureID = original.map { $0.previewCaptureID ?? $0.id } ?? card.id
      guard !isAcknowledged(captureID, serverURL: serverURL, cards: cards, originals: originals),
        scheduled.insert(captureID).inserted else { continue }
      plans.append(Plan(captureID: captureID, source: .preview(previewURL)))
    }
    for original in originals where canStartOriginal(original, uploadsPaused: false) {
      let captureID = original.previewCaptureID ?? original.id
      guard !scheduled.contains(captureID),
        !isAcknowledged(captureID, serverURL: serverURL, cards: cards, originals: originals) else { continue }
      let card = cardIndex(for: captureID, cards: cards, originals: originals).map { cards[$0] }
      let source: Source
      if let previewURL = card?.previewURL {
        source = .preview(previewURL)
      } else {
        guard card?.dualShot != true else { continue }
        source = .original(original.id)
      }
      scheduled.insert(captureID)
      plans.append(Plan(captureID: captureID, source: source))
    }
    return plans
  }

  @MainActor
  static func acknowledge(
    _ captureID: String, serverURL: String, at date: Date = Date(),
    cards: inout [PendingPhotoRequest], ledger: PhotoUploadLedger
  ) {
    if let index = cardIndex(for: captureID, cards: cards, originals: ledger.entries) {
      cards[index].previewUploadedAt = date
      cards[index].previewServerURL = serverURL
      cards[index].previewUploadProgress = 1
      cards[index].previewUploadError = nil
    }
    if let original = ledger.entries.first(where: { ($0.previewCaptureID ?? $0.id) == captureID }) {
      ledger.markPreviewUploaded(original.id, serverURL: serverURL, at: date)
    }
  }
}

enum PhotoCaptureCards {
  static func applyingVerifiedPairs(_ pairs: [String: String], to requests: [PendingPhotoRequest],
    originals: [PhotoUploadEntry]) -> [PendingPhotoRequest] {
    var cards = requests
    for (captureID, filename) in pairs {
      guard UUID(uuidString: captureID) != nil, filename == (filename as NSString).lastPathComponent,
        pairs.values.filter({ $0 == filename }).count == 1,
        originals.contains(where: { $0.id == filename }),
        let index = cards.firstIndex(where: { $0.id == captureID && $0.previewURL != nil }),
        !cards.contains(where: { $0.id != captureID && $0.originalFilename == filename }) else { continue }
      cards[index].originalFilename = filename
      cards[index].previewOnly = nil
      cards[index].hiddenFromTimeline = false
      cards[index].failure = nil
      cards[index].note = nil
    }
    return cards
  }

  static func reconcile(_ requests: [PendingPhotoRequest], originals: [PhotoUploadEntry]) -> [PendingPhotoRequest] {
    var cards = requests
    for original in originals {
      let captureID = (original.id as NSString).deletingPathExtension
      if let index = cards.firstIndex(where: {
        $0.originalFilename == original.id || $0.id == captureID || $0.id == original.previewCaptureID
      }) {
        cards[index].originalFilename = original.id
        cards[index].failure = nil
        cards[index].previewOnly = nil
        cards[index].hiddenFromTimeline = false
      } else {
        var card = PendingPhotoRequest(id: captureID, requestedAt: original.capturedAt ?? original.savedAt)
        card.originalFilename = original.id
        card.hiddenFromTimeline = false
        cards.append(card)
      }
    }
    let unnumbered = cards.indices.filter { cards[$0].order == nil }.sorted {
      if cards[$0].requestedAt != cards[$1].requestedAt { return cards[$0].requestedAt < cards[$1].requestedAt }
      return cards[$0].id < cards[$1].id
    }
    var order = cards.compactMap(\.order).max() ?? 0
    for index in unnumbered {
      order += 1
      cards[index].order = order
    }
    for index in cards.indices where cards[index].previewOnly == true && cards[index].originalFilename == nil {
      cards[index].hiddenFromTimeline = true
    }
    return cards
  }
}

@Observable
@MainActor
final class PhotoPipelineStore {
  var errorMessage: String?
  private var pollErrors: [String: String] = [:]
  private var processingRetries: Set<String> = []
  @ObservationIgnored private let model: CameraModel
  @ObservationIgnored private let fetchSource: @Sendable (URL, String) async throws -> CatalogSource
  @ObservationIgnored private let fetchSources: @Sendable (URL) async throws -> [CatalogSource]
  @ObservationIgnored private let retrySource: @Sendable (URL, String) async throws -> CatalogSource
  @ObservationIgnored private var processingGenerations: [String: Int] = [:]
  @ObservationIgnored private let now: @Sendable () -> Date
  @ObservationIgnored private var completedRefreshDates: [URL: Date] = [:]
  @ObservationIgnored private var needsCompletedRefresh = false
  @ObservationIgnored private var isRefreshing = false

  init(model: CameraModel,
    fetchSources: @escaping @Sendable (URL) async throws -> [CatalogSource] = { baseURL in
      try await CatalogAPI(baseURL: baseURL).sources()
    }, now: @escaping @Sendable () -> Date = { Date() },
    retrySource: @escaping @Sendable (URL, String) async throws -> CatalogSource = { baseURL, sourceID in
      try await CatalogAPI(baseURL: baseURL).retryProcessing(for: sourceID)
    },
    fetchSource: @escaping @Sendable (URL, String) async throws -> CatalogSource = { baseURL, sourceID in
      try await CatalogAPI(baseURL: baseURL).source(for: sourceID)
    }) {
    self.model = model
    self.fetchSource = fetchSource
    self.fetchSources = fetchSources
    self.retrySource = retrySource
    self.now = now
  }

  var entries: [PhotoPipelineEntry] {
    let cards = PhotoCaptureCards.reconcile(model.pendingPhotoRequests, originals: model.photoUploads.entries)
      .filter { $0.hiddenFromTimeline != true }
      .sorted { ($0.order ?? 0) > ($1.order ?? 0) }
    return cards.map { card in
      let lowURL = card.previewURL.flatMap { $0.isFileURL ? $0 : nil }
      guard let entry = model.photoUploads.entries.first(where: { $0.id == card.originalFilename }) else {
        return PhotoPipelineEntry(id: card.id, previewURL: lowURL, capturedAt: card.requestedAt,
          stage: card.failure == nil ? .receiving : .failed, progress: nil,
          itemCount: nil, message: card.failure ?? card.note,
          lowResolutionURL: lowURL,
          previewUploadProgress: card.previewUploadedAt == nil ? card.previewUploadProgress : 1,
          originalUploadProgress: nil,
          previewUploadStatus: previewStatus(card),
          originalUploadStatus: card.failure == nil ? "Waiting for glasses" : "Not received")
      }
      let stage = stage(for: entry)
      let localURL = model.photoPreviewURL(entry.id) ?? (try? model.originalPhotoURL(entry.id))
      var message = entry.error ?? entry.processingError
      if entry.phase == .sent {
        message = pollErrors[entry.id] ?? entry.processingError
        if message == nil, stage == .uploaded {
          message = "Server received this photo; processing status is unavailable."
        }
      }
      let ledgerPreviewMatchesServer = card.previewServerURL == nil || card.previewServerURL == entry.previewServerURL
      let ledgerPreviewAcknowledged = entry.previewUploadedAt != nil && ledgerPreviewMatchesServer
      return PhotoPipelineEntry(id: card.id, previewURL: localURL?.isFileURL == true ? localURL : lowURL,
        capturedAt: card.requestedAt, stage: stage,
        progress: stage == .processing ? entry.processingProgress : nil,
        itemCount: entry.itemCount, message: message,
        sourceID: entry.serverSourceID,
        serverBaseURL: entry.serverBaseURL.flatMap { CatalogAPI.serverURL(from: $0) },
        originalURL: try? model.originalPhotoURL(entry.id), lowResolutionURL: lowURL,
        previewUploadProgress: card.previewUploadedAt != nil || ledgerPreviewAcknowledged
          ? 1 : card.previewUploadProgress ?? (ledgerPreviewMatchesServer ? entry.previewUploadProgress : nil),
        originalUploadProgress: entry.phase == .sent ? 1 : entry.originalUploadProgress,
        previewUploadStatus: ledgerPreviewAcknowledged ? "Uploaded" : previewStatus(card),
        originalUploadStatus: originalStatus(entry))
    }
  }

  private func previewStatus(_ card: PendingPhotoRequest) -> String? {
    if card.previewUploadedAt != nil { return "Uploaded" }
    if card.previewUploadError != nil { return "Upload failed · kept on iPhone" }
    if let progress = card.previewUploadProgress { return progress >= 1 ? "Confirming…" : "Uploading" }
    if card.previewURL != nil { return "Waiting to upload" }
    return card.dualShot == true ? "Waiting for glasses" : nil
  }

  private func originalStatus(_ entry: PhotoUploadEntry) -> String {
    switch entry.phase {
    case .saved: return "Kept on iPhone"
    case .waiting, .previewing: return "Waiting to upload"
    case .uploading:
      if entry.originalUploadPausedForPreviews == true { return "Paused for previews" }
      return (entry.originalUploadProgress ?? 0) >= 1 ? "Confirming…" : "Uploading"
    case .failed: return "Upload failed · kept on iPhone"
    case .sent: return "Uploaded"
    }
  }

  func refresh(forceCompleted: Bool = false) async {
    guard !Task.isCancelled else { return }
    if forceCompleted { needsCompletedRefresh = true }
    guard !isRefreshing else { return }
    isRefreshing = true
    defer { isRefreshing = false }
    let candidates = model.photoUploads.entries.filter {
      $0.phase == .sent && $0.serverSourceID != nil
        && !processingRetries.contains($0.id)
        && $0.processingStatus != CatalogSource.Status.complete.rawValue
        && $0.processingStatus != CatalogSource.Status.failed.rawValue
    }
    var jobs: [(PhotoUploadEntry, URL, Int)] = []
    for entry in candidates {
      guard let address = entry.serverBaseURL, let url = CatalogAPI.serverURL(from: address) else {
        pollErrors[entry.id] = "This photo has no valid saved server address for checking processing."
        continue
      }
      jobs.append((entry, url, processingGenerations[entry.id, default: 0]))
    }
    let fetchSource = fetchSource
    for offset in stride(from: 0, to: jobs.count, by: 4) {
      guard !Task.isCancelled else { return }
      await withTaskGroup(of: (PhotoUploadEntry, Int, Result<CatalogSource, Error>).self) { group in
        for (entry, url, generation) in jobs[offset..<min(offset + 4, jobs.count)] {
          group.addTask {
            do {
              try Task.checkCancellation()
              return (entry, generation, .success(try await fetchSource(url, entry.serverSourceID!)))
            } catch {
              return (entry, generation, .failure(error))
            }
          }
        }
        for await (entry, generation, result) in group {
          guard !Task.isCancelled else { group.cancelAll(); continue }
          guard processingGenerations[entry.id, default: 0] == generation,
            !processingRetries.contains(entry.id) else { continue }
          guard let current = model.photoUploads.entries.first(where: { $0.id == entry.id }),
            current.phase == .sent, current.serverSourceID == entry.serverSourceID,
            current.serverBaseURL == entry.serverBaseURL,
            current.processingStatus != CatalogSource.Status.complete.rawValue,
            current.processingStatus != CatalogSource.Status.failed.rawValue else { continue }
          switch result {
          case .success(let source):
            guard source.id == entry.serverSourceID else {
              pollErrors[entry.id] = "The server returned a different photo’s processing status."
              continue
            }
            model.photoUploads.applyProcessing(entry.id, source: source)
            pollErrors.removeValue(forKey: entry.id)
          case .failure(let error):
            if !CatalogAPIError.wasCancelled(error) {
              pollErrors[entry.id] = "Could not check processing: \(CatalogAPIError.message(for: error))"
            }
          }
        }
      }
    }
    guard !Task.isCancelled else { return }
    let force = needsCompletedRefresh
    needsCompletedRefresh = false
    await refreshCompletedSources(force: force)
  }

  private func refreshCompletedSources(force: Bool) async {
    guard !Task.isCancelled else { return }
    var servers: [URL: [PhotoUploadEntry]] = [:]
    let refreshDate = now()
    for entry in model.photoUploads.entries where entry.phase == .sent
      && entry.processingStatus == CatalogSource.Status.complete.rawValue && entry.serverSourceID != nil {
      guard let address = entry.serverBaseURL, let url = CatalogAPI.serverURL(from: address),
        force || completedRefreshDates[url].map({ refreshDate.timeIntervalSince($0) >= 60 }) != false else { continue }
      servers[url, default: []].append(entry)
    }
    let jobs = Array(servers)
    let fetchSources = fetchSources
    for offset in stride(from: 0, to: jobs.count, by: 4) {
      guard !Task.isCancelled else { return }
      await withTaskGroup(of: (URL, [PhotoUploadEntry], Result<[CatalogSource], Error>).self) { group in
        for (url, entries) in jobs[offset..<min(offset + 4, jobs.count)] {
          completedRefreshDates[url] = refreshDate
          group.addTask {
            do {
              try Task.checkCancellation()
              return (url, entries, .success(try await fetchSources(url)))
            } catch {
              return (url, entries, .failure(error))
            }
          }
        }
        for await (url, entries, result) in group {
          guard !Task.isCancelled else {
            completedRefreshDates.removeValue(forKey: url)
            group.cancelAll()
            continue
          }
          guard case .success(let sources) = result else { continue }
          for entry in entries {
            guard let current = model.photoUploads.entries.first(where: { $0.id == entry.id }),
              current.phase == .sent, current.serverSourceID == entry.serverSourceID,
              current.serverBaseURL == entry.serverBaseURL,
              current.processingStatus == CatalogSource.Status.complete.rawValue,
              let source = sources.first(where: { $0.id == entry.serverSourceID && $0.status == .complete }) else { continue }
            model.photoUploads.applyProcessing(entry.id, source: source)
            pollErrors.removeValue(forKey: entry.id)
          }
        }
      }
    }
  }

  func retry(_ id: String) async {
    errorMessage = nil
    guard let entry = ledgerEntry(for: id) else {
      errorMessage = "No original is saved for this request. Use the physical camera button to request another photo."
      return
    }
    guard entry.phase != .sent && entry.serverSourceID == nil else {
      errorMessage = "The server already received this photo; the original will not be uploaded again."
        + (canRetryProcessing(id) ? " Use Retry processing instead." : "")
      return
    }
    guard entry.phase != .uploading && entry.phase != .previewing else { return }
    model.photoUploads.enqueue(entry.id)
    await model.resumePhotoUploads()
  }

  func canRetry(_ id: String) -> Bool {
    guard let entry = ledgerEntry(for: id) else { return false }
    return [.saved, .failed].contains(entry.phase) && entry.serverSourceID == nil
  }

  func canRetryProcessing(_ id: String) -> Bool {
    guard let entry = ledgerEntry(for: id), entry.phase == .sent,
      entry.processingStatus == CatalogSource.Status.failed.rawValue,
      let sourceID = entry.serverSourceID, !sourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      let address = entry.serverBaseURL, CatalogAPI.serverURL(from: address) != nil else { return false }
    return true
  }

  func isRetryingProcessing(_ id: String) -> Bool {
    guard let entry = ledgerEntry(for: id) else { return false }
    return processingRetries.contains(entry.id)
  }

  func retryProcessing(_ id: String) async {
    guard !Task.isCancelled, canRetryProcessing(id), let entry = ledgerEntry(for: id),
      let sourceID = entry.serverSourceID, let address = entry.serverBaseURL,
      let url = CatalogAPI.serverURL(from: address), !processingRetries.contains(entry.id) else { return }
    processingRetries.insert(entry.id)
    processingGenerations[entry.id, default: 0] += 1
    let generation = processingGenerations[entry.id, default: 0]
    errorMessage = nil
    defer { processingRetries.remove(entry.id) }
    do {
      let source = try await retrySource(url, sourceID)
      try Task.checkCancellation()
      guard isCurrentProcessingRetry(entry, generation: generation) else { return }
      guard source.id == sourceID else {
        errorMessage = "The server returned a different photo’s processing status."
        return
      }
      guard source.status.isPending else {
        errorMessage = "The server did not confirm this photo is queued for processing. Try again to check its status."
        return
      }
      if model.photoUploads.applyProcessingRetry(entry.id, source: source, serverBaseURL: address) {
        pollErrors.removeValue(forKey: entry.id)
      }
    } catch {
      guard !Task.isCancelled, !CatalogAPIError.wasCancelled(error),
        isCurrentProcessingRetry(entry, generation: generation) else { return }
      if needsProcessingReceipt(after: error) {
        await syncProcessingReceipt(entry, url: url, sourceID: sourceID, generation: generation, retryError: error)
        return
      }
      if case CatalogAPIError.server(status: 404, detail: _) = error {
        errorMessage = "Processing retry is unavailable. Check that the server is up to date and still has this photo. The original was not uploaded again."
      } else {
        errorMessage = "Could not retry processing: \(CatalogAPIError.message(for: error))"
      }
    }
  }

  private func syncProcessingReceipt(_ entry: PhotoUploadEntry, url: URL, sourceID: String,
    generation: Int, retryError: Error) async {
    do {
      try Task.checkCancellation()
      let source = try await fetchSource(url, sourceID)
      try Task.checkCancellation()
      guard isCurrentProcessingRetry(entry, generation: generation) else { return }
      guard source.id == sourceID else {
        errorMessage = "The server returned a different photo’s processing status."
        return
      }
      if let address = entry.serverBaseURL,
        model.photoUploads.syncProcessingReceipt(entry.id, source: source, serverBaseURL: address) {
        pollErrors.removeValue(forKey: entry.id)
        errorMessage = source.status == .failed
          ? "Could not retry processing: \(CatalogAPIError.message(for: retryError))" : nil
      }
    } catch {
      guard !Task.isCancelled, !CatalogAPIError.wasCancelled(error),
        isCurrentProcessingRetry(entry, generation: generation) else { return }
      errorMessage = "Could not retry processing: \(CatalogAPIError.message(for: retryError)) Server status could not be confirmed. Try again to check it."
    }
  }

  private func needsProcessingReceipt(after error: Error) -> Bool {
    switch error {
    case is URLError, CatalogAPIError.unexpectedResponse: return true
    case CatalogAPIError.server(let status, _): return status == 409 || (500...599).contains(status)
    default: return false
    }
  }

  private func isCurrentProcessingRetry(_ entry: PhotoUploadEntry, generation: Int) -> Bool {
    guard let current = model.photoUploads.entries.first(where: { $0.id == entry.id }) else { return false }
    return processingGenerations[entry.id, default: 0] == generation
      && current.phase == .sent && current.processingStatus == CatalogSource.Status.failed.rawValue
      && current.serverSourceID == entry.serverSourceID && current.serverBaseURL == entry.serverBaseURL
  }

  func canSkipOriginal(_ id: String) -> Bool {
    guard let entry = ledgerEntry(for: id) else {
      return model.pendingPhotoRequests.contains {
        $0.id == id && $0.previewURL != nil && $0.skipOriginalUpload != true && $0.previewOnly != true
      }
    }
    return [.waiting, .failed, .previewing].contains(entry.phase) && entry.serverSourceID == nil
  }

  func keepLocal(_ id: String) {
    guard let entry = ledgerEntry(for: id) else {
      if let index = model.pendingPhotoRequests.firstIndex(where: { $0.id == id && $0.previewURL != nil }) {
        model.pendingPhotoRequests[index].skipOriginalUpload = true
        model.pendingPhotoRequests[index].note = "Original will stay on this iPhone when it arrives. The glasses transfer cannot be cancelled."
      }
      return
    }
    guard [.waiting, .saved, .failed, .previewing].contains(entry.phase) else { return }
    errorMessage = nil
    model.photoUploads.keepLocal(entry.id)
  }

  nonisolated private static func captureID(_ filename: String) -> String {
    (filename as NSString).deletingPathExtension
  }

  private func ledgerEntry(for id: String) -> PhotoUploadEntry? {
    let filename = model.pendingPhotoRequests.first { $0.id == id }?.originalFilename
    return model.photoUploads.entries.first { $0.id == filename || $0.id == id || Self.captureID($0.id) == id }
  }

  private func stage(for entry: PhotoUploadEntry) -> PhotoPipelineStage {
    switch entry.phase {
    case .saved: return .keptLocal
    case .waiting: return .waiting
    case .previewing: return .preview
    case .uploading: return .uploading
    case .failed: return .failed
    case .sent:
      switch entry.processingStatus {
      case CatalogSource.Status.complete.rawValue: return .complete
      case CatalogSource.Status.failed.rawValue: return .failed
      case CatalogSource.Status.queued.rawValue, CatalogSource.Status.processing.rawValue:
        return entry.serverSourceID != nil && entry.serverBaseURL != nil ? .processing : .uploaded
      default: return .uploaded
      }
    }
  }
}
