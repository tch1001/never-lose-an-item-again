import AVFoundation
import AVKit
import Combine
import SwiftUI

struct CatalogSightingLabels: View {
  let sighting: CatalogSighting

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(sighting.observedAt, format: .dateTime.year().month(.abbreviated).day().hour().minute().second())
        .font(.subheadline.weight(.semibold))
      if let timestampLabel = sighting.timestampLabel {
        Text(timestampLabel)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if let offset = sighting.videoOffset {
        Label("Video \(offset)", systemImage: "film")
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }
    }
  }
}

@MainActor
struct CatalogEvidenceScreen: View {
  let api: CatalogAPI
  let sighting: CatalogSighting
  @Environment(\.dismiss) private var dismiss

  init(api: CatalogAPI, sighting: CatalogSighting) {
    self.api = api
    self.sighting = sighting
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          CatalogSightingLabels(sighting: sighting)
          if let context = api.mediaURL(sighting.contextUrl) {
            Text("Context frame")
              .font(.headline)
              .accessibilityAddTraits(.isHeader)
            CatalogArtwork(url: context, aspectRatio: 4.0 / 3.0, isContext: true,
              boundingBox: sighting.normalizedBoundingBox, loadsOriginal: true)
              .clipShape(RoundedRectangle(cornerRadius: 16))
          } else if let crop = api.mediaURL(sighting.thumbnailUrl) {
            Text("Item crop")
              .font(.headline)
              .accessibilityAddTraits(.isHeader)
            CatalogArtwork(url: crop, aspectRatio: 1.5, loadsOriginal: true)
              .clipShape(RoundedRectangle(cornerRadius: 16))
          }
          if let url = api.mediaURL(sighting.videoUrl) {
            NavigationLink {
              CatalogVideoPlayback(url: url, offset: sighting.videoTimeSeconds)
            } label: {
              Label(sighting.videoOffset.map { "Play video from \($0)" } ?? "Play footage", systemImage: "play.fill")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
          }
        }
        .frame(maxWidth: 640, alignment: .leading)
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .center)
      }
      .navigationTitle("Sighting evidence")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
  }
}

@MainActor
private struct CatalogVideoPlayback: View {
  let url: URL
  let offset: Double?
  @State private var player: AVPlayer?
  @State private var ready = false
  @State private var failed = false
  @State private var revision = 0

  init(url: URL, offset: Double?) {
    self.url = url
    self.offset = offset
  }

  var body: some View {
    Group {
      if failed {
        ContentUnavailableView {
          Label("Video unavailable", systemImage: "film")
        } description: {
          Text("Try again. If the footage still won’t play, check the server connection.")
        } actions: {
          Button("Try again") { revision += 1 }
            .buttonStyle(.borderedProminent)
        }
      } else if ready, let player {
        VideoPlayer(player: player)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Color.black)
      } else {
        ProgressView("Opening video…")
      }
    }
    .navigationTitle("Footage")
    .navigationBarTitleDisplayMode(.inline)
    .task(id: revision) { await prepare() }
    .onDisappear { player?.pause() }
    .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime)) { notification in
      guard let current = player?.currentItem, (notification.object as? AVPlayerItem) === current else { return }
      failed = true
    }
  }

  private func prepare() async {
    failed = false
    ready = false
    player?.pause()
    let item = AVPlayerItem(url: url)
    let playback = AVPlayer(playerItem: item)
    player = playback

    do {
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: .seconds(25))
      while item.status == .unknown && clock.now < deadline {
        try await Task.sleep(for: .milliseconds(150))
      }
      try Task.checkCancellation()
      guard item.status == .readyToPlay else {
        failed = true
        return
      }

      if let offset, offset.isFinite, offset > 0 {
        let time = CMTime(seconds: offset, preferredTimescale: 60_000)
        let didSeek = await withTaskCancellationHandler {
          await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            playback.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { completed in
              continuation.resume(returning: completed)
            }
          }
        } onCancel: {
          Task { @MainActor in item.cancelPendingSeeks() }
        }
        try Task.checkCancellation()
        guard didSeek else {
          failed = true
          return
        }
      }
      ready = true
      playback.play()
    } catch is CancellationError {
      playback.pause()
    } catch {
      failed = true
    }
  }
}
