import Foundation

struct DualPhotoCaptureTracker {
  enum Role: String { case preview, original }

  struct Timing {
    var maximumRequestToExposureDelay: TimeInterval = 3
    var maximumPairExposureGap: TimeInterval = 2
    var exposureUncertainty: TimeInterval = 0.25
  }

  struct Exposure {
    let date: Date
    let uncertainty: TimeInterval
  }

  struct Request {
    let id: String
    let requestedAt: Date
    var previewReceived = false
    var originalReceived = false
    var previewExposure: Exposure?
    var originalExposure: Exposure?

    func received(_ role: Role) -> Bool {
      role == .preview ? previewReceived : originalReceived
    }

    func exposure(_ role: Role) -> Exposure? {
      role == .preview ? previewExposure : originalExposure
    }
  }

  private(set) var requests: [Request] = []
  private var undatedUnassignedRoles: Set<Role> = []
  private let receivesDeduplicatedImageData: Bool
  private let timing: Timing

  init(receivesDeduplicatedImageData: Bool = false, timing: Timing = Timing()) {
    precondition(timing.maximumRequestToExposureDelay.isFinite && timing.maximumRequestToExposureDelay >= 0)
    precondition(timing.maximumPairExposureGap.isFinite && timing.maximumPairExposureGap >= 0)
    precondition(timing.exposureUncertainty.isFinite && timing.exposureUncertainty >= 0)
    self.receivesDeduplicatedImageData = receivesDeduplicatedImageData
    self.timing = timing
  }

  static func role(width: Int, height: Int) -> Role? {
    guard width > 0, height > 0 else { return nil }
    switch (min(width, height), max(width, height)) {
    case (480, 640), (480, 854): return .preview
    case (3024, 4032): return .original
    default: return nil
    }
  }

  mutating func request(id: String, at date: Date) {
    guard date.timeIntervalSince1970.isFinite,
      !requests.contains(where: { $0.id == id }) else { return }
    requests.append(Request(id: id, requestedAt: date))
  }

  func candidateRequestIDs(for role: Role, exposureDate: Date,
    exposureUncertainty: TimeInterval? = nil) -> [String] {
    guard let exposure = validatedExposure(exposureDate, uncertainty: exposureUncertainty) else { return [] }
    return exposureCandidates(for: role, exposure: exposure).map { requests[$0].id }
  }

  mutating func receive(_ role: Role, capturedAt _: Date, exposureDate: Date? = nil,
    exposureUncertainty: TimeInterval? = nil) -> String? {
    if let exposureDate {
      guard let exposure = validatedExposure(exposureDate, uncertainty: exposureUncertainty) else { return nil }
      let candidates = exposureCandidates(for: role, exposure: exposure)
      guard candidates.count == 1, let index = candidates.first,
        !requests[index].received(role) else { return nil }
      return assign(role, to: index, exposure: exposure)
    }

    guard !undatedUnassignedRoles.contains(role) else { return nil }
    let candidates = requests.indices.filter { !requests[$0].received(role) }
    let couldBeDuplicate = !receivesDeduplicatedImageData && requests.contains { request in
      request.received(role)
    }
    guard candidates.count == 1, let index = candidates.first, !couldBeDuplicate else {
      undatedUnassignedRoles.insert(role)
      return nil
    }
    return assign(role, to: index, exposure: nil)
  }

  private func validatedExposure(_ date: Date, uncertainty: TimeInterval?) -> Exposure? {
    let uncertainty = uncertainty ?? timing.exposureUncertainty
    guard date.timeIntervalSince1970.isFinite, uncertainty.isFinite, uncertainty >= 0 else { return nil }
    return Exposure(date: date, uncertainty: uncertainty)
  }

  private func exposureCandidates(for role: Role, exposure: Exposure) -> [Int] {
    requests.indices.filter { index in
      let request = requests[index]
      if let previous = request.exposure(role) {
        return abs(exposure.date.timeIntervalSince(previous.date)) <= exposure.uncertainty + previous.uncertainty
      }
      let delay = exposure.date.timeIntervalSince(request.requestedAt)
      guard delay >= -exposure.uncertainty,
        delay <= timing.maximumRequestToExposureDelay + exposure.uncertainty else { return false }
      let otherRole: Role = role == .preview ? .original : .preview
      if let companion = request.exposure(otherRole) {
        return abs(exposure.date.timeIntervalSince(companion.date))
          <= timing.maximumPairExposureGap + exposure.uncertainty + companion.uncertainty
      }
      return true
    }
  }

  private mutating func assign(_ role: Role, to index: Int, exposure: Exposure?) -> String {
    if role == .preview {
      requests[index].previewReceived = true
      requests[index].previewExposure = exposure
    } else {
      requests[index].originalReceived = true
      requests[index].originalExposure = exposure
    }
    return requests[index].id
  }
}
