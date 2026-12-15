struct PhotoCaptureTracker {
  enum RequestResult: Equatable {
    case requested
    case unavailable
    case limitReached
  }

  private var requestedAt: [Double] = []
  private var lastTransferActivity: Double?
  private(set) var requestedCount = 0
  private(set) var savedCount = 0
  private(set) var rejectedCount = 0
  private(set) var expiredCount = 0
  let limit = 20

  var outstandingCount: Int { requestedAt.count }
  var isReceiving: Bool { !requestedAt.isEmpty }

  mutating func request(ready: Bool, now: Double) -> RequestResult {
    guard ready else { return .unavailable }
    guard outstandingCount < limit else { return .limitReached }
    if requestedAt.isEmpty { lastTransferActivity = nil }
    requestedAt.append(now)
    requestedCount += 1
    return .requested
  }

  mutating func received() {
    if !requestedAt.isEmpty { requestedAt.removeFirst() }
  }

  mutating func saved() {
    savedCount += 1
  }

  mutating func recordTransferActivity(now: Double) {
    lastTransferActivity = now
  }

  mutating func rejected() {
    guard !requestedAt.isEmpty else { return }
    requestedAt.removeLast()
    rejectedCount += 1
  }

  mutating func expire(now: Double, timeout: Double = 180) -> Int {
    if let lastTransferActivity, now - lastTransferActivity < timeout { return 0 }
    let previous = outstandingCount
    requestedAt.removeAll { now - $0 >= timeout }
    let expired = previous - outstandingCount
    expiredCount += expired
    return expired
  }

  mutating func stopReceiving() {
    requestedAt.removeAll()
    lastTransferActivity = nil
  }
}
