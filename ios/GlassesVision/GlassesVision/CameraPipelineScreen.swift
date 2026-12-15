import ImageIO
import Observation
import SwiftUI
import UIKit

@MainActor
struct CameraPipelineScreen: View {
  let model: CameraModel
  let pipeline: PhotoPipelineStore
  let photoItems: PipelinePhotoItems
  let openCatalogItem: (CatalogItemRoute) -> Void
  @State private var showDiagnostics = false
  @State private var selectedPhoto: PhotoPipelineEntry?
  @State private var pendingCatalogItem: CatalogItemRoute?
  @State private var isStarting = false

  init(model: CameraModel, pipeline: PhotoPipelineStore, photoItems: PipelinePhotoItems,
    openCatalogItem: @escaping (CatalogItemRoute) -> Void) {
    self.model = model
    self.pipeline = pipeline
    self.photoItems = photoItems
    self.openCatalogItem = openCatalogItem
  }

  var body: some View {
    let entries = pipeline.entries
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 28) {
          cameraControls

          if let message = pipeline.errorMessage, !message.isEmpty {
            Label(message, systemImage: "exclamationmark.circle")
              .font(.footnote)
              .foregroundStyle(.secondary)
              .lineLimit(2)
              .accessibilityLabel(message)
          }

          VStack(alignment: .leading, spacing: 16) {
            Text("Photos")
              .font(.headline)
              .accessibilityAddTraits(.isHeader)

            if entries.isEmpty {
              VStack(spacing: 12) {
                Image(systemName: "photo.on.rectangle")
                  .font(.largeTitle)
                  .accessibilityHidden(true)
                Text("No photos yet")
                  .font(.subheadline)
              }
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity)
              .padding(.vertical, 48)
            } else {
              LazyVStack(spacing: 0) {
                ForEach(entries) { entry in
                  Button {
                    pipeline.errorMessage = nil
                    selectedPhoto = entry
                  } label: {
                    PipelinePhotoRow(entry: entry, itemCount: photoItems.itemCount(for: entry))
                      .padding(.vertical, 16)
                      .contentShape(Rectangle())
                  }
                  .buttonStyle(.plain)
                  .accessibilityHint("Opens photo, detected items, and actions")

                  if entry.id != entries.last?.id {
                    Divider().overlay(AppTheme.separator)
                  }
                }
              }
            }
          }
        }
        .padding(AppTheme.pagePadding)
      }
      .background(AppTheme.background)
      .refreshable { await pipeline.refresh(forceCompleted: true) }
      .navigationTitle("Camera")
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button {
            showDiagnostics = true
          } label: {
            Image(systemName: "gearshape")
          }
          .accessibilityLabel("Camera settings and diagnostics")
        }
      }
      .sheet(isPresented: $showDiagnostics) {
        CameraScreen(model: model)
          .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
              Spacer()
              Button("Done") { showDiagnostics = false }
                .font(.body.weight(.semibold))
                .frame(minHeight: 44)
            }
            .padding(.horizontal, AppTheme.pagePadding)
            .background(AppTheme.background)
          }
          .tint(AppTheme.accent)
      }
      .sheet(item: $selectedPhoto, onDismiss: {
        guard let route = pendingCatalogItem else { return }
        pendingCatalogItem = nil
        openCatalogItem(route)
      }) { entry in
        PipelinePhotoDetail(id: entry.id, pipeline: pipeline, photoItems: photoItems) { route in
          pendingCatalogItem = route
          selectedPhoto = nil
        }
      }
    }
    .tint(AppTheme.accent)
  }

  private var cameraControls: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label {
        Text(connectionTitle)
          .fixedSize(horizontal: false, vertical: true)
      } icon: {
        Image(systemName: readyForPhotos ? "checkmark.circle.fill" : "eyeglasses")
          .foregroundStyle(readyForPhotos ? AppTheme.accent : .secondary)
      }
      .font(.subheadline)
      .foregroundStyle(.secondary)

      Button {
        if model.hasSession {
          model.stop()
        } else {
          guard !isStarting else { return }
          isStarting = true
          Task {
            defer { isStarting = false }
            if model.registration != .registered {
              await model.register()
            } else {
              model.captureQuality = .buttonPhoto
              await model.start()
            }
          }
        }
      } label: {
        Text(model.hasSession ? "Disarm" : "Arm camera")
          .font(.body.weight(.semibold))
          .foregroundStyle(AppTheme.background)
          .frame(maxWidth: .infinity, minHeight: 32)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .disabled(!model.hasSession && (isStarting || model.isCheckingCamera
        || model.isRequestingPermission || model.isRegistering || model.registration == .registering))

      Text("Press the glasses button to take a photo.")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      if model.isCapturingPhoto && model.photoTransferTotal > 0 {
        VStack(alignment: .leading, spacing: 6) {
          Text("Glasses → iPhone transfer")
            .font(.footnote.weight(.medium))
          if model.photoTransferFraction.isFinite, (0...1).contains(model.photoTransferFraction) {
            ProgressView(value: model.photoTransferFraction)
              .progressViewStyle(.linear)
              .accessibilityLabel("Glasses to iPhone transfer, all captures")
          }
          Text("\(ByteCountFormatter.string(fromByteCount: Int64(clamping: model.photoTransferBytes), countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: Int64(clamping: model.photoTransferTotal), countStyle: .file)) · Across captures")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      if let feedback = model.captureFeedback, !feedback.isEmpty {
        Label(feedback, systemImage: "exclamationmark.circle")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var readyForPhotos: Bool {
    model.hasSession && model.photoReady && model.connectionGuidance.actions.isEmpty
  }

  private var connectionTitle: String {
    if readyForPhotos { return "Ready for photos" }
    if model.hasSession && !model.photoReady && model.connectionGuidance.actions.isEmpty {
      return "Arming camera…"
    }
    return model.connectionGuidance.title
  }
}

@MainActor
private struct PipelinePhotoRow: View {
  let entry: PhotoPipelineEntry
  let itemCount: Int?
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.displayScale) private var displayScale
  @ScaledMetric(relativeTo: .body) private var thumbnailSize: CGFloat = 104

  var body: some View {
    Group {
      if dynamicTypeSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: 12) {
          LocalPipelinePhoto(url: entry.previewURL, maxPixelSize: 1200, retainsPreviousImage: true)
            .aspectRatio(4.0 / 3.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.photoCornerRadius))
            .accessibilityHidden(true)
          caption
        }
      } else {
        HStack(alignment: .center, spacing: 16) {
          LocalPipelinePhoto(url: entry.previewURL,
            maxPixelSize: Int((thumbnailSize * displayScale).rounded(.up)), retainsPreviousImage: true)
            .frame(width: thumbnailSize, height: thumbnailSize)
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.photoCornerRadius))
            .accessibilityHidden(true)
          caption
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
    .accessibilityElement(children: .combine)
  }

  private var caption: some View {
    VStack(alignment: .leading, spacing: 8) {
      PipelinePhotoStatus(entry: entry, itemCount: itemCount)
      Text(entry.capturedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

@MainActor
private struct PipelinePhotoStatus: View {
  let entry: PhotoPipelineEntry
  var itemCount: Int? = nil
  var showsItems = true
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        if entry.stage.isActive && measuredProgress == nil && !reduceMotion {
          ProgressView()
            .controlSize(.small)
            .accessibilityHidden(true)
        } else {
          Image(systemName: entry.stage.pipelineSymbol)
            .foregroundStyle(entry.stage.pipelineColor)
            .accessibilityHidden(true)
        }
        Text(entry.stage.title)
          .fontWeight(.medium)
          .fixedSize(horizontal: false, vertical: true)
      }
      .font(.subheadline)

      if let progress = measuredProgress {
        ProgressView(value: progress)
          .progressViewStyle(.linear)
          .accessibilityLabel(entry.stage.title)
      }

      PipelineUploadProgress(title: "Preview", progress: entry.previewUploadProgress,
        status: entry.previewUploadStatus)
      PipelineUploadProgress(title: "Original", progress: entry.originalUploadProgress,
        status: entry.originalUploadStatus)

      if showsItems, let count = itemCount, count > 0 || (count == 0 && entry.stage.hasCompletedPhoto) {
        Label(count == 1 ? "1 item" : "\(count.formatted()) items", systemImage: "chevron.right")
          .font(.subheadline)
          .foregroundStyle(AppTheme.accent)
      } else if showsItems, PipelinePhotoItems.Key(entry: entry) != nil {
        Label("View items", systemImage: "chevron.right")
          .font(.subheadline)
          .foregroundStyle(AppTheme.accent)
      }
    }
  }

  private var measuredProgress: Double? {
    guard entry.stage == .processing, let progress = entry.progress,
      progress.isFinite, (0...1).contains(progress) else { return nil }
    return progress
  }
}

@MainActor
private struct PipelineUploadProgress: View {
  let title: String
  let progress: Double?
  let status: String?

  private var measuredProgress: Double? {
    guard let progress, progress.isFinite, (0...1).contains(progress) else { return nil }
    return progress
  }

  var body: some View {
    if status != nil || measuredProgress != nil {
      VStack(alignment: .leading, spacing: 4) {
        HStack(alignment: .firstTextBaseline) {
          Text(title)
            .fontWeight(.medium)
          Spacer(minLength: 4)
          if status == "Uploaded" {
            Image(systemName: "checkmark")
              .accessibilityLabel("Uploaded")
          } else if status == "Paused for previews" {
            Text("Paused for previews")
              .foregroundStyle(.secondary)
            if let progress = measuredProgress {
              Text(progress, format: .percent.precision(.fractionLength(0)))
                .monospacedDigit()
            }
          } else if let progress = measuredProgress, progress < 1 {
            Text(progress, format: .percent.precision(.fractionLength(0)))
              .monospacedDigit()
          } else if let status {
            Text(status)
              .foregroundStyle(.secondary)
          }
        }
        if let progress = measuredProgress, status != "Uploaded" {
          ProgressView(value: progress)
            .progressViewStyle(.linear)
            .accessibilityLabel("\(title) upload to server")
        }
      }
      .font(.caption)
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityElement(children: .combine)
    }
  }
}

@MainActor
private struct PipelinePhotoDetail: View {
  let id: String
  let pipeline: PhotoPipelineStore
  let photoItems: PipelinePhotoItems
  let openCatalogItem: (CatalogItemRoute) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var isRetrying = false

  private var entry: PhotoPipelineEntry? {
    pipeline.entries.first { $0.id == id }
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        if let entry {
          VStack(alignment: .leading, spacing: 20) {
            PipelinePhotoImageSection(title: "Original", url: entry.originalURL, maxPixelSize: 4096,
              placeholder: entry.originalURL == nil ? "Original pending" : "Original unavailable on this iPhone")

            PipelinePhotoImageSection(title: "Quick preview", url: entry.lowResolutionURL, maxPixelSize: 1600,
              placeholder: "Low-resolution shot unavailable")

            PipelinePhotoStatus(entry: entry, showsItems: false)

            Text(entry.capturedAt, format: .dateTime.month(.wide).day().year().hour().minute())
              .font(.subheadline)
              .foregroundStyle(.secondary)

            if let message = entry.message, !message.isEmpty {
              Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }

            PipelinePhotoItemsSection(entry: entry, photoItems: photoItems, openCatalogItem: openCatalogItem)

            if let error = pipeline.errorMessage {
              Text(error).font(.footnote).foregroundStyle(.secondary)
            }

            if pipeline.canRetryProcessing(id) {
              Button("Retry processing") {
                Task { await pipeline.retryProcessing(id) }
              }
              .buttonStyle(.borderedProminent)
              .foregroundStyle(AppTheme.background)
              .controlSize(.large)
              .disabled(pipeline.isRetryingProcessing(id))
              .accessibilityHint("Retries processing on the server without uploading the original again")
            }

            if pipeline.canRetry(id) {
              Button(entry.stage == .keptLocal ? "Upload original" : "Retry") {
                guard !isRetrying, pipeline.canRetry(id) else { return }
                isRetrying = true
                Task {
                  defer { isRetrying = false }
                  await pipeline.retry(id)
                }
              }
              .buttonStyle(.borderedProminent)
              .foregroundStyle(AppTheme.background)
              .controlSize(.large)
              .disabled(isRetrying)
            }

            if entry.stage.canKeepPhotoLocal && pipeline.canSkipOriginal(id) {
              Button("Skip original upload") {
                guard self.entry?.stage.canKeepPhotoLocal == true else { return }
                pipeline.keepLocal(id)
              }
              .buttonStyle(.bordered)
              .controlSize(.large)
              .disabled(isRetrying)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(AppTheme.pagePadding)
        } else {
          ContentUnavailableView("Photo unavailable", systemImage: "photo")
        }
      }
      .refreshable {
        guard let entry else { return }
        await photoItems.load(entry, force: true)
      }
      .background(AppTheme.background)
      .navigationTitle("Photo")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .tint(AppTheme.accent)
  }
}

@MainActor
private struct PipelinePhotoImageSection: View {
  let title: String
  let url: URL?
  let maxPixelSize: Int
  let placeholder: String

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title)
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      LocalPipelinePhoto(url: url, maxPixelSize: maxPixelSize, contentMode: .fit,
        placeholder: placeholder)
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: AppTheme.photoCornerRadius))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(url == nil ? placeholder : title)
    }
  }
}

