import CoreTransferable
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct CatalogSourcesScreen: View {
  private enum Selection {
    case files(URL)
    case photos(CatalogPhotoVideo)

    var url: URL {
      switch self {
      case .files(let url): return url
      case .photos(let video): return video.url
      }
    }
  }

  private struct Upload: Identifiable {
    let id = UUID()
    let selection: Selection
    let recordedAt: Date?
  }

  private struct PollKey: Equatable {
    let scenePhase: ScenePhase
    let revision: Int
  }

  let api: CatalogAPI
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @State private var showsFiles = false
  @State private var pickedVideo: PhotosPickerItem?
  @State private var readingPhotos = false
  @State private var selection: Selection?
  @State private var knowsRecordingDate = false
  @State private var recordedAt = Date.now
  @State private var upload: Upload?
  @State private var uploadError: String?
  @State private var sources: [CatalogSource] = []
  @State private var hasLoadedSources = false
  @State private var sourceError: String?
  @State private var revision = 0

  init(api: CatalogAPI) {
    self.api = api
  }

  var body: some View {
    NavigationStack {
      List {
        importSection
        Section("Processing history") {
          if let sourceError {
            CatalogInlineError(message: sourceError) { revision += 1 }
          } else if !hasLoadedSources {
            ProgressView("Loading footage…")
          } else if sources.isEmpty {
            Text("Uploaded footage and its processing status will appear here.")
              .foregroundStyle(.secondary)
          }
          ForEach(sources) { source in
            CatalogSourceRow(source: source)
          }
        }
      }
      .navigationTitle("Footage")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }.disabled(upload != nil)
        }
      }
      .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.movie]) { result in
        switch result {
        case .success(let file):
          select(.files(file), captureDate: nil)
        case .failure(let error):
          uploadError = error.localizedDescription
        }
      }
    }
    .interactiveDismissDisabled(upload != nil)
    .task(id: pickedVideo) { [pickedVideo] in
      if let pickedVideo { await loadPhoto(pickedVideo) }
    }
    .task(id: upload?.id) { [upload] in
      if let upload { await submit(upload) }
    }
    .task(id: PollKey(scenePhase: scenePhase, revision: revision)) {
      guard scenePhase == .active else { return }
      await pollSources()
    }
  }

  private var importSection: some View {
    Section {
      if let selection {
        Label(selection.url.lastPathComponent, systemImage: "film")
          .font(.headline)
        if upload == nil && !readingPhotos {
          Toggle("Set recording start time", isOn: $knowsRecordingDate)
          if knowsRecordingDate {
            DatePicker("Recording started", selection: $recordedAt, displayedComponents: [.date, .hourAndMinute])
          }
          Button {
            uploadError = nil
            upload = Upload(selection: selection, recordedAt: knowsRecordingDate ? recordedAt : nil)
          } label: {
            Label("Upload footage", systemImage: "arrow.up.circle.fill")
          }
        }
      }
      if let uploadError { CatalogInlineError(message: uploadError) }
      if upload != nil {
        ProgressView("Preparing and uploading footage…")
        Button("Cancel upload", role: .cancel) {
          upload = nil
          revision += 1
        }
      } else if readingPhotos {
        ProgressView("Loading video from Photos…")
      } else {
        PhotosPicker(selection: $pickedVideo, matching: .videos, preferredItemEncoding: .current, photoLibrary: .shared()) {
          Label("Choose video from Photos", systemImage: "photo.on.rectangle")
        }
        Button {
          showsFiles = true
        } label: {
          Label("Choose video from Files", systemImage: "folder")
        }
      }
    } header: {
      Text("Import video")
    } footer: {
      if selection != nil && upload == nil && !readingPhotos && !knowsRecordingDate {
        Text("Without a recording start time, sighting dates are estimated from the import time.")
      }
    }
  }

  private func select(_ selection: Selection, captureDate: Date?) {
    self.selection = selection
    knowsRecordingDate = captureDate != nil
    recordedAt = captureDate ?? .now
    uploadError = nil
  }

  private func loadPhoto(_ item: PhotosPickerItem) async {
    readingPhotos = true
    uploadError = nil
    defer {
      if pickedVideo == item {
        readingPhotos = false
        pickedVideo = nil
      }
    }

    do {
      let video = try await item.loadTransferable(type: CatalogPhotoVideo.self)
      try Task.checkCancellation()
      guard pickedVideo == item else { return }
      guard let video else {
        uploadError = "Photos couldn’t provide this video. Try choosing it again or import it from Files."
        return
      }
      select(.photos(video), captureDate: photoCaptureDate(item))
    } catch {
      if pickedVideo == item && !CatalogAPIError.wasCancelled(error) {
        uploadError = "Photos couldn’t open this video. Try choosing it again or import it from Files."
      }
    }
  }

  private func photoCaptureDate(_ item: PhotosPickerItem) -> Date? {
    let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    guard access == .authorized || access == .limited, let id = item.itemIdentifier else { return nil }
    return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject?.creationDate
  }

  private func submit(_ job: Upload) async {
    do {
      let source = try await api.uploadVideo(at: job.selection.url, recordedAt: job.recordedAt)
      try Task.checkCancellation()
      guard upload?.id == job.id else { return }
      sources.removeAll { $0.id == source.id }
      sources.insert(source, at: 0)
      selection = nil
      upload = nil
      revision += 1
    } catch {
      guard upload?.id == job.id else { return }
      upload = nil
      if !CatalogAPIError.wasCancelled(error) {
        uploadError = CatalogAPIError.message(for: error)
      }
      revision += 1
    }
  }

  private func pollSources() async {
    while !Task.isCancelled {
      do {
        let updated = try await api.sources()
        try Task.checkCancellation()
        sources = updated.sorted { $0.createdAt > $1.createdAt }
        hasLoadedSources = true
        sourceError = nil
      } catch {
        guard !Task.isCancelled, !CatalogAPIError.wasCancelled(error) else { return }
        sourceError = CatalogAPIError.message(for: error)
      }
      do {
        try await Task.sleep(for: sources.contains { $0.status.isPending } ? .seconds(3) : .seconds(10))
      } catch {
        return
      }
    }
  }
}

