import SwiftUI

struct CameraScreen: View {
  let model: CameraModel
  @State private var showFullScreen = false
  @State private var showReconnectConfirmation = false
  @State private var showPhotoTools = false

  var body: some View {
    @Bindable var model = model
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          VStack(alignment: .leading, spacing: 6) {
            Label(model.deviceName, systemImage: "eyeglasses")
              .font(.headline)
            Text(model.registrationLabel).font(.caption).foregroundStyle(.secondary)
          }

          LivePreview(model: model) { showFullScreen = true }

          ConnectionStatusCard(model: model)

          StreamMeasurements(model: model)

          PhotoRecoverySection(model: model)

          Picker("Capture mode", selection: $model.captureQuality) {
            ForEach(CaptureQualityMode.allCases) { quality in
              Text(quality.title).tag(quality)
            }
          }
          .disabled(model.hasSession || model.isCheckingCamera || model.isRequestingPermission)
          Text(model.captureQuality.isPhoto
            ? "Each press requests a full-resolution photo immediately. Keep your head steady for the shot. The original transfers to this iPhone, then uploads separately."
            : "Video requests the SDK’s maximum 720 × 1280 resolution at only 2 fps to prioritize detail. The glasses can still lower the delivered quality.")
            .font(.footnote).foregroundStyle(.secondary)
          if model.captureQuality == .buttonPhoto {
            Toggle("Quick preview + full photo", isOn: $model.quickPreviewEnabled)
              .disabled(model.hasSession)
            Text("Requests two separate shots per press. Preview speed depends on the glasses’ transfer queue; full photos are never deliberately delayed. Disarm to change this setting.")
              .font(.caption).foregroundStyle(.secondary)
            Toggle("Spoken capture confirmations", isOn: $model.spokenFeedback)
            Text("Speech uses the currently selected audio output and volume. Select your glasses as the iPhone audio output to hear it hands-free.")
              .font(.caption).foregroundStyle(.secondary)
            Toggle("Automatically queue button photos for the server", isOn: $model.autoUploadButtonPhotos)
            Text("Arm once, then use only the physical camera button. The glasses screen stays off and touchpad gestures never take photos. Keep this app open to receive photos and hear audio feedback.")
              .font(.footnote).foregroundStyle(.secondary)
            Text(model.buttonInputStatus).font(.footnote).textSelection(.enabled)
            Text(model.lastInputDescription).font(.caption).foregroundStyle(.secondary)
            Text("\(model.capturedThisSessionCount) captured and saved this session · \(model.pendingPhotoCount) waiting for server")
              .font(.footnote)
            if model.outstandingCaptureCount > 0 {
              Text("\(model.outstandingCaptureCount) capture requests awaiting an original from the glasses")
                .font(.caption).foregroundStyle(.secondary)
            }
            if let feedback = model.captureFeedback {
              Text(feedback).font(.footnote).foregroundStyle(.orange)
            }
          }

          if model.registration != .registered {
            Button {
              Task { await model.register() }
            } label: {
              Label("Register with Meta AI", systemImage: "link")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isRegistering || model.registration == .registering)
            Text("Enable Developer Mode for your glasses in Meta AI, then register this app.")
              .font(.footnote).foregroundStyle(.secondary)
            if !model.registrationDetail.isEmpty {
              Text(model.registrationDetail).font(.caption).textSelection(.enabled)
            }
          } else {
            Button {
              if model.hasSession { model.stop() }
              else { Task { await model.start() } }
            } label: {
              Label(model.captureQuality.isPhoto
                ? (model.hasSession ? (model.captureQuality == .buttonPhoto ? "Disarm glasses button" : "Cancel photo capture") : model.captureQuality.buttonTitle)
                : (model.hasSession ? (model.streamState == .streaming ? "Stop camera" : "Cancel connection") : "Start glasses camera"),
                systemImage: model.hasSession ? "stop.fill" : "video.fill")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isRequestingPermission || model.isCheckingCamera)
          }

          if let photo = model.capturedPhoto {
            GroupBox("Latest original photo") {
              VStack(alignment: .leading, spacing: 10) {
                Text("\(photo.width) × \(photo.height) pixels · \(Double(photo.bytes) / 1_000_000, specifier: "%.2f") MB")
                  .font(.headline.monospacedDigit())
                Text(model.photoStatus).font(.footnote).foregroundStyle(.secondary)
                ShareLink("Share original", item: photo.fileURL)
                Button(model.latestPhotoIsSent ? "Already received by server" : (model.isUploadingPhoto ? "Sending…" : "Send full-resolution photo to catalog")) {
                  Task { await model.sendCapturedPhoto() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isUploadingPhoto || model.latestPhotoIsSent)
                if let status = model.photoUploadStatus {
                  Text(status).font(.footnote).textSelection(.enabled)
                }
                Text("The original stays on this iPhone. JPEG originals upload unchanged; other formats convert to maximum-quality JPEG without resizing. Catalog time is the upload/phone-receipt time, not the photo’s earlier capture time.")
                  .font(.caption).foregroundStyle(.secondary)
              }.frame(maxWidth: .infinity, alignment: .leading)
            }
          }

          if model.pendingPhotoCount > 0 {
            VStack(alignment: .leading, spacing: 8) {
              Text("\(model.pendingPhotoCount) full-resolution originals queued on this iPhone")
                .font(.subheadline)
              Button("Retry queued uploads") { Task { await model.resumePhotoUploads() } }
                .buttonStyle(.bordered).disabled(model.isUploadingPhoto)
              Text("Uploads run one at a time. Failed uploads stay queued across app restarts; originals are never deleted automatically.")
                .font(.caption).foregroundStyle(.secondary)
            }
          }

          GroupBox {
            VStack(alignment: .leading, spacing: 12) {
              Label("Save to your item catalog", systemImage: "network")
                .font(.headline)
              Text("Send camera frames to your home server to find items and remember when they were last seen. Turn on Tailscale on this iPhone to connect.")
                .font(.footnote).foregroundStyle(.secondary)
              TextField("wss://your-server.example/frames", text: $model.serverURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textFieldStyle(.roundedBorder)
                .disabled(model.serverActive)
              if model.captureQuality == .highVideo {
                Button(model.serverActive ? "Stop sending frames" : "Send to item catalog") {
                  if model.serverActive { model.disconnectServer() }
                  else { model.connectServer() }
                }
                .buttonStyle(.bordered)
                .disabled(!model.hasSession && !model.serverActive)
              }
              if !model.serverActive {
                Button("Use the server from Items settings") { model.useCatalogServer() }
                  .font(.footnote)
              }
              Text("\(model.serverStatus) · \(model.forwardedFrames) frames sent")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
          Text("Streaming stops when you leave the app. The iPhone previews and forwards frames; item recognition will run on your server.")
            .font(.footnote).foregroundStyle(.secondary)
          Text("For native recording instead: stop this app’s camera, record using the glasses’ capture controls, import through Meta AI into iPhone Photos, then use Items → Footage to import the original recording. This app cannot directly fetch the glasses’ saved recordings through the current SDK.")
            .font(.footnote).foregroundStyle(.secondary)
        }.padding()
      }
      .navigationTitle("Glasses Vision")
      .toolbar {
        Menu("Updates", systemImage: "ellipsis.circle") {
          Button("Photo import and upload tools") { showPhotoTools = true }
          Button("Refresh glasses connection") { model.refreshConnection() }
          Button("Reconnect in Meta AI") { showReconnectConfirmation = true }
          Button("Update glasses firmware") { Task { await model.openFirmwareUpdate() } }
          Button("Update app on glasses") { Task { await model.openGlassesAppUpdate() } }
        }
      }
      .confirmationDialog("Reconnect this app to Meta AI?", isPresented: $showReconnectConfirmation) {
        Button("Reconnect in Meta AI") { Task { await model.reconnectInMetaAI() } }
      } message: {
        Text("This resets this app’s glasses connection and opens registration again. You may need to approve camera access again.")
      }
      .fullScreenCover(isPresented: $showFullScreen) {
        FullScreenPreview(model: model)
      }
      .sheet(isPresented: $showPhotoTools) {
        PhotoQueueScreen(model: model)
          .safeAreaInset(edge: .top) {
            HStack {
              Spacer()
              Button("Done") { showPhotoTools = false }.padding()
            }.background(.background)
          }
      }
    }
  }
}

private struct ConnectionStatusCard: View {
  let model: CameraModel