@MainActor
private struct PipelinePhotoItemsSection: View {
  private struct LoadKey: Equatable {
    let source: PipelinePhotoItems.Key?
    let stage: PhotoPipelineStage
    let reportedCount: Int?
    let catalogRevision: Int
    let retryRevision: Int
    let isActive: Bool
  }

  let entry: PhotoPipelineEntry
  let photoItems: PipelinePhotoItems
  let openCatalogItem: (CatalogItemRoute) -> Void
  @Environment(\.scenePhase) private var scenePhase
  @ScaledMetric(relativeTo: .body) private var thumbnailSize: CGFloat = 64
  @State private var retryRevision = 0

  var body: some View {
    let key = PipelinePhotoItems.Key(entry: entry)
    let snapshot = photoItems.snapshot(for: entry)
    let loadKey = LoadKey(source: key, stage: entry.stage, reportedCount: entry.itemCount,
      catalogRevision: photoItems.revision, retryRevision: retryRevision, isActive: scenePhase == .active)
    VStack(alignment: .leading, spacing: 12) {
      Text(snapshot?.items.map { $0.count == 1 ? "1 item" : "\($0.count.formatted()) items" } ?? "Items")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)

      if let key {
        if let error = snapshot?.error {
          CatalogInlineError(message: snapshot?.items == nil ? error : "Showing saved items. \(error)") {
            retryRevision += 1
          }
        }
        if let items = snapshot?.items {
          if snapshot?.isLoading == true {
            ProgressView("Refreshing items…")
              .font(.subheadline)
          }
          if items.isEmpty {
            Text(entry.stage == .complete || entry.stage == .failed
              ? "No items found in this photo." : "No items yet. Items appear as processing finishes.")
              .font(.subheadline)
              .foregroundStyle(.secondary)
          } else {
            LazyVStack(spacing: 0) {
              ForEach(items) { item in
                itemRow(item, serverBaseURL: key.serverBaseURL)
                if item.id != items.last?.id { Divider() }
              }
            }
          }
        } else if snapshot?.error == nil || snapshot?.isLoading == true {
          ProgressView("Loading items…")
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      } else {
        Text(unavailableMessage)
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .task(id: loadKey) {
      guard loadKey.isActive else { return }
      await photoItems.load(entry, force: true)
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(60)) } catch { return }
        await photoItems.load(entry, force: true)
      }
    }
  }

  private var unavailableMessage: String {
    if entry.stage == .previewOnly {
      return "Items are available on uploaded original photos."
    }
    if let sourceID = entry.sourceID, !sourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return "Items are unavailable because this photo has no valid saved catalog server."
    }
    if entry.stage == .complete || entry.stage == .uploaded || entry.stage == .processing {
      return "Items are unavailable because this photo has no saved source."
    }
    return "Items will appear after this photo is uploaded and processed."
  }

  private func itemRow(_ item: CatalogItem, serverBaseURL: URL) -> some View {
    Button {
      openCatalogItem(CatalogItemRoute(itemID: item.id, serverBaseURL: serverBaseURL))
    } label: {
      HStack(spacing: 12) {
        CatalogArtwork(url: CatalogAPI(baseURL: serverBaseURL).mediaURL(item.thumbnailUrl), aspectRatio: 1)
          .frame(width: min(thumbnailSize, 104), height: min(thumbnailSize, 104))
          .clipShape(RoundedRectangle(cornerRadius: 10))
        VStack(alignment: .leading, spacing: 4) {
          Text(item.name.isEmpty ? "Unnamed item" : item.name)
            .font(.body.weight(.medium))
          Text(item.category)
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
      .padding(.vertical, 10)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityHint("Opens Catalog to rename, reclassify, or merge this item")
  }
}

private extension PhotoPipelineStage {
  var pipelineSymbol: String {
    switch self {
    case .receiving: "arrow.down.to.line"
    case .preview, .previewOnly: "photo"
    case .waiting: "clock"
    case .uploading: "arrow.up"
    case .uploaded: "checkmark"
    case .processing: "circle.dotted"
    case .complete: "checkmark.circle.fill"
    case .failed: "exclamationmark.circle"
    case .keptLocal: "iphone"
    }
  }

  var pipelineColor: Color {
    switch self {
    case .complete, .keptLocal: AppTheme.accent
    default: .secondary
    }
  }

  var canKeepPhotoLocal: Bool {
    switch self {
    case .receiving, .preview, .waiting, .failed: true
    default: false
    }
  }

  var hasCompletedPhoto: Bool {
    switch self {
    case .complete: true
    default: false
    }
  }
}

@MainActor
struct LocalPipelinePhoto: View {
  let url: URL?
  let maxPixelSize: Int
  var contentMode: ContentMode = .fill
  var retainsPreviousImage = false
  var placeholder: String? = nil
  @State private var preview: UIImage?
  @State private var loadedURL: URL?

  private struct Request: Equatable {
    let url: URL?
    let maxPixelSize: Int
  }

  var body: some View {
    GeometryReader { geometry in
      ZStack {
        AppTheme.secondaryBackground
        if let preview, loadedURL == url || (retainsPreviousImage && url != nil) {
          Image(uiImage: preview)
            .resizable()
            .aspectRatio(contentMode: contentMode)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        } else {
          VStack(spacing: 8) {
            Image(systemName: "photo")
              .font(.title2)
              .foregroundStyle(.tertiary)
            if let placeholder {
              Text(placeholder)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }
          }
          .padding()
        }
      }
      .frame(width: geometry.size.width, height: geometry.size.height)
    }
    .task(id: Request(url: url, maxPixelSize: maxPixelSize)) {
      if !retainsPreviousImage || url == nil {
        preview = nil
        loadedURL = nil
      }
      guard let url, url.isFileURL else { return }
      let pixelLimit = max(1, maxPixelSize)
      let loading = Task.detached(priority: .utility) { () -> UIImage? in
        guard !Task.isCancelled,
          let source = CGImageSourceCreateWithURL(url as CFURL, [
            kCGImageSourceShouldCache: false,
          ] as CFDictionary),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelLimit,
            kCGImageSourceShouldCacheImmediately: true,
          ] as CFDictionary), !Task.isCancelled else { return nil }
        return UIImage(cgImage: image)
      }
      let loaded = await withTaskCancellationHandler {
        await loading.value
      } onCancel: {
        loading.cancel()
      }
      guard !Task.isCancelled else { return }
      if let loaded {
        preview = loaded
        loadedURL = url
      }
    }
  }
}
