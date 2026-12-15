import ImageIO
import PhotosUI
import SwiftUI

@MainActor
struct PhotoQueueScreen: View {
  let model: CameraModel
  @State private var selectedPhotos: [PhotosPickerItem] = []
  @State private var importStatus: String?
  @State private var importing = false

  var body: some View {
    NavigationStack {
      List {
        Section("Glasses → iPhone") {
          LabeledContent("Camera", value: model.isCapturingPhoto ? "Capture / transfer in progress" : (model.photoReady ? "Ready" : "Not armed"))
          Text(model.photoStatus).font(.subheadline)
          if model.isCapturingPhoto {
            if model.photoTransferTotal > 0 {
              ProgressView(value: model.photoTransferFraction)
              Text("\(model.photoTransferBytes.formatted()) / \(model.photoTransferTotal.formatted()) bytes received")
                .font(.caption.monospacedDigit())
            } else {
              ProgressView("Waiting for the original from the glasses…")
            }
            Text("Every press requests a capture immediately, even during transfer. A camera-busy response rejects that shot; it does not schedule a later photo.")
              .font(.caption).foregroundStyle(.secondary)
          }
          LabeledContent("Captured and saved this session", value: model.capturedThisSessionCount.formatted())
          LabeledContent("Requests awaiting original", value: model.outstandingCaptureCount.formatted())
          Text("The captured count increases when a complete photo is saved. A request alone does not confirm the shutter fired.")
            .font(.caption).foregroundStyle(.secondary)
          if let feedback = model.captureFeedback { Text(feedback).font(.footnote).foregroundStyle(.orange) }
          Text("Glasses backlog and remaining free space: unavailable through this SDK—not zero. Meta Ray-Ban Display has 32 GB nominal storage; the advertised reference capacity is 500+ photos and 100+ 30-second videos.")
            .font(.caption).foregroundStyle(.secondary)
        }

        Section("iPhone → server") {
          Toggle("Pause uploads after the current photo", isOn: Binding(
            get: { model.photoUploads.isPaused },
            set: { paused in
              model.photoUploads.isPaused = paused
              if !paused { Task { await model.resumePhotoUploads() } }
            }
          ))
          LabeledContent("Queued originals", value: model.pendingPhotoCount.formatted())
          if let status = model.photoUploadStatus { Text(status).font(.footnote) }
          Button("Retry queued uploads") { Task { await model.resumePhotoUploads() } }
            .disabled(model.isUploadingPhoto || model.photoUploads.isPaused || model.pendingPhotoCount == 0)
          Text("Server received means storage and inference-queue acknowledgement, not successful item recognition. Originals remain on this iPhone; failed uploads persist across restarts.")
            .font(.caption).foregroundStyle(.secondary)
        }

        Section("Rapid native captures") {
          Button("Stop SDK camera for native capture") {
            model.stop()
            model.recordCaptureEvent("Native capture selected. This app is no longer controlling the camera.")
          }
          Text("Use the glasses’ normal physical camera button to take multiple photos into their own storage. Later import them through Meta AI into iPhone Photos, then select them here for a batch server upload. The SDK cannot directly fetch that glasses backlog or replace its native storage behavior.")
            .font(.footnote).foregroundStyle(.secondary)
          PhotosPicker(selection: $selectedPhotos, maxSelectionCount: 50, matching: .images,
            preferredItemEncoding: .current) {
            Label("Import photos to upload queue", systemImage: "photo.badge.plus")
          }
          .disabled(importing)
          if let importStatus { Text(importStatus).font(.footnote) }
          Text("Only selected photos are read. No whole-library monitoring or automatic deletion is enabled. Keep the app open while importing/uploading.")
            .font(.caption).foregroundStyle(.secondary)
        }

        Section("Photo history") {
          if model.photoUploads.entries.isEmpty {
            Text("Received originals and their individual upload states appear here.")
              .foregroundStyle(.secondary)
          }
          ForEach(model.photoUploads.entries.reversed()) { entry in
            VStack(alignment: .leading, spacing: 8) {
              HStack(alignment: .top, spacing: 12) {
                OriginalPhotoThumbnail(url: try? model.originalPhotoURL(entry.id))
                VStack(alignment: .leading, spacing: 4) {
                  Text(entry.phase.title).font(.headline)
                  Text("\(entry.width) × \(entry.height) · \(Double(entry.byteCount) / 1_000_000, specifier: "%.2f") MB")
                    .font(.caption.monospacedDigit())
                  Text(entry.savedAt, style: .time).font(.caption).foregroundStyle(.secondary)
                  if let error = entry.error { Text(error).font(.caption).foregroundStyle(.red) }
                }
              }
              HStack {
                if let url = try? model.originalPhotoURL(entry.id) {
                  ShareLink("Share original", item: url)
                }
                if [.saved, .failed].contains(entry.phase) {
                  Button(entry.phase == .failed ? "Retry" : "Queue upload") {
                    model.photoUploads.enqueue(entry.id)
                    Task { await model.resumePhotoUploads() }
                  }
                }
                if [.waiting, .failed].contains(entry.phase) {
                  Button("Keep local only") { model.photoUploads.keepLocal(entry.id) }
                }
              }.font(.footnote).buttonStyle(.bordered)
            }.padding(.vertical, 5)
          }
        }

        Section("Button diagnostics") {
          Text(model.buttonInputStatus)
          Text(model.lastInputDescription).font(.footnote)
          Text("A camera LED means a capture was requested, not that the original is already saved. A missing shutter sound alone does not prove failure. Wait for Photo saved / a history entry.")
            .font(.caption).foregroundStyle(.secondary)
          ForEach(Array(model.captureEvents.enumerated()), id: \.offset) { entry in
            Text(entry.element).font(.caption.monospaced()).textSelection(.enabled)
          }
        }
      }
      .navigationTitle("Capture queue")
      .task(id: selectedPhotos) {
        guard !selectedPhotos.isEmpty else { return }
        importing = true
        defer { importing = false }
        let selection = selectedPhotos
        var completed = 0
        for item in selection {
          guard !Task.isCancelled else { return }
          importStatus = "Importing selected photo \(completed + 1) of \(selection.count)…"
          do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
              throw CaptureQualityError.invalidImage
            }
            try await model.importPhotoData(data)
            completed += 1
          } catch {
            importStatus = "\(completed) photos queued; import stopped: \(error.localizedDescription). Saved originals remain available."
            return
          }
        }
        importStatus = "\(completed) selected photos saved and queued."
        await model.resumePhotoUploads()
      }
    }
  }
}

private struct OriginalPhotoThumbnail: View {
  let url: URL?
  @State private var preview: UIImage?

  var body: some View {
    Group {
      if let preview { Image(uiImage: preview).resizable().scaledToFit() }
      else { Image(systemName: "photo").foregroundStyle(.secondary) }
    }
    .frame(width: 70, height: 70)
    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    .task(id: url) {
      guard let url else { return }
      preview = await Task.detached(priority: .utility) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 160,
            kCGImageSourceCreateThumbnailWithTransform: true,
          ] as CFDictionary) else { return nil as UIImage? }
        return UIImage(cgImage: image)
      }.value
    }
  }
}
