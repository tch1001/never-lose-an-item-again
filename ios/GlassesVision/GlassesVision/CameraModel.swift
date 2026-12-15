import Foundation
import CoreBluetooth
import CryptoKit
import AVFoundation
import MWDATCamera
import MWDATCore
import MWDATInputs
import Observation
import UIKit

@Observable
@MainActor
final class CameraModel {
  var registration: RegistrationState
  var deviceName = "Wear your glasses to connect"
  var hasDevice = false
  var sessionState: DeviceSessionState = .idle
  var streamState: StreamState = .stopped
  var currentFrame: UIImage?
  var captureQuality = CaptureQualityMode.buttonPhoto
  var capturedPhoto: CapturedGlassesPhoto?
  var photoStatus = "Full-resolution photos prioritize detail over frame rate."
  var photoUploadStatus: String?
  var isUploadingPhoto = false
  var photoReady = false
  var buttonInputStatus = "Not armed"
  var autoUploadButtonPhotos = true
  var quickPreviewEnabled = UserDefaults.standard.object(forKey: "capture.quickPreview") as? Bool ?? true {
    didSet { UserDefaults.standard.set(quickPreviewEnabled, forKey: "capture.quickPreview") }
  }
  let photoUploads = PhotoUploadLedger()
  var captureEvents: [String] = []
  var lastInputDescription = "No glasses-button event received in this session"
  var photoTransferFraction = 0.0
  var photoTransferBytes: UInt64 = 0
  var photoTransferTotal: UInt64 = 0
  var spokenFeedback = true
  var captureFeedback: String?
  var unmatchedPhotoURLs: [URL] = []
  var pendingPhotoRequests: [PendingPhotoRequest] = [] {
    didSet {
      if let data = try? JSONEncoder().encode(pendingPhotoRequests) {
        UserDefaults.standard.set(data, forKey: "capture.pendingPhotoRequests")
      }
    }
  }
  var isCapturingPhoto: Bool { photoCaptures.isReceiving }
  var outstandingCaptureCount: Int { photoCaptures.outstandingCount }
  var capturedThisSessionCount: Int { photoCaptures.savedCount }
  private var photoCaptures = PhotoCaptureTracker()
  private var dualCaptures = DualPhotoCaptureTracker(receivesDeduplicatedImageData: true)
  @ObservationIgnored private var sessionUsesDualCapture = true
  @ObservationIgnored private var deliveredPhotoKeys: Set<String> = []
  private struct PreviewUpload {
    let id: UUID
    let task: Task<Void, Never>
  }
  @ObservationIgnored private var earlyPreviewUploads: [PhotoPreviewUploads.Key: PreviewUpload] = [:]
  @ObservationIgnored private var deferredPhotos: [(url: URL, role: DualPhotoCaptureTracker.Role, receivedAt: Date, exposureDate: Date?, uncertainty: TimeInterval)] = []
  @ObservationIgnored private var photoDeliveryTask: Task<Void, Never>?
  var pendingPhotoCount: Int { photoUploads.pendingCount }
  var latestPhotoIsSent: Bool {
    guard let capturedPhoto else { return false }
    return photoUploads.entries.contains { $0.id == capturedPhoto.fileURL.lastPathComponent && $0.phase == .sent }
  }
  var dimensions = "Waiting for frames"
  var serverURL = UserDefaults.standard.string(forKey: "videoServerURL")
    ?? (Bundle.main.object(forInfoDictionaryKey: "VideoServerURL") as? String ?? "")
  var serverStatus = "Not connected"
  var serverActive = false
  var forwardedFrames = 0
  var errorMessage: String?
  var registrationDetail = ""
  var showCameraPermission = false
  var isRegistering = false
  var isRequestingPermission = false
  var connectionIssue: CameraConnectionIssue?
  var deviceState: DeviceState?
  var bluetoothState: CBManagerState = .unknown
  var discoveredDeviceCount = 0
  var isCheckingCamera = false
  var statistics = StreamStatistics()
  var benchmark: StreamStatistics?
  var measurementSecondsRemaining = 0

  @ObservationIgnored private let wearables = Wearables.shared
  @ObservationIgnored private var selector: AutoDeviceSelector
  @ObservationIgnored private var session: DeviceSession?
  @ObservationIgnored private var camera: MWDATCamera.Camera?
  @ObservationIgnored private var processor: FrameProcessor?
  @ObservationIgnored private let relay = VideoRelay()
  @ObservationIgnored private var sessionID = UUID()
  @ObservationIgnored private var relayID = UUID()
  @ObservationIgnored private let tokens = ListenerTokenBag()
  @ObservationIgnored private var registrationTask: Task<Void, Never>?
  @ObservationIgnored private var deviceTask: Task<Void, Never>?
  @ObservationIgnored private var deviceListTask: Task<Void, Never>?
  @ObservationIgnored private let deviceTokens = ListenerTokenBag()
  @ObservationIgnored private let bluetooth = GlassesBluetoothMonitor()
  @ObservationIgnored private var startupTimeoutTask: Task<Void, Never>?
  @ObservationIgnored private var hasReceivedFrame = false
  @ObservationIgnored private var monitoredDeviceID: DeviceIdentifier?
  @ObservationIgnored private var permissionRequestID = UUID()
  @ObservationIgnored private let streamMeter = StreamMeter()
  @ObservationIgnored private var statisticsTask: Task<Void, Never>?
  @ObservationIgnored private var measurementDeadline: TimeInterval?
  @ObservationIgnored private var previousIdleTimerSetting: Bool?
  @ObservationIgnored private var lastCaptureEvent: InputEvent?
  @ObservationIgnored private var announcedButtonReady = false
  @ObservationIgnored private var captureTimeoutTask: Task<Void, Never>?
  @ObservationIgnored private var photoCapabilityState: PhotoState = .stopped
  @ObservationIgnored private var inputs: Inputs?
  @ObservationIgnored private var inputTask: Task<Void, Never>?
  @ObservationIgnored private let speaker = AVSpeechSynthesizer()