  var body: some View {
    let guidance = model.connectionGuidance
    GroupBox {
      VStack(alignment: .leading, spacing: 10) {
        Label(guidance.title, systemImage: model.streamState == .streaming ? "checkmark.circle.fill" : "eyeglasses")
          .font(.headline)
        Text(guidance.message).font(.footnote).foregroundStyle(.secondary)
        Text(model.deviceSummary).font(.caption).foregroundStyle(.secondary)
        if !guidance.actions.isEmpty {
          ViewThatFits(in: .horizontal) {
            HStack { recoveryButtons(guidance) }
            VStack(alignment: .leading) { recoveryButtons(guidance) }
          }
        }
        if let detail = guidance.detail {
          DisclosureGroup("Technical details") {
            Text(detail).font(.caption).textSelection(.enabled)
          }.font(.caption)
        }
      }.frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  @ViewBuilder private func recoveryButtons(_ guidance: CameraConnectionIssue) -> some View {
    ForEach(guidance.actions) { action in
      Button(action.label) { Task { await model.recover(action) } }.buttonStyle(.bordered)
    }
  }
}

private struct LivePreview: View {
  let model: CameraModel
  let enterFullScreen: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ZStack {
        Color.black
        if let image = model.currentFrame {
          Image(uiImage: image).resizable().scaledToFit()
        } else {
          VStack(spacing: 12) {
            Image(systemName: "video").font(.largeTitle)
            Text("Your glasses’ view").font(.headline)
            Text("Start the camera to see live video").font(.caption)
          }.foregroundStyle(.white.opacity(0.8))
        }
      }
      .frame(height: 280)
      .clipShape(RoundedRectangle(cornerRadius: 18))
      .overlay(alignment: .topTrailing) {
        Button(action: enterFullScreen) {
          Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.headline).padding(12)
            .background(.black.opacity(0.65), in: Circle())
        }
        .tint(.white)
        .accessibilityLabel("Full-screen camera preview")
        .padding(10)
      }
      HStack {
        Label(model.status, systemImage: model.hasSession ? "circle.fill" : "circle")
          .foregroundStyle(model.hasSession ? .green : .secondary)
        Spacer()
        Text(model.dimensions)
      }.font(.caption)
    }
  }
}