private final class CatalogPhotoVideo: Transferable, Sendable {
  let url: URL
  private let directory: URL

  private init(url: URL, directory: URL) {
    self.url = url
    self.directory = directory
  }

  deinit {
    try? FileManager.default.removeItem(at: directory)
  }

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .movie, shouldAttemptToOpenInPlace: false) { received in
      let manager = FileManager.default
      let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      let copy = directory.appendingPathComponent(received.file.lastPathComponent)
      try manager.createDirectory(at: directory, withIntermediateDirectories: false)
      do {
        try Task.checkCancellation()
        try manager.copyItem(at: received.file, to: copy)
        try Task.checkCancellation()
        return CatalogPhotoVideo(url: copy, directory: directory)
      } catch {
        try? manager.removeItem(at: directory)
        throw error
      }
    }
  }
}

private struct CatalogSourceRow: View {
  let source: CatalogSource

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(source.filename)
        .font(.headline)
        .lineLimit(2)
      switch source.status {
      case .queued:
        Label("Waiting to process", systemImage: "clock")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      case .processing:
        ProgressView(value: min(max(source.progress, 0), 1)) {
          Text("Processing footage")
        } currentValueLabel: {
          Text(min(max(source.progress, 0), 1), format: .percent.precision(.fractionLength(0)))
            .monospacedDigit()
        }
        .font(.subheadline)
      case .complete:
        Label("Processing complete", systemImage: "checkmark.circle")
          .font(.subheadline)
          .foregroundStyle(.secondary)
        Text(source.itemCount == 1 ? "1 item found" : "\(source.itemCount) items found")
          .font(.caption)
          .foregroundStyle(.secondary)
      case .failed:
        Label("Processing failed", systemImage: "exclamationmark.circle")
          .font(.subheadline.weight(.semibold))
        Text("Try importing this video again or choose a different recording.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 3)
  }
}