  init() {
    registration = Wearables.shared.registrationState
    selector = AutoDeviceSelector(wearables: Wearables.shared)
    captureEvents = UserDefaults.standard.data(forKey: "capture.recentEvents")
      .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    pendingPhotoRequests = (UserDefaults.standard.data(forKey: "capture.pendingPhotoRequests")
      .flatMap { try? JSONDecoder().decode([PendingPhotoRequest].self, from: $0) } ?? []).map {
        var request = $0
        if request.failure == nil && request.previewOnly != true && request.originalFilename == nil {
          request.failure = "Camera session ended before the original arrived. Any preview is retained."
        }
        if let preview = request.previewURL,
          let support = try? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: false) {
          request.previewURL = support.appendingPathComponent("GlassesCaptures/QuickPreviews", isDirectory: true)
            .appendingPathComponent(preview.lastPathComponent)
        }
        if request.previewUploadedAt == nil { request.previewUploadProgress = nil }
        return request
      }
    NSLog("[GlassesVision] SDK configured; registration=%@", String(describing: registration))
    let savedQueue = UserDefaults.standard.stringArray(forKey: "capture.pendingUploads") ?? []
    if let support = try? FileManager.default.url(for: .applicationSupportDirectory,
      in: .userDomainMask, appropriateFor: nil, create: false) {
      let directory = support.appendingPathComponent("GlassesCaptures", isDirectory: true)
      for filename in savedQueue where filename == (filename as NSString).lastPathComponent {
        let url = directory.appendingPathComponent(filename)
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        photoUploads.register(PhotoUploadEntry(id: filename, width: 0, height: 0,
          byteCount: bytes, savedAt: Date(), capturedAt: nil, phase: .waiting))
      }
    }
    if let support = try? FileManager.default.url(for: .applicationSupportDirectory,
      in: .userDomainMask, appropriateFor: nil, create: false),
      let data = try? Data(contentsOf: support.appendingPathComponent("GlassesCaptures/verified-preview-pairs.json")),
      let pairs = try? JSONDecoder().decode([String: String].self, from: data) {
      let availablePairs = pairs.filter { captureID, filename in
        guard filename == (filename as NSString).lastPathComponent,
          let preview = pendingPhotoRequests.first(where: { $0.id == captureID })?.previewURL else { return false }
        return FileManager.default.fileExists(atPath: preview.path)
          && FileManager.default.fileExists(atPath: support.appendingPathComponent("GlassesCaptures")
            .appendingPathComponent(filename).path)
      }
      pendingPhotoRequests = PhotoCaptureCards.applyingVerifiedPairs(availablePairs, to: pendingPhotoRequests,
        originals: photoUploads.entries)
    }
    reconcileCaptureCards()
    if let support = try? FileManager.default.url(for: .applicationSupportDirectory,
      in: .userDomainMask, appropriateFor: nil, create: false) {
      unmatchedPhotoURLs = ((try? FileManager.default.contentsOfDirectory(
        at: support.appendingPathComponent("GlassesCaptures/Unclassified", isDirectory: true),
        includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "image" }
    }
    Task { [weak self] in
      let photo = try? await Task.detached { try CapturedGlassesPhoto.restoreLatest() }.value
      guard let self, let photo, self.capturedPhoto == nil, !self.hasSession else { return }
      self.capturedPhoto = photo
      self.currentFrame = photo.preview
      self.dimensions = "\(photo.width) × \(photo.height) · saved original photo"
      self.photoStatus = "Saved original restored. Share or upload whenever the server is reachable."
      self.registerSavedPhoto(photo)
    }
    recordCaptureEvent("App opened; the physical button is not armed yet")
    Task { [weak self] in
      let entries = await Task.detached(priority: .utility) { CapturedGlassesPhoto.savedEntries() }.value
      guard let self else { return }
      for entry in entries { self.photoUploads.register(entry) }
      self.reconcileCaptureCards()
    }
  }

  var hasSession: Bool { session != nil }

  var connectionGuidance: CameraConnectionIssue {
    if let connectionIssue { return connectionIssue }
    if bluetoothState == .poweredOff {
      return CameraConnectionIssue(title: "Bluetooth is off",
        message: "Turn Bluetooth on in iPhone Settings, then return here. The app will update the connection automatically.", actions: [.settings])
    }
    if bluetoothState == .unauthorized || CBCentralManager.authorization == .denied || CBCentralManager.authorization == .restricted {
      return CameraConnectionIssue(title: "Allow Bluetooth access",
        message: "Allow Bluetooth for Glasses Vision in iPhone Settings so it can find your glasses.", actions: [.settings])
    }
    if registration == .registering {
      return CameraConnectionIssue(title: "Finish connecting in Meta AI",
        message: "Approve or cancel the pending connection in Meta AI, then return here. If it has been stuck, use Reconnect from the connection menu.", actions: [.metaAI])
    }
    if registration == .unavailable {
      return CameraConnectionIssue(title: "Meta AI is not ready",
        message: "Open Meta AI, sign in, and connect your glasses. If Meta AI is missing, install it from the App Store.", actions: [.metaAI, .refresh])
    }
    if registration != .registered { return .registration }
    if isCheckingCamera {
      return CameraConnectionIssue(title: "Checking camera access",
        message: "Checking whether this app has camera permission. If the check is stuck, refresh the connection and try again.", actions: [.refresh, .metaAI])
    }
    if isRequestingPermission {
      return CameraConnectionIssue(title: "Approve camera access in Meta AI",
        message: "Finish the permission request in Meta AI, then return to this app. If you cancelled there, tap Start glasses camera again.", actions: [.metaAI])
    }
    if hasSession {
      if sessionState == .paused {
        return CameraConnectionIssue(title: "Glasses session is paused",
          message: "The glasses paused this session. A reserved native control may have handled the press instead of delivering an app event. A touchpad tap may resume it; use native capture mode for photos that do not depend on this app.", actions: [.refresh])
      }
      if captureQuality.isPhoto {
        return CameraConnectionIssue(title: captureQuality == .buttonPhoto ? "Glasses button session" : "Capturing a full-resolution photo",
          message: photoStatus + " Keep the glasses on while the original transfers.", actions: [])
      }
      if streamState == .streaming {
        return CameraConnectionIssue(title: "Camera is live",
          message: "Your glasses are connected. Keep this app open while streaming.", actions: [])
      }
      if streamState == .paused || sessionState == .paused {
        return CameraConnectionIssue(title: "Camera is paused",
          message: "The glasses paused the session. Check whether they are still on your face; try the camera again to start a fresh session.", actions: [.retry])
      }
      return CameraConnectionIssue(title: "Connecting to the camera",
        message: "Keep your glasses on and nearby. Approve a connection prompt if iOS or Meta AI shows one. You can cancel using the camera button below.", actions: [.metaAI])
    }
    if deviceState?.compatibility == .deviceUpdateRequired {
      return CameraConnectionIssue(title: "Glasses firmware needs an update",
        message: "Install the glasses software update in Meta AI, then return and refresh the connection.", actions: [.firmware, .refresh])
    }
    if deviceState?.compatibility == .sdkUpdateRequired {
      return CameraConnectionIssue(title: "Update Glasses Vision",
        message: "These glasses need a newer version of this iPhone app. Install the latest development build before trying again.", actions: [.metaAI])
    }
    if deviceState?.hingeState == .closed {
      return CameraConnectionIssue(title: "Open the glasses arms",
        message: "Open both arms and put the glasses on. The camera becomes available when the glasses are ready.", actions: [.refresh])
    }
    if deviceState?.donState == .doffed {
      return CameraConnectionIssue(title: "Put your glasses on",
        message: "The glasses report that they are not being worn. Put them on, wait a moment, then start the camera.", actions: [.refresh])
    }
    if !hasDevice { return .noDevice }
    return CameraConnectionIssue(title: "Ready to start",
      message: "Your glasses are available. Choose a capture mode and use the camera button below.", actions: [.refresh])
  }

  var deviceSummary: String {
    guard let deviceState else { return "\(discoveredDeviceCount) devices found · waiting for glasses state" }
    var parts = ["Link: \(deviceState.linkState)"]
    if let battery = deviceState.batteryLevel { parts.append("Battery: \(battery)%") }
    if deviceState.donState != .unknown { parts.append(deviceState.donState == .donned ? "Worn" : "Not worn") }
    return parts.joined(separator: " · ")
  }

  var status: String {
    if isRequestingPermission { return "Waiting for camera permission" }
    if session == nil { return "Ready" }
    if captureQuality.isPhoto { return photoStatus }
    if sessionState != .started { return "Session: \(sessionState.description)" }
    switch streamState {
    case .stopped: return "Camera stopped"
    case .starting: return "Starting camera"
    case .waitingForDevice: return "Waiting for glasses"
    case .streaming: return "Live"
    case .paused: return "Paused by glasses"
    case .stopping: return "Stopping camera"
    }
  }

  var registrationLabel: String {
    switch registration {
    case .unavailable: return "Meta AI unavailable"
    case .available: return "Register with Meta AI"
    case .registering: return "Registering…"
    case .registered: return "Registered with Meta AI"
    @unknown default: return "Unknown registration state"
    }
  }

  func observe() {
    guard registrationTask == nil else { return }
    bluetooth.onChange = { [weak self] state in
      Task { @MainActor in self?.bluetoothState = state }
    }
    bluetooth.start()
    registrationTask = Task { [weak self, wearables] in
      for await state in wearables.registrationStateStream() {
        guard let self, !Task.isCancelled else { return }
        self.registration = state
        NSLog("[GlassesVision] registration=%@", String(describing: state))
        if state != .registered { self.stop() }
      }
    }
    observeSelectedDevice()
    deviceListTask = Task { [weak self, wearables] in
      for await identifiers in wearables.devicesStream() {
        guard let self, !Task.isCancelled else { return }
        self.discoveredDeviceCount = identifiers.count
        let identifier = self.selector.activeDevice ?? identifiers.first
        self.monitorDevice(identifier)
      }
    }
  }

  private func observeSelectedDevice() {
    deviceTask?.cancel()
    deviceTask = Task { [weak self, selector, wearables] in
      for await identifier in selector.activeDeviceStream() {
        guard let self, !Task.isCancelled else { return }
        self.hasDevice = identifier != nil
        if let identifier { self.monitorDevice(identifier) }
        if identifier != nil, self.connectionIssue?.title == CameraConnectionIssue.noDevice.title {
          self.connectionIssue = nil
        }
        self.deviceName = identifier.flatMap { wearables.deviceForIdentifier($0)?.nameOrId() }
          ?? "Wear your glasses to connect"
        NSLog("[GlassesVision] active device: %@", self.deviceName)
      }
    }
  }

  private func monitorDevice(_ identifier: DeviceIdentifier?) {
    deviceTokens.clear()
    monitoredDeviceID = identifier
    guard let identifier, let device = wearables.deviceForIdentifier(identifier) else {
      deviceState = nil
      return
    }
    deviceState = DeviceState(linkState: device.linkState, compatibility: device.compatibility(),
      batteryLevel: device.batteryLevel, chargingState: device.chargingState, donState: device.donState,
      hingeState: device.hingeState, thermalLevel: device.thermalLevel)
    device.addDeviceStateListener { [weak self] state in
      Task { @MainActor in
        guard let self, self.monitoredDeviceID == identifier else { return }
        self.deviceState = state
      }
    }.store(in: deviceTokens)
  }

  func register() async {
    guard !isRegistering else { return }
    isRegistering = true
    connectionIssue = nil
    registrationDetail = "Opening Meta AI to register this app…"
    NSLog("[GlassesVision] startRegistration requested")
    defer { isRegistering = false }
    do {
      try await wearables.startRegistration()
    } catch {
      let detail = String(describing: error)
      NSLog("[GlassesVision] registration error: %@ / %@", detail, error.localizedDescription)
      registrationDetail = "Registration failed: \(detail)"
      if error == .unauthorized {
        errorMessage = "Meta has not authorized this app to register. Check Developer Mode for these glasses and your linked, verified account in Wearables Developer Center."
      } else {
        errorMessage = error.localizedDescription
      }
    }
  }

  func handleCallback(_ url: URL) async {
    guard url.scheme == "glassesvision" else { return }
    NSLog("[GlassesVision] received Meta AI callback")
    do {
      _ = try await wearables.handleUrl(url)
      registrationDetail = "Meta AI callback handled: \(registrationLabel)"
    } catch {
      NSLog("[GlassesVision] callback error: %@ / %@", String(describing: error), error.localizedDescription)
      registrationDetail = "Meta AI callback failed: \(String(describing: error))"
      errorMessage = error.localizedDescription
    }
  }

  func start() async {
    guard !hasSession, !isRequestingPermission, !isCheckingCamera else { return }
    connectionIssue = nil
    guard registration == .registered, hasDevice,
      bluetoothState != .poweredOff, bluetoothState != .unauthorized,
      CBCentralManager.authorization != .denied, CBCentralManager.authorization != .restricted,
      deviceState?.hingeState != .closed, deviceState?.donState != .doffed,
      deviceState?.compatibility != .deviceUpdateRequired, deviceState?.compatibility != .sdkUpdateRequired
    else {
      report(connectionGuidance)
      return
    }
    isCheckingCamera = true
    let requestID = UUID()
    permissionRequestID = requestID
    defer { if permissionRequestID == requestID { isCheckingCamera = false } }
    do {
      let permission = try await wearables.checkPermissionStatus(.camera)
      guard permissionRequestID == requestID else { return }
      if permission == .granted {
        startSession()
      } else {
        showCameraPermission = true
      }
    } catch {
      report(CameraConnectionIssue(title: "Could not check camera access",
        message: "Open Meta AI and confirm the glasses connection, then retry camera access.",
        actions: [.retry, .metaAI], detail: error.localizedDescription))
    }
  }

  func allowCamera() async {
    guard !isRequestingPermission else { return }
    isRequestingPermission = true
    defer { isRequestingPermission = false }
    do {
      let permission = try await wearables.requestPermission(.camera)
      guard permission == .granted else {
        report(.stream(.permissionDenied))
        return
      }
      startSession()
    } catch {
      report(CameraConnectionIssue(title: "Camera access was not completed",
        message: "Return to Meta AI and allow this app to use the glasses camera, then try again.",
        actions: [.retry, .metaAI], detail: error.localizedDescription))
    }
  }

  private func startSession() {
    guard session == nil, registration == .registered else { return }
    let identifier = UUID()
    sessionID = identifier
    connectionIssue = nil
    hasReceivedFrame = false
    currentFrame = nil
    dimensions = "Waiting for frames"
    do {
      let newSession = try wearables.createSession(deviceSelector: selector)
      session = newSession
      newSession.statePublisher.listen { [weak self] state in
        Task { @MainActor in
          guard let self, self.sessionID == identifier else { return }
          self.sessionState = state
          self.recordCaptureEvent("Glasses session: \(state.description)")
          NSLog("[GlassesVision] session=%@", String(describing: state))
          if state == .started, self.camera == nil {
            if self.captureQuality == .buttonPhoto {
              self.attachButtonInputs(newSession)
            }
            self.startCamera()
          }
          if state == .stopped { self.stop() }
        }
      }.store(in: tokens)
      newSession.errorPublisher.listen { [weak self] error in
        Task { @MainActor in
          guard let self, self.sessionID == identifier else { return }
          self.report(.session(error))
          NSLog("[GlassesVision] session error: %@", String(describing: error))
          if error != .dwaOutOfStuRange { self.stop() }
        }
      }.store(in: tokens)
      sessionState = .starting
      try newSession.start()
      startupTimeoutTask?.cancel()
      startupTimeoutTask = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(30)) } catch { return }
        guard let self, self.sessionID == identifier, !self.hasReceivedFrame else { return }
        self.report(.timedOut)
        self.stop()
      }
    } catch {
      report(.session(error))
      stop()
    }
  }

  private func startCamera() {
    guard let session, session.state == .started else { return }
    do {
      let configuration = StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 2)
      guard let newCamera = try session.addCamera(config: configuration) else {
        errorMessage = "Camera is unavailable. Check the glasses connection and try again."
        stop()
        return
      }
      camera = newCamera
      if captureQuality.isPhoto {
        startFullResolutionPhoto(newCamera)
        return
      }
      let identifier = sessionID
      let frameProcessor = FrameProcessor(relay: relay)
      processor = frameProcessor
      streamMeter.reset()
      statistics = StreamStatistics()
      benchmark = nil
      startStatisticsUpdates()
      previousIdleTimerSetting = UIApplication.shared.isIdleTimerDisabled
      UIApplication.shared.isIdleTimerDisabled = true
      let meter = streamMeter
      newCamera.stream.statePublisher.listen { [weak self] state in
        Task { @MainActor in
          guard let self, self.sessionID == identifier else { return }
          if state == .stopped, self.camera?.stream.state != .stopped { return }
          self.streamState = state
          NSLog("[GlassesVision] stream=%@", String(describing: state))
          if state == .stopped { self.stop() }
        }
      }.store(in: tokens)
      newCamera.stream.errorPublisher.listen { [weak self] error in
        Task { @MainActor in
          guard let self, self.sessionID == identifier else { return }
          self.report(.stream(error))
          NSLog("[GlassesVision] stream error: %@", String(describing: error))
          self.stop()
        }
      }.store(in: tokens)
      newCamera.stream.videoFramePublisher.listen { [weak self] frame in
        meter.record(frame.sampleBuffer)
        frameProcessor.submit(frame) { [weak self] result in
          Task { @MainActor in
            guard let self, self.sessionID == identifier else { return }
            self.hasReceivedFrame = true
            self.startupTimeoutTask?.cancel()
            self.startupTimeoutTask = nil
            if let image = result.image { self.currentFrame = image }
            self.dimensions = "\(result.width) × \(result.height) · raw frames"
          }
        }
      }.store(in: tokens)
      streamState = .starting
      newCamera.stream.start()
    } catch {
      report(.session(error))
      stop()
    }
  }

  func stop() {
    sessionID = UUID()
    permissionRequestID = UUID()
    isCheckingCamera = false
    startupTimeoutTask?.cancel()
    startupTimeoutTask = nil
    statisticsTask?.cancel()
    statisticsTask = nil
    measurementDeadline = nil
    measurementSecondsRemaining = 0
    statistics.framesPerSecond = 0
    statistics.megabitsPerSecond = 0
    if let previousIdleTimerSetting {
      UIApplication.shared.isIdleTimerDisabled = previousIdleTimerSetting
      self.previousIdleTimerSetting = nil
    }
    processor?.invalidate()
    inputTask?.cancel()
    inputTask = nil
    inputs = nil
    captureTimeoutTask?.cancel()
    captureTimeoutTask = nil
    lastCaptureEvent = nil
    announcedButtonReady = false
    photoReady = false
    photoCapabilityState = .stopped
    if photoCaptures.isReceiving {
      recordCaptureEvent("Disarmed while awaiting \(photoCaptures.outstandingCount) originals; no deferred shutter requests exist")
    }
    photoCaptures.stopReceiving()
    for index in pendingPhotoRequests.indices where pendingPhotoRequests[index].failure == nil
      && pendingPhotoRequests[index].originalFilename == nil && pendingPhotoRequests[index].previewOnly != true {
      pendingPhotoRequests[index].failure = "Camera disarmed before the original arrived."
    }
    buttonInputStatus = "Not armed"
    recordCaptureEvent("SDK camera disarmed")
    tokens.clear()
    camera?.stop()
    session?.stop()
    camera = nil
    session = nil
    processor = nil
    sessionState = .idle
    streamState = .stopped
    currentFrame = nil
    dimensions = "Waiting for frames"
    disconnectServer()
  }

  private func startFullResolutionPhoto(_ newCamera: MWDATCamera.Camera) {
    let identifier = sessionID
    photoCaptures = PhotoCaptureTracker()
    dualCaptures = DualPhotoCaptureTracker(receivesDeduplicatedImageData: true)
    sessionUsesDualCapture = quickPreviewEnabled
    deliveredPhotoKeys.removeAll()
    deferredPhotos.removeAll()
    captureFeedback = nil
    photoStatus = "Preparing full-resolution capture…"
    previousIdleTimerSetting = UIApplication.shared.isIdleTimerDisabled
    UIApplication.shared.isIdleTimerDisabled = true
    newCamera.photo.statePublisher.listen { [weak self] state in
      Task { @MainActor in
        guard let self, self.sessionID == identifier else { return }
        self.photoCapabilityState = state
        if state == .stopped, self.photoReady {
          self.stop()
          self.photoStatus = "Glasses photo capability stopped. Arm the camera again."
          self.report(CameraConnectionIssue(title: "Glasses camera stopped",
            message: "The glasses stopped their photo capability. Keep them on, disarm/retry, and check Meta AI if it happens again.", actions: [.retry, .metaAI]))
          return
        }
        if state == .started, !self.photoReady {
          self.photoReady = true
          self.startupTimeoutTask?.cancel()
          self.photoStatus = "Camera ready. Waiting for physical-button controls…"
          self.announceButtonReady()
        }
      }
    }.store(in: tokens)
    newCamera.photo.transferProgressPublisher.listen { [weak self] progress in
      Task { @MainActor in
        guard let self, self.sessionID == identifier else { return }
        self.photoStatus = "Receiving camera photo: \(Int(progress.fraction * 100))%"
        self.photoTransferFraction = progress.fraction
        self.photoTransferBytes = progress.bytesReceived
        self.photoTransferTotal = progress.totalBytes
        self.photoCaptures.recordTransferActivity(now: ProcessInfo.processInfo.systemUptime)
      }
    }.store(in: tokens)
    newCamera.photo.errorPublisher.listen { [weak self] error in
      Task { @MainActor in
        guard let self, self.sessionID == identifier else { return }
        if self.sessionUsesDualCapture {
          if case .busy = error {
            self.reportUnassignedCaptureFailure("The glasses rejected one shot as busy. Other requested shots may still arrive.")
            return
          }
          if case .captureFailure = error {
            self.reportUnassignedCaptureFailure("One shot failed. Other requested shots may still arrive.")
            return
          }
        }
        if case .busy = error {
          self.photoCaptures.rejected()
          self.failLatestPhotoRequest("Camera busy. No new photo taken.")
          self.captureFeedback = "Glasses rejected the new capture as busy. No later shot is scheduled; any earlier transfer continues."
          self.recordCaptureEvent("SDK PhotoError.busy: immediate capture rejected; \(self.outstandingCaptureCount) earlier originals still pending",
            spoken: "Camera busy. No new photo taken")
          return
        }
        if case .captureFailure = error {
          self.photoCaptures.rejected()
          self.failLatestPhotoRequest("The glasses could not take this photo.")
          self.captureFeedback = "A capture failed: \(error.localizedDescription). Press again when ready; no automatic retake is scheduled."
          self.recordCaptureEvent("SDK rejected a capture: \(error.localizedDescription)", spoken: "Photo failed")
          return
        }
        self.stop()
        self.photoStatus = "Photo capture failed"
        self.recordCaptureEvent("Capture failed: \(error.localizedDescription)", spoken: "Photo failed")
        self.report(CameraConnectionIssue(title: "Full-resolution capture failed",
          message: "\(error.localizedDescription) Reconnect in Meta AI and retry. Standalone full-resolution capture is experimental; if it is unsupported, record on the glasses and import through Meta AI instead.",
          actions: [.retry, .metaAI]))
      }
    }.store(in: tokens)
    newCamera.photo.photoDataPublisher.listen { [weak self] capture in
      Task { @MainActor in
        guard let self, self.sessionID == identifier else { return }
        let previous = self.photoDeliveryTask
        self.photoDeliveryTask = Task { [weak self] in
          await previous?.value
          guard let self, self.sessionID == identifier else { return }
          await self.receivePhotoData(capture.imageData, receivedAt: capture.timestamp)
        }
      }
    }.store(in: tokens)
    schedulePhotoTimeout(identifier)
    newCamera.photo.start()
  }

  private func receivePhotoData(_ data: Data, receivedAt: Date) async {
    photoCaptures.recordTransferActivity(now: ProcessInfo.processInfo.systemUptime)
    do {
      let size = try PhotoPreview.dimensions(data)
      guard deliveredPhotoKeys.insert(SHA256.hash(data: data).description).inserted else { return }
      let role = sessionUsesDualCapture ? DualPhotoCaptureTracker.role(width: size.width, height: size.height) : .original
      let directory = try FileManager.default.url(for: .applicationSupportDirectory,
        in: .userDomainMask, appropriateFor: nil, create: true)
        .appendingPathComponent("GlassesCaptures/Unclassified", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let retainedURL = directory.appendingPathComponent(UUID().uuidString + ".image")
      try data.write(to: retainedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      unmatchedPhotoURLs.append(retainedURL)
      guard let role else {
        recordCaptureEvent("Unexpected \(size.width)x\(size.height) photo retained for recovery, not added as another capture")
        captureFeedback = "Unexpected image size. Photo kept on iPhone; check camera settings."
        return
      }
      if role == .original {
        photoCaptures.received()
        if !photoCaptures.isReceiving {
          captureTimeoutTask?.cancel()
          captureTimeoutTask = nil
        }
      }
      hasReceivedFrame = true
      startupTimeoutTask?.cancel()
      let exposure = PhotoPreview.exposureDate(data, assumingTimeZone: .current)
      deferredPhotos.append((retainedURL, role, receivedAt, exposure, PhotoPreview.exposureUncertainty(data)))
      var didMatch = true
      while didMatch {
        didMatch = false
        for delivery in deferredPhotos {
          guard let captureID = dualCaptures.receive(delivery.role, capturedAt: delivery.receivedAt,
            exposureDate: delivery.exposureDate, exposureUncertainty: delivery.uncertainty),
            let request = pendingPhotoRequests.first(where: { $0.id == captureID }) else { continue }
          let imageData = try Data(contentsOf: delivery.url)
          try await savePhotoDelivery(imageData, role: delivery.role, receivedAt: delivery.receivedAt, request: request)
          deferredPhotos.removeAll { $0.url == delivery.url }
          try? FileManager.default.removeItem(at: delivery.url)
          unmatchedPhotoURLs.removeAll { $0 == delivery.url }
          didMatch = true
          break
        }
      }
      if deferredPhotos.contains(where: { $0.url == retainedURL }) {
        recordCaptureEvent("Photo safely retained while its capture timestamp is being matched; no extra timeline row created")
        captureFeedback = "A photo is saved, but its button press is uncertain. It will not be attached to the wrong card."
      } else if deferredPhotos.isEmpty, captureFeedback?.hasPrefix("A photo is saved, but") == true {
        captureFeedback = nil
      }
    } catch {
      stop()
      errorMessage = "Could not save the photo: \(error.localizedDescription). Free iPhone storage and retry."
    }
  }

  private func savePhotoDelivery(_ data: Data, role: DualPhotoCaptureTracker.Role, receivedAt: Date,
    request: PendingPhotoRequest) async throws {
    if role == .preview {
      let size = try PhotoPreview.dimensions(data)
      try await receiveQuickPreview(data, capturedAt: receivedAt, request: request, width: size.width, height: size.height)
      return
    }
    let exposureDate = PhotoPreview.exposureDate(data)
    let photo = try await Task.detached(priority: .userInitiated) {
      try CapturedGlassesPhoto.save(data, timestamp: exposureDate ?? receivedAt, captureID: request.id)
    }.value
    let latestRequest = pendingPhotoRequests.first { $0.id == request.id } ?? request
    registerSavedPhoto(photo, captureTimeKnown: exposureDate != nil, pairedRequest: latestRequest)
    if autoUploadButtonPhotos && latestRequest.skipOriginalUpload != true {
      enqueuePhoto(photo.fileURL)
      Task { await resumePhotoUploads() }
    }
    photoCaptures.saved()
    capturedPhoto = photo
    currentFrame = photo.preview
    dimensions = "\(photo.width) × \(photo.height) · original photo"
    photoStatus = photoCaptures.isReceiving
      ? "Original saved; awaiting \(outstandingCaptureCount) more originals." : "Original saved. Ready for another photo."
    recordCaptureEvent("Original saved: \(photo.width) × \(photo.height), \(photo.bytes) bytes; card=\(request.id)", spoken: "Photo saved")
  }

  private func schedulePhotoTimeout(_ identifier: UUID) {
    startupTimeoutTask?.cancel()
    startupTimeoutTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(90)) } catch { return }
      guard let self, self.sessionID == identifier else { return }
      self.stop()
      self.recordCaptureEvent("Capture timed out; no completed photo was saved", spoken: "Photo transfer timed out")
      self.report(CameraConnectionIssue(title: "Photo capture timed out",
        message: "No complete original arrived within 90 seconds. Keep the iPhone close to the glasses and retry, or use native recording and Meta AI import.", actions: [.retry, .metaAI]))
    }
  }

  private func triggerFullResolutionPhoto() {
    switch photoCaptures.request(ready: photoReady && photoCapabilityState == .started && camera != nil && sessionState == .started,
      now: ProcessInfo.processInfo.systemUptime) {
    case .requested:
      captureFeedback = nil
      var request = PendingPhotoRequest(id: UUID().uuidString, requestedAt: Date())
      request.dualShot = sessionUsesDualCapture
      request.order = (pendingPhotoRequests.compactMap(\.order).max() ?? 0) + 1
      pendingPhotoRequests.append(request)
      dualCaptures.request(id: request.id, at: request.requestedAt)
      beginFullResolutionPhoto()
    case .unavailable:
      captureFeedback = "Camera not ready. No capture was requested."
      recordCaptureEvent("Camera not ready or session paused; no photo requested", spoken: "Camera not ready. No photo taken")
    case .limitReached:
      captureFeedback = "Still awaiting 20 originals. No additional capture was requested."
      recordCaptureEvent("Outstanding capture limit reached; no delayed shot scheduled", spoken: "Too many pending photos")
    }
  }

  private func beginFullResolutionPhoto() {
    guard let camera else { return }
    if photoCaptures.outstandingCount == 1 {
      photoTransferFraction = 0
      photoTransferBytes = 0
      photoTransferTotal = 0
    }
    photoStatus = "Capture requested now; awaiting \(outstandingCaptureCount) original(s)."
    if sessionUsesDualCapture {
      camera.photo.capturePhoto(resolution: .small, quality: .low)
    }
    camera.photo.capturePhoto(resolution: .full, quality: .high)
    recordCaptureEvent("Immediate \(sessionUsesDualCapture ? "small/low + full/high" : "full/high") capture requests sent; outstanding originals=\(outstandingCaptureCount)", spoken: "Photo requested")
    monitorCaptureDelivery()
  }

  private func reportUnassignedCaptureFailure(_ message: String) {
    captureFeedback = message + " No retake is scheduled. If this repeats, disarm and turn off Quick preview + full photo in settings."
    for index in pendingPhotoRequests.indices where pendingPhotoRequests[index].failure == nil
      && pendingPhotoRequests[index].originalFilename == nil && pendingPhotoRequests[index].previewOnly != true {
      pendingPhotoRequests[index].note = message
    }
    recordCaptureEvent(message + " SDK provides no request ID; waiting for actual deliveries.", spoken: "One shot failed")
  }

  private func receiveQuickPreview(_ data: Data, capturedAt: Date, request: PendingPhotoRequest,
    width: Int, height: Int) async throws {
    let url = try await Task.detached(priority: .userInitiated) {
      try PhotoPreview.saveQuickShot(data, captureID: request.id)
    }.value
    if let index = pendingPhotoRequests.firstIndex(where: { $0.id == request.id }) {
      pendingPhotoRequests[index].previewURL = url
      pendingPhotoRequests[index].previewCapturedAt = PhotoPreview.exposureDate(data)
      if pendingPhotoRequests[index].originalFilename == nil && pendingPhotoRequests[index].skipOriginalUpload != true {
        pendingPhotoRequests[index].note = nil
      }
    }
    let elapsed = Date().timeIntervalSince(request.requestedAt)
    recordCaptureEvent("Quick preview received: \(width)x\(height), \(data.count) bytes; button-to-preview=\(String(format: "%.2fs", elapsed)); card=\(request.id)")
    if autoUploadButtonPhotos { uploadQuickPreview(url, captureID: request.id) }
  }

  private var photoServerBaseURL: URL? {
    guard var components = URLComponents(string: serverURL.trimmingCharacters(in: .whitespacesAndNewlines)),
      ["ws", "wss"].contains(components.scheme?.lowercased() ?? ""),
      components.user == nil, components.password == nil else { return nil }
    components.scheme = components.scheme == "wss" ? "https" : "http"
    components.path = ""
    components.query = nil
    components.fragment = nil
    return components.url.flatMap { CatalogAPI.serverURL(from: $0.absoluteString) }
  }

  private func uploadQuickPreview(_ url: URL, captureID: String) {
    guard let baseURL = photoServerBaseURL else { return }
    let api = CatalogAPI(baseURL: baseURL)
    let card = pendingPhotoRequests.first { $0.id == captureID }
    let original = card.flatMap { PhotoPreviewUploads.original(for: $0, in: photoUploads.entries) }
    let uploadID = original.map { $0.previewCaptureID ?? $0.id } ?? captureID
    startPreviewUpload(.init(captureID: uploadID, source: .preview(url)), api: api)
  }

  private func schedulePhotoPreviews(api: CatalogAPI) {
    guard !photoUploads.isPaused, !Task.isCancelled else { return }
    for plan in PhotoPreviewUploads.plans(cards: pendingPhotoRequests, originals: photoUploads.entries,
      serverURL: api.baseURL.absoluteString, includeUnqueuedPreviews: autoUploadButtonPhotos) {
      startPreviewUpload(plan, api: api)
    }
  }

  private func startPreviewUpload(_ plan: PhotoPreviewUploads.Plan, api: CatalogAPI) {
    let key = PhotoPreviewUploads.Key(captureID: plan.captureID, serverURL: api.baseURL.absoluteString)
    guard !photoUploads.isPaused, !Task.isCancelled, earlyPreviewUploads[key] == nil,
      !PhotoPreviewUploads.isAcknowledged(plan.captureID, serverURL: key.serverURL,
        cards: pendingPhotoRequests, originals: photoUploads.entries) else { return }
    let attempt = UUID()
    let reservation = api.reservePhotoPreview()
    let task = Task { [weak self] in
      defer { reservation.release() }
      guard let self else { return }
      defer { self.earlyPreviewUploads.removeValue(forKey: key) }
      if let index = PhotoPreviewUploads.cardIndex(for: plan.captureID,
        cards: self.pendingPhotoRequests, originals: self.photoUploads.entries) {
        self.pendingPhotoRequests[index].previewUploadedAt = nil
        self.pendingPhotoRequests[index].previewServerURL = key.serverURL
        self.pendingPhotoRequests[index].previewUploadProgress = 0
        self.pendingPhotoRequests[index].previewUploadError = nil
      }
      do {
        try Task.checkCancellation()
        let data: Data
        switch plan.source {
        case .preview(let url):
          data = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: url) }.value
        case .original(let filename):
          let originalURL = try self.originalPhotoURL(filename)
          let cachedPreview = self.photoPreviewURL(filename)
          data = try await Task.detached(priority: .utility) {
            if let cachedPreview { return try Data(contentsOf: cachedPreview) }
            return try CapturedGlassesPhoto.previewData(from: originalURL)
          }.value
        }
        try Task.checkCancellation()
        try await api.uploadPhotoPreview(data, captureID: plan.captureID) { [weak self] progress in
          Task { @MainActor in self?.recordPreviewProgress(key, attempt: attempt, fraction: progress) }
        }
        PhotoPreviewUploads.acknowledge(plan.captureID, serverURL: key.serverURL,
          cards: &self.pendingPhotoRequests, ledger: self.photoUploads)
        self.recordCaptureEvent("Priority preview acknowledged; pair=\(plan.captureID)")
      } catch {
        if let index = PhotoPreviewUploads.cardIndex(for: plan.captureID,
          cards: self.pendingPhotoRequests, originals: self.photoUploads.entries),
          self.pendingPhotoRequests[index].previewServerURL == key.serverURL {
          self.pendingPhotoRequests[index].previewUploadError = error.localizedDescription
          self.pendingPhotoRequests[index].previewUploadProgress = nil
        }
        self.recordCaptureEvent("Preview upload failed; local photo retained: \(error.localizedDescription)")
      }
    }
    earlyPreviewUploads[key] = PreviewUpload(id: attempt, task: task)
  }

  private func recordPreviewProgress(_ key: PhotoPreviewUploads.Key, attempt: UUID, fraction: Double) {
    guard fraction.isFinite, earlyPreviewUploads[key]?.id == attempt,
      let index = PhotoPreviewUploads.cardIndex(for: key.captureID,
        cards: pendingPhotoRequests, originals: photoUploads.entries),
      pendingPhotoRequests[index].previewServerURL == key.serverURL,
      pendingPhotoRequests[index].previewUploadedAt == nil,
      pendingPhotoRequests[index].previewUploadError == nil else { return }
    let progress = min(1, max(0, fraction))
    let previous = pendingPhotoRequests[index].previewUploadProgress ?? 0
    if progress == 1 || progress - previous >= 0.01 { pendingPhotoRequests[index].previewUploadProgress = progress }
  }

  private func failLatestPhotoRequest(_ message: String) {
    if let index = pendingPhotoRequests.lastIndex(where: { $0.failure == nil && $0.originalFilename == nil }) {
      pendingPhotoRequests[index].failure = message
    }
  }

  private func monitorCaptureDelivery() {
    guard captureTimeoutTask == nil else { return }
    let identifier = sessionID
    captureTimeoutTask = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
        guard let self, self.sessionID == identifier else { return }
        let expired = self.photoCaptures.expire(now: ProcessInfo.processInfo.systemUptime)
        if expired > 0 {
          self.captureFeedback = "No photo-transfer activity for 180 seconds. Late originals will still be saved; no automatic retake is scheduled."
          let expiredIDs = self.pendingPhotoRequests.filter { $0.failure == nil && $0.originalFilename == nil }.prefix(expired).map(\.id)
          for index in self.pendingPhotoRequests.indices where expiredIDs.contains(self.pendingPhotoRequests[index].id) {
            self.pendingPhotoRequests[index].failure = "Transfer stalled. Keep the glasses close and check the connection."
          }
          self.recordCaptureEvent("\(expired) capture delivery timeout(s); no recapture", spoken: "Photo delivery timed out")
        }
        if !self.photoCaptures.isReceiving {
          self.captureTimeoutTask = nil
          return
        }
      }
    }
  }

  private func announceButtonReady() {
    guard photoReady, inputs?.state == .active, !announcedButtonReady else { return }
    announcedButtonReady = true
    photoStatus = "Ready. Press the physical camera button to take a photo."
    recordCaptureEvent("Photo and physical-button controls ready; no display capability",
      spoken: "Photo camera ready. Press the camera button")
  }

  private func attachButtonInputs(_ newSession: DeviceSession) {
    let identifier = sessionID
    do {
      guard let newInputs = try newSession.addInputs(configuration:
        InputsConfiguration(sources: [.captureButton], consumeBack: false)) else {
        buttonInputStatus = "Camera button unavailable. Disarm and reconnect your glasses."
        return
      }
      inputs = newInputs
      buttonInputStatus = "Inputs: \(newInputs.state.description)"
      newInputs.statePublisher.listen { [weak self] state in
        Task { @MainActor in
          guard let self, self.sessionID == identifier else { return }
          self.buttonInputStatus = "Inputs: \(state.description)"
          self.recordCaptureEvent("Button input capability: \(state.description)")
          self.announceButtonReady()
          NSLog("[GlassesVision] button inputs=%@", state.description)
        }
      }.store(in: tokens)
      newInputs.errorPublisher.listen { [weak self] error in
        Task { @MainActor in
          guard let self, self.sessionID == identifier else { return }
          self.buttonInputStatus = "\(error.localizedDescription) Check Inputs access in Wearables Developer Center, then disarm and reconnect."
          self.recordCaptureEvent("Button capability failed: \(error.localizedDescription)", spoken: "Glasses button unavailable")
          NSLog("[GlassesVision] button input error: %@", String(describing: error))
        }
      }.store(in: tokens)
      inputTask = Task { [weak self] in
        for await event in newInputs.events {
          guard let self, !Task.isCancelled, self.sessionID == identifier else { return }
          NSLog("[GlassesVision] glasses input: %@", String(describing: event))
          self.lastInputDescription = String(describing: event)
          self.recordCaptureEvent("Glasses event: \(event)")
          switch event {
          case .capture(.shortPress, source: .captureButton, timestampMs: _),
            .capture(.doublePress, source: .captureButton, timestampMs: _):
            guard self.lastCaptureEvent != event else { continue }
            self.lastCaptureEvent = event
            self.buttonInputStatus = "Physical camera-button press received"
            self.triggerFullResolutionPhoto()
          default: break
          }
        }
      }
    } catch {
      buttonInputStatus = "Camera button unavailable: \(error.localizedDescription). Disarm and reconnect."
    }
  }

  private func enqueuePhoto(_ url: URL) {
    photoUploads.enqueue(url.lastPathComponent)
  }

  private func registerSavedPhoto(_ photo: CapturedGlassesPhoto, captureTimeKnown: Bool = true,
    pairedRequest: PendingPhotoRequest? = nil) {
    photoUploads.register(PhotoUploadEntry(id: photo.fileURL.lastPathComponent, width: photo.width,
      height: photo.height, byteCount: photo.bytes, savedAt: Date(),
      capturedAt: captureTimeKnown ? photo.timestamp : nil, phase: .saved,
      previewUploadedAt: pairedRequest?.previewUploadedAt,
      previewCaptureID: pairedRequest?.id, previewServerURL: pairedRequest?.previewServerURL))
    if let pairedRequest, let index = pendingPhotoRequests.firstIndex(where: { $0.id == pairedRequest.id }) {
      pendingPhotoRequests[index].originalFilename = photo.fileURL.lastPathComponent
      pendingPhotoRequests[index].failure = nil
      pendingPhotoRequests[index].note = nil
    }
    reconcileCaptureCards()
  }

  private func reconcileCaptureCards() {
    pendingPhotoRequests = PhotoCaptureCards.reconcile(pendingPhotoRequests, originals: photoUploads.entries)
  }

  func sendCapturedPhoto() async {
    guard let photo = capturedPhoto else { return }
    enqueuePhoto(photo.fileURL)
    await resumePhotoUploads()
  }

  func resumePhotoUploads() async {
    guard !photoUploads.isPaused, !Task.isCancelled else { return }
    guard let baseURL = photoServerBaseURL else {
      photoUploadStatus = "Set a valid server address before sending the photo."
      return
    }
    let api = CatalogAPI(baseURL: baseURL)
    schedulePhotoPreviews(api: api)
    guard !isUploadingPhoto, photoUploads.next != nil else { return }
    isUploadingPhoto = true
    defer { isUploadingPhoto = false }
    while !photoUploads.isPaused, !Task.isCancelled, let next = photoUploads.next {
      do {
        let originalURL = try originalPhotoURL(next.id)
        let captureID = next.previewCaptureID ?? next.id
        let previewKey = PhotoPreviewUploads.Key(captureID: captureID, serverURL: baseURL.absoluteString)
        if let previewUpload = earlyPreviewUploads[previewKey] { await previewUpload.task.value }
        try Task.checkCancellation()
        guard let current = photoUploads.entries.first(where: { $0.id == next.id }),
          PhotoPreviewUploads.canStartOriginal(current, uploadsPaused: photoUploads.isPaused) else { continue }
        if current.phase == .failed, PhotoPreviewUploads.isAcknowledged(captureID,
          serverURL: baseURL.absoluteString, cards: pendingPhotoRequests, originals: photoUploads.entries) {
          let sourceID = try? await api.uploadedPhotoSourceID(captureID)
          try Task.checkCancellation()
          guard PhotoPreviewUploads.canStartOriginal(photoUploads.entries.first { $0.id == next.id },
            uploadsPaused: photoUploads.isPaused) else { continue }
          if let sourceID {
            photoUploads.markServerReceived(next.id, sourceID: sourceID, serverBaseURL: baseURL.absoluteString)
            continue
          }
        }
        let jpeg = try await Task.detached(priority: .utility) {
          try CapturedGlassesPhoto.originalJPEG(from: originalURL)
        }.value
        try Task.checkCancellation()
        guard PhotoPreviewUploads.canStartOriginal(photoUploads.entries.first { $0.id == next.id },
          uploadsPaused: photoUploads.isPaused) else { continue }
        photoUploadStatus = "Uploading original…"
        photoUploads.mark(next.id, phase: .uploading)
        let sourceID = try await api.uploadOriginalPhoto(jpeg, captureID: captureID, capturedAt: next.capturedAt,
          onPauseChanged: { [weak self] _ in
            Task { @MainActor in
              self?.photoUploads.setPausedForPreviews(next.id, paused: api.isPhotoUploadPaused)
            }
          }) { [weak self] progress in
          Task { @MainActor in self?.photoUploads.recordUploadProgress(next.id, fraction: progress) }
        }
        photoUploads.markServerReceived(next.id, sourceID: sourceID, serverBaseURL: baseURL.absoluteString)
        recordCaptureEvent("Server acknowledged photo: \(next.id)")
        photoUploadStatus = "Finding items…"
      } catch {
        if photoUploads.entries.first(where: { $0.id == next.id })?.phase == .saved { continue }
        photoUploads.mark(next.id, phase: .failed, error: error.localizedDescription)
        recordCaptureEvent("Upload failed; original retained: \(error.localizedDescription)")
        photoUploadStatus = "Upload paused: \(error.localizedDescription) \(photoUploads.pendingCount) originals remain queued on this iPhone. Check connectivity and tap Retry queued uploads."
        return
      }
    }
  }

  func originalPhotoURL(_ filename: String) throws -> URL {
    guard filename == (filename as NSString).lastPathComponent else { throw CaptureQualityError.invalidImage }
    return try FileManager.default.url(for: .applicationSupportDirectory,
      in: .userDomainMask, appropriateFor: nil, create: false)
      .appendingPathComponent("GlassesCaptures", isDirectory: true).appendingPathComponent(filename)
  }

  func photoPreviewURL(_ filename: String) -> URL? {
    guard let original = try? originalPhotoURL(filename) else { return nil }
    let preview = original.deletingLastPathComponent().appendingPathComponent("Previews", isDirectory: true)
      .appendingPathComponent(original.deletingPathExtension().lastPathComponent + ".jpg")
    return FileManager.default.fileExists(atPath: preview.path) ? preview : nil
  }

  func importPhotoData(_ data: Data) async throws {
    let photo = try await Task.detached(priority: .userInitiated) {
      try CapturedGlassesPhoto.save(data, timestamp: Date())
    }.value
    registerSavedPhoto(photo, captureTimeKnown: false)
    capturedPhoto = photo
    enqueuePhoto(photo.fileURL)
    recordCaptureEvent("Imported selected photo: \(photo.width) × \(photo.height)")
  }

  func recordCaptureEvent(_ message: String, spoken: String? = nil) {
    let event = "\(Date().formatted(date: .omitted, time: .standard)) · \(message)"
    captureEvents.insert(event, at: 0)
    if captureEvents.count > 60 { captureEvents.removeLast(captureEvents.count - 60) }
    if let data = try? JSONEncoder().encode(captureEvents) {
      UserDefaults.standard.set(data, forKey: "capture.recentEvents")
    }
    NSLog("[GlassesVision] %@", message)
    if spokenFeedback, let spoken {
      speaker.stopSpeaking(at: .immediate)
      speaker.speak(AVSpeechUtterance(string: spoken))
      UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
  }

  func armForDiagnosticIfRequested() async {
    guard ProcessInfo.processInfo.arguments.contains("--arm-glasses-button") else { return }
    for _ in 0..<60 {
      if hasSession { return }
      if registration == .registered, hasDevice, deviceState?.donState == .donned,
        bluetoothState == .poweredOn {
        await start()
        return
      }
      do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
    }
    recordCaptureEvent("Diagnostic auto-arm timed out waiting for worn, connected glasses")
  }

  private func report(_ issue: CameraConnectionIssue) {
    connectionIssue = issue
    errorMessage = issue.message
  }

  func refreshConnection() {
    stop()
    connectionIssue = nil
    hasDevice = false
    selector = AutoDeviceSelector(wearables: wearables)
    observeSelectedDevice()
  }

  func reconnectInMetaAI() async {
    stop()
    do {
      try await wearables.startUnregistration()
      await register()
    } catch {
      errorMessage = "Could not reset the app connection. Open Meta AI to finish or cancel its pending connection, then try again. \(error.localizedDescription)"
    }
  }

  func recover(_ action: CameraRecoveryAction) async {
    errorMessage = nil
    switch action {
    case .retry:
      stop()
      await start()
    case .refresh: refreshConnection()
    case .register: await register()
    case .metaAI:
      if let url = URL(string: "fb-viewapp://"), UIApplication.shared.canOpenURL(url) {
        await UIApplication.shared.open(url)
      } else {
        errorMessage = "Open Meta AI from your iPhone’s Home Screen, sign in, and check the glasses connection."
      }
    case .settings:
      if let url = URL(string: UIApplication.openSettingsURLString) { await UIApplication.shared.open(url) }
    case .firmware: await openFirmwareUpdate()
    case .glassesApp: await openGlassesAppUpdate()
    }
  }

  func measureThirtySeconds() {
    guard streamState == .streaming else { return }
    streamMeter.reset()
    statistics = StreamStatistics()
    benchmark = nil
    measurementDeadline = ProcessInfo.processInfo.systemUptime + 30
    measurementSecondsRemaining = 30
    NSLog("[GlassesVision] 30-second decoded-frame measurement started")
  }

  private func startStatisticsUpdates() {
    statisticsTask?.cancel()
    let identifier = sessionID
    statisticsTask = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(1)) }
        catch { return }
        guard let self, self.sessionID == identifier else { return }
        let snapshot = self.streamMeter.snapshot()
        self.statistics = snapshot
        if let deadline = self.measurementDeadline {
          self.measurementSecondsRemaining = max(0, Int(ceil(deadline - ProcessInfo.processInfo.systemUptime)))
          if self.measurementSecondsRemaining == 0 {
            self.benchmark = snapshot
            self.measurementDeadline = nil
            NSLog("[GlassesVision] measurement complete: %.2fs, %d frames, %.2f MB, average %.2f fps, %.2f Mbps decoded",
              snapshot.elapsed, snapshot.frames, snapshot.megabytes,
              snapshot.averageFramesPerSecond, snapshot.averageMegabitsPerSecond)
          }
        }
        if snapshot.frames > 0 {
          NSLog("[GlassesVision] received %.2f fps, %.2f Mbps decoded; total %d frames / %.2f MB; %dx%d",
            snapshot.framesPerSecond, snapshot.megabitsPerSecond, snapshot.frames,
            snapshot.megabytes, snapshot.width, snapshot.height)
        }
      }
    }
  }

  func connectServer() {
    guard let url = URL(string: serverURL.trimmingCharacters(in: .whitespacesAndNewlines)),
      ["ws", "wss"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
      url.user == nil, url.password == nil
    else {
      errorMessage = "Enter a WebSocket address, such as wss://your-server.example/frames."
      return
    }
    UserDefaults.standard.set(url.absoluteString, forKey: "videoServerURL")
    serverActive = true
    forwardedFrames = 0
    let identifier = UUID()
    relayID = identifier
    relay.connect(to: url) { [weak self] status, count, active in
      Task { @MainActor in
        guard let self, self.relayID == identifier else { return }
        self.serverStatus = status
        self.forwardedFrames = count
        self.serverActive = active
        if !active { self.relayID = UUID() }
      }
    }
  }

  func useCatalogServer() {
    let base = UserDefaults.standard.string(forKey: "catalog.serviceBaseURL") ?? CatalogAPI.defaultServer
    guard var components = URLComponents(string: base), components.host != nil else { return }
    components.scheme = components.scheme == "https" ? "wss" : "ws"
    components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    components.path = "/" + (components.path.isEmpty ? "frames" : components.path + "/frames")
    components.query = nil
    components.fragment = nil
    serverURL = components.string ?? serverURL
  }

  func disconnectServer() {
    relayID = UUID()
    relay.disconnect()
    serverActive = false
    serverStatus = "Not connected"
  }

  func backgrounded() {
    if hasSession { stop() }
  }

  func openFirmwareUpdate() async {
    do {
      try await wearables.openFirmwareUpdate()
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  func openGlassesAppUpdate() async {
    do {
      try await wearables.openDATGlassesAppUpdate()
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}