private struct FullScreenPreview: View {
  let model: CameraModel
  @Environment(\.dismiss) private var dismiss
  @State private var showStatistics = true

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let image = model.currentFrame {
        Image(uiImage: image).resizable().scaledToFit()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        Text("Waiting for camera frames").foregroundStyle(.white)
      }
      VStack {
        HStack {
          Button { dismiss() } label: {
            Image(systemName: "xmark").padding(14)
              .background(.black.opacity(0.65), in: Circle())
          }
          .accessibilityLabel("Exit full screen")
          Spacer()
          Button { showStatistics.toggle() } label: {
            Image(systemName: "chart.bar.xaxis").padding(14)
              .background(.black.opacity(0.65), in: Circle())
          }
          .accessibilityLabel(showStatistics ? "Hide stream statistics" : "Show stream statistics")
        }
        Spacer()
        if showStatistics {
          VStack(alignment: .leading, spacing: 4) {
            Text(model.status).font(.headline)
            Text("\(model.statistics.framesPerSecond, specifier: "%.1f") fps · \(model.statistics.megabitsPerSecond, specifier: "%.2f") Mbps decoded")
            Text(model.dimensions).font(.caption)
          }
          .monospacedDigit()
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding().background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
        }
      }.padding()
    }
    .tint(.white)
    .foregroundStyle(.white)
    .statusBarHidden()
  }
}

private struct StreamMeasurements: View {
  let model: CameraModel

  var body: some View {
    GroupBox {
      VStack(alignment: .leading, spacing: 12) {
        Label("Camera measurements", systemImage: "speedometer").font(.headline)
        Text(model.captureQuality.isPhoto
          ? "Requested: full-resolution still · highest photo quality · original saved unchanged."
          : "Requested: 720 × 1280 · 2 fps · 95% JPEG quality. Server forwarding stays capped at 6 fps.")
          .font(.footnote).foregroundStyle(.secondary)
        Text("Received: \(model.dimensions)")
          .font(.subheadline.monospacedDigit())
        if model.captureQuality == .highVideo, model.hasSession, model.statistics.width > 0,
          min(model.statistics.width, model.statistics.height) < 720 {
          Label("The stream is below the requested resolution. Keep the iPhone near your glasses and reconnect if the picture stays blocky. More JPEG quality cannot restore detail already missing from the glasses stream.", systemImage: "exclamationmark.triangle")
            .font(.footnote).foregroundStyle(.orange)
        }
        Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 10) {
          GridRow {
            metric("Received", value: String(format: "%.1f fps", model.statistics.framesPerSecond))
            metric("Decoded data rate", value: String(format: "%.2f Mbps", model.statistics.megabitsPerSecond))
          }
          GridRow {
            metric("Average rate", value: String(format: "%.2f Mbps", model.statistics.averageMegabitsPerSecond))
            metric("Peak 1s rate", value: String(format: "%.2f Mbps", model.statistics.peakMegabitsPerSecond))
          }
          GridRow {
            metric("Received data", value: String(format: "%.2f MB", model.statistics.megabytes))
            metric("Average frame", value: String(format: "%.1f KB", model.statistics.averageFrameKilobytes))
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
        Text("\(model.statistics.frames) frames · \(model.statistics.elapsed, specifier: "%.0f") seconds")
          .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        Button(model.measurementSecondsRemaining > 0
          ? "Measuring… \(model.measurementSecondsRemaining)s left" : "Run 30-second test") {
          model.measureThirtySeconds()
        }
        .buttonStyle(.bordered)
        .disabled(model.streamState != .streaming || model.measurementSecondsRemaining > 0)
        if let benchmark = model.benchmark {
          Text("Test result: \(benchmark.averageFramesPerSecond, specifier: "%.1f") fps · \(benchmark.averageMegabitsPerSecond, specifier: "%.2f") Mbps decoded · \(benchmark.megabytes, specifier: "%.2f") MB over \(benchmark.elapsed, specifier: "%.1f")s")
            .font(.footnote.monospacedDigit()).textSelection(.enabled)
        }
        Text("Counts every SDK frame before preview throttling. Data rates describe decoded frame buffers, including buffer padding. Bluetooth/Wi-Fi traffic and compression overhead are not exposed here. Preview is capped at 12 fps.")
          .font(.caption).foregroundStyle(.secondary)
      }.frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func metric(_ label: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(label).font(.caption).foregroundStyle(.secondary)
      Text(value).font(.headline.monospacedDigit())
    }
  }
}
