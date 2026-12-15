import CoreBluetooth
import MWDATCamera
import MWDATCore

enum CameraRecoveryAction: String, Identifiable {
  case retry, refresh, register, metaAI, settings, firmware, glassesApp

  var id: String { rawValue }

  var label: String {
    switch self {
    case .retry: "Try camera again"
    case .refresh: "Refresh connection"
    case .register: "Connect in Meta AI"
    case .metaAI: "Open Meta AI"
    case .settings: "Open iPhone settings"
    case .firmware: "Update glasses"
    case .glassesApp: "Update app on glasses"
    }
  }
}

struct CameraConnectionIssue {
  let title: String
  let message: String
  let actions: [CameraRecoveryAction]
  var detail: String?

  static let noDevice = CameraConnectionIssue(
    title: "Waiting for your glasses",
    message: "Put on the glasses, open both arms, and make sure Meta AI shows them as connected. If they still do not appear, check Developer Mode in Meta AI → App settings → App info, then refresh here.",
    actions: [.refresh, .metaAI])

  static let registration = CameraConnectionIssue(
    title: "Connect this app first",
    message: "Register Glasses Vision in Meta AI and approve the connection. Developer Mode must be enabled for your glasses. If Meta AI requests account verification, complete it in Wearables Developer Center.",
    actions: [.register, .metaAI])

  static let timedOut = CameraConnectionIssue(
    title: "No video arrived",
    message: "The connection did not deliver camera frames within 30 seconds. Keep the glasses on and nearby, check their connection in Meta AI, then try again. Stop another app or call if it is using the glasses camera.",
    actions: [.retry, .metaAI])

  static func session(_ error: DeviceSessionError) -> CameraConnectionIssue {
    var issue: CameraConnectionIssue
    switch error {
    case .notRegistered:
      issue = .registration
    case .noEligibleDevice:
      issue = .noDevice
    case .datAppOnTheGlassesUpdateRequired, .dwaUnavailable:
      issue = CameraConnectionIssue(title: "Update the glasses app",
        message: "The developer app on your glasses is missing or needs an update. Open its update screen in Meta AI and finish installation while the glasses stay connected.",
        actions: [.glassesApp, .metaAI])
    case .thermalCritical, .thermalEmergency:
      issue = CameraConnectionIssue(title: "Glasses need to cool down",
        message: "The glasses stopped this session because they are too hot. Let them cool, then try again.", actions: [.retry])
    case .batteryCritical, .peakPowerShutdown:
      issue = CameraConnectionIssue(title: "Charge your glasses",
        message: "The glasses cannot sustain a camera session at their current power level. Charge them before trying again.", actions: [.retry, .metaAI])
    case .insufficientSDKVersion:
      issue = CameraConnectionIssue(title: "This iPhone app needs an update",
        message: "The glasses require a newer Meta toolkit. Install an updated Glasses Vision build, then reconnect.", actions: [.metaAI])
    case .dwaOutOfStuRange:
      issue = CameraConnectionIssue(title: "A glasses update is available",
        message: "The developer app version differs from the recommended version. You can keep using the current session, or check for updates in Meta AI.", actions: [.glassesApp])
    case .sessionAlreadyExists, .capabilityAlreadyActive:
      issue = CameraConnectionIssue(title: "Another session may be active",
        message: "Stop another app or call using the glasses, then retry. If this app is stuck connecting, refresh its connection first.", actions: [.retry, .metaAI])
    default:
      issue = CameraConnectionIssue(title: "Camera connection interrupted",
        message: "Check that Meta AI still shows the glasses as connected, keep them on, and try the camera again. If it repeats, refresh the connection or check the glasses app update.",
        actions: [.retry, .metaAI])
    }
    issue.detail = "\(error): \(error.localizedDescription)"
    return issue
  }

  static func stream(_ error: StreamError) -> CameraConnectionIssue {
    var issue: CameraConnectionIssue
    switch error {
    case .permissionDenied:
      issue = CameraConnectionIssue(title: "Camera access is not allowed",
        message: "Allow Glasses Vision to use the glasses camera in Meta AI, then try again.", actions: [.retry, .metaAI])
    case .hingesClosed:
      issue = CameraConnectionIssue(title: "Open the glasses arms",
        message: "Open both arms and put the glasses on, then try the camera again.", actions: [.retry])
    case .thermalHot:
      issue = CameraConnectionIssue(title: "Glasses need to cool down",
        message: "Camera streaming stopped because the glasses are too hot. Let them cool before trying again.", actions: [.retry])
    case .batteryLow, .peakPowerLimit:
      issue = CameraConnectionIssue(title: "Glasses power is too low",
        message: "Charge the glasses before restarting the camera.", actions: [.retry, .metaAI])
    case .timeout:
      issue = .timedOut
    case .deviceNotFound, .deviceNotConnected:
      issue = .noDevice
    default:
      issue = CameraConnectionIssue(title: "Video stream stopped",
        message: "The glasses could not continue the video stream. Keep them nearby and on your face, check Meta AI, then try again.", actions: [.retry, .metaAI])
    }
    issue.detail = "\(error): \(error.localizedDescription)"
    return issue
  }
}

final class GlassesBluetoothMonitor: NSObject, CBCentralManagerDelegate {
  private var manager: CBCentralManager?
  var onChange: ((CBManagerState) -> Void)?

  func start() {
    manager = CBCentralManager(delegate: self, queue: .main,
      options: [CBCentralManagerOptionShowPowerAlertKey: false])
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    onChange?(central.state)
  }
}
