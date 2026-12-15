#if DUAL_PHOTO_TESTS
import CryptoKit
import Foundation

@main
struct DualPhotoCaptureTrackerTests {
  static func main() {
    isolatedPairIgnoresReceiptTimes()
    overlappingRequestsRemainUnassigned()
    duplicateDeliveriesDoNotConsumeOtherRoles()
    lateDuplicatesCannotAttachToLaterRequests()
    missingShotAfterUnassignedErrorRemainsCandidate()
    timeoutDoesNotRemoveOldCandidates()
    requestHistoryIsNotTruncated()
    duplicateRequestIDsAreIdempotent()
    unsolicitedCallbacksRemainIsolatedByRole()
    unknownSizesDoNotConsumeRequests()
    sizeClassesAreConservativeAndOrientationIndependent()
    deduplicatedSequentialPairsCanMatch()
    exactDigestsIsolateLateDuplicatesAcrossPresses()
    deduplicatedOverlapRemainsUnassigned()
    deduplicationDoesNotResolveMissingOrTimedOutShots()
    deduplicatedUnsolicitedPhotosRemainUnassigned()
    allDeliveryPermutationsKeepStableIDs()
    droppedImagesDoNotShiftLaterRequests()
    busyRequestsRemainCandidates()
    lateExposureMatchesOriginalRequest()
    rapidOverlappingExposuresRemainUnassigned()
    timestampPrecisionPreventsFalseUniqueness()
    companionGapResolvesBufferedExposure()
    companionGapRejectsInconsistentPair()
    ambiguousBurstDoesNotPoisonFutureCapture()
    undatedAmbiguityDoesNotPoisonEXIF()
    completedExposureTombstonesBlockDuplicates()
    completedUndatedRequestsRemainTombstones()
    invalidExposureNeverFallsBack()
    outOfWindowExposureNeverFallsBack()
    candidateQueriesDoNotMutateState()
    requestRegistrationOrderDoesNotDetermineMatch()
    idempotentRequestRetainsExposure()
    sameSecondOppositeRolesShareCard()
    wholeSecondTimestampUncertaintyIsConservative()
    hardwareExposureLatenciesMatchSeparatePresses()
    print("36 dual-photo fixtures passed, including 720 delivery permutations and 720 dropped-image permutations.")
  }

  static func isolatedPairIgnoresReceiptTimes() {
    for firstRole in [DualPhotoCaptureTracker.Role.preview, .original] {
      let secondRole: DualPhotoCaptureTracker.Role = firstRole == .preview ? .original : .preview
      var tracker = DualPhotoCaptureTracker()
      tracker.request(id: "one", at: Date(timeIntervalSince1970: 1000))
      precondition(tracker.receive(firstRole, capturedAt: .distantFuture) == "one")
      precondition(tracker.receive(secondRole, capturedAt: .distantPast) == "one")
      precondition(tracker.requests[0].previewReceived && tracker.requests[0].originalReceived)
    }
  }

  static func overlappingRequestsRemainUnassigned() {
    let start = Date(timeIntervalSince1970: 1000)
    var tracker = DualPhotoCaptureTracker()
    tracker.request(id: "one", at: start)
    tracker.request(id: "two", at: start.addingTimeInterval(2))
    for receipt in [start.addingTimeInterval(0.1), start.addingTimeInterval(2.1), .distantFuture] {
      precondition(tracker.receive(.preview, capturedAt: receipt) == nil)
      precondition(tracker.receive(.original, capturedAt: receipt) == nil)
    }
    precondition(tracker.requests.allSatisfy { !$0.previewReceived && !$0.originalReceived })
  }

  static func duplicateDeliveriesDoNotConsumeOtherRoles() {
    var tracker = DualPhotoCaptureTracker()
    tracker.request(id: "one", at: .distantPast)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture) == "one")
    precondition(tracker.receive(.preview, capturedAt: .distantFuture) == nil)
    precondition(tracker.receive(.original, capturedAt: .distantFuture) == "one")
    precondition(tracker.receive(.original, capturedAt: .distantPast) == nil)
  }

  static func lateDuplicatesCannotAttachToLaterRequests() {
    var tracker = DualPhotoCaptureTracker()
    tracker.request(id: "one", at: .distantPast)
    precondition(tracker.receive(.preview, capturedAt: .distantPast) == "one")
    precondition(tracker.receive(.original, capturedAt: .distantPast) == "one")
    tracker.request(id: "two", at: .distantFuture)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture) == nil)
    precondition(tracker.receive(.original, capturedAt: .distantFuture) == nil)
    precondition(!tracker.requests[1].previewReceived && !tracker.requests[1].originalReceived)
  }

  static func missingShotAfterUnassignedErrorRemainsCandidate() {
    var tracker = DualPhotoCaptureTracker()
    tracker.request(id: "possibly-rejected", at: .distantPast)
    precondition(tracker.receive(.preview, capturedAt: .distantPast) == "possibly-rejected")
    tracker.request(id: "later", at: .distantFuture)
    precondition(tracker.receive(.original, capturedAt: .distantFuture) == nil)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture) == nil)
    precondition(tracker.requests.count == 2)
    precondition(tracker.requests.allSatisfy { !$0.originalReceived })
    precondition(!tracker.requests[1].previewReceived)
  }

  static func timeoutDoesNotRemoveOldCandidates() {
    var tracker = DualPhotoCaptureTracker()
    tracker.request(id: "locally-timed-out", at: .distantPast)
    tracker.request(id: "new", at: .distantFuture)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture) == nil)
    precondition(tracker.receive(.original, capturedAt: .distantFuture) == nil)
    precondition(tracker.requests.count == 2)
    precondition(tracker.requests.allSatisfy { !$0.previewReceived && !$0.originalReceived })
  }

  static func requestHistoryIsNotTruncated() {
    var tracker = DualPhotoCaptureTracker()
    for index in 0..<150 {
      tracker.request(id: "press-\(index)", at: Date(timeIntervalSince1970: Double(index)))
    }
    precondition(tracker.requests.count == 150)
    precondition(tracker.requests.first?.id == "press-0")
    precondition(tracker.receive(.original, capturedAt: .distantFuture) == nil)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture) == nil)
  }

  static func duplicateRequestIDsAreIdempotent() {
    var tracker = DualPhotoCaptureTracker()
    tracker.request(id: "one", at: .distantPast)
    tracker.request(id: "one", at: .distantFuture)
    precondition(tracker.requests.count == 1)
    precondition(tracker.requests[0].requestedAt == .distantPast)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture) == "one")
    tracker.request(id: "one", at: .distantFuture)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture) == nil)
    precondition(tracker.receive(.original, capturedAt: .distantFuture) == "one")
  }

  static func unsolicitedCallbacksRemainIsolatedByRole() {
    var tracker = DualPhotoCaptureTracker()
    precondition(tracker.receive(.preview, capturedAt: .distantPast) == nil)
    tracker.request(id: "one", at: .distantFuture)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture) == nil)
    precondition(tracker.receive(.original, capturedAt: .distantFuture) == "one")
  }

  static func unknownSizesDoNotConsumeRequests() {
    var tracker = DualPhotoCaptureTracker()
    tracker.request(id: "one", at: .distantPast)
    let role = DualPhotoCaptureTracker.role(width: 720, height: 1280)
    let requestID = role.flatMap { tracker.receive($0, capturedAt: .distantFuture) }
    precondition(requestID == nil)
    precondition(!tracker.requests[0].previewReceived && !tracker.requests[0].originalReceived)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture) == "one")
    precondition(tracker.receive(.original, capturedAt: .distantFuture) == "one")
  }

  static func sizeClassesAreConservativeAndOrientationIndependent() {
    for (width, height) in [(640, 480), (854, 480)] {
      precondition(DualPhotoCaptureTracker.role(width: width, height: height) == .preview)
      precondition(DualPhotoCaptureTracker.role(width: height, height: width) == .preview)
    }
    precondition(DualPhotoCaptureTracker.role(width: 3024, height: 4032) == .original)
    precondition(DualPhotoCaptureTracker.role(width: 4032, height: 3024) == .original)
    for (width, height) in [(0, 4032), (-480, 640), (480, 480), (480, 1920),
      (360, 640), (504, 896), (720, 1280), (1080, 1920), (1536, 2048),
      (2200, 2800), (3000, 4000), (4032, 6048)] {
      precondition(DualPhotoCaptureTracker.role(width: width, height: height) == nil)
      precondition(DualPhotoCaptureTracker.role(width: height, height: width) == nil)
    }
  }

  struct DeduplicatedCallbacks {
    var tracker = DualPhotoCaptureTracker(receivesDeduplicatedImageData: true)
    private var imageDigests: Set<Data> = []

    mutating func receive(_ role: DualPhotoCaptureTracker.Role, imageData: Data,
      receivedAt: Date = .distantFuture) -> String? {
      let digest = Data(SHA256.hash(data: imageData))
      guard imageDigests.insert(digest).inserted else { return nil }
      return tracker.receive(role, capturedAt: receivedAt)
    }
  }

  static func deduplicatedSequentialPairsCanMatch() {
    var callbacks = DeduplicatedCallbacks()
    for index in 0..<10 {
      let identifier = "press-\(index)"
      callbacks.tracker.request(id: identifier, at: .distantPast)
      precondition(callbacks.receive(.original, imageData: Data("original-\(index)".utf8)) == identifier)
      precondition(callbacks.receive(.preview, imageData: Data("preview-\(index)".utf8)) == identifier)
    }
    precondition(callbacks.tracker.requests.allSatisfy { $0.previewReceived && $0.originalReceived })
  }

  static func exactDigestsIsolateLateDuplicatesAcrossPresses() {
    var callbacks = DeduplicatedCallbacks()
    let firstPreview = Data([1, 2])
    let firstOriginal = Data([3, 4])
    let secondPreview = Data([5, 6])
    let secondOriginal = Data([7, 8])
    callbacks.tracker.request(id: "one", at: .distantPast)
    precondition(callbacks.receive(.preview, imageData: firstPreview, receivedAt: .distantPast) == "one")
    precondition(callbacks.receive(.original, imageData: firstOriginal, receivedAt: .distantPast) == "one")
    callbacks.tracker.request(id: "two", at: .distantFuture)
    precondition(callbacks.receive(.preview, imageData: firstPreview) == nil)
    precondition(callbacks.receive(.original, imageData: firstOriginal) == nil)
    precondition(!callbacks.tracker.requests[1].previewReceived)
    precondition(!callbacks.tracker.requests[1].originalReceived)
    precondition(callbacks.receive(.preview, imageData: secondPreview) == "two")
    precondition(callbacks.receive(.original, imageData: secondOriginal) == "two")
  }

  static func deduplicatedOverlapRemainsUnassigned() {
    var callbacks = DeduplicatedCallbacks()
    callbacks.tracker.request(id: "one", at: .distantPast)
    callbacks.tracker.request(id: "two", at: .distantFuture)
    for index in 0..<3 {
      precondition(callbacks.receive(.preview, imageData: Data("preview-\(index)".utf8)) == nil)
      precondition(callbacks.receive(.original, imageData: Data("original-\(index)".utf8)) == nil)
    }
    precondition(callbacks.tracker.requests.allSatisfy { !$0.previewReceived && !$0.originalReceived })
  }

  static func deduplicationDoesNotResolveMissingOrTimedOutShots() {
    var callbacks = DeduplicatedCallbacks()
    callbacks.tracker.request(id: "possibly-rejected-or-timed-out", at: .distantPast)
    precondition(callbacks.receive(.preview, imageData: Data([1])) == "possibly-rejected-or-timed-out")
    callbacks.tracker.request(id: "later", at: .distantFuture)
    precondition(callbacks.receive(.preview, imageData: Data([2])) == "later")
    precondition(callbacks.receive(.original, imageData: Data([3])) == nil)
    precondition(callbacks.receive(.original, imageData: Data([4])) == nil)
    precondition(callbacks.tracker.requests.count == 2)
    precondition(callbacks.tracker.requests.allSatisfy { !$0.originalReceived })
  }

  static func deduplicatedUnsolicitedPhotosRemainUnassigned() {
    var callbacks = DeduplicatedCallbacks()
    precondition(callbacks.receive(.preview, imageData: Data([1])) == nil)
    callbacks.tracker.request(id: "one", at: .distantPast)
    precondition(callbacks.receive(.preview, imageData: Data([1])) == nil)
    precondition(callbacks.receive(.preview, imageData: Data([2])) == nil)
    precondition(callbacks.receive(.original, imageData: Data([3])) == "one")
  }

  struct Shot {
    let role: DualPhotoCaptureTracker.Role
    let exposureTime: TimeInterval
    let requestID: String
  }

  static func date(_ seconds: TimeInterval) -> Date {
    Date(timeIntervalSince1970: 1000 + seconds)
  }

  static func preciseTracker(maximumDelay: TimeInterval = 0.8,
    maximumPairGap: TimeInterval = 0.4) -> DualPhotoCaptureTracker {
    DualPhotoCaptureTracker(timing: .init(maximumRequestToExposureDelay: maximumDelay,
      maximumPairExposureGap: maximumPairGap, exposureUncertainty: 0.001))
  }

  static func permutations<Element>(_ elements: [Element]) -> [[Element]] {
    guard !elements.isEmpty else { return [[]] }
    return elements.indices.flatMap { index -> [[Element]] in
      var remaining = elements
      let first = remaining.remove(at: index)
      return permutations(remaining).map { [first] + $0 }
    }
  }

  static var burstShots: [Shot] {
    (0..<3).flatMap { index in
      [Shot(role: .preview, exposureTime: Double(index) + 0.1, requestID: "press-\(index)"),
        Shot(role: .original, exposureTime: Double(index) + 0.3, requestID: "press-\(index)")]
    }
  }

  static func allDeliveryPermutationsKeepStableIDs() {
    for shots in permutations(burstShots) {
      var tracker = preciseTracker()
      for index in 0..<3 { tracker.request(id: "press-\(index)", at: date(Double(index))) }
      for (index, shot) in shots.enumerated() {
        let receipt: Date = index.isMultiple(of: 2) ? .distantPast : .distantFuture
        precondition(tracker.receive(shot.role, capturedAt: receipt,
          exposureDate: date(shot.exposureTime)) == shot.requestID)
      }
      precondition(tracker.requests.allSatisfy { $0.previewReceived && $0.originalReceived })
    }
  }

  static func droppedImagesDoNotShiftLaterRequests() {
    for missingIndex in burstShots.indices {
      var survivingShots = burstShots
      let missing = survivingShots.remove(at: missingIndex)
      for shots in permutations(survivingShots) {
        var tracker = preciseTracker()
        for index in 0..<3 { tracker.request(id: "press-\(index)", at: date(Double(index))) }
        for shot in shots {
          precondition(tracker.receive(shot.role, capturedAt: .distantFuture,
            exposureDate: date(shot.exposureTime)) == shot.requestID)
        }
        precondition(!tracker.requests.first { $0.id == missing.requestID }!.received(missing.role))
        precondition(tracker.requests.count == 3)
        precondition(tracker.receive(missing.role, capturedAt: .distantFuture,
          exposureDate: date(missing.exposureTime)) == missing.requestID)
      }
    }
  }

  static func busyRequestsRemainCandidates() {
    var tracker = preciseTracker(maximumDelay: 2)
    tracker.request(id: "possibly-busy", at: date(0))
    tracker.request(id: "new", at: date(0.2))
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(0.5)) == nil)
    precondition(tracker.candidateRequestIDs(for: .original, exposureDate: date(0.5)) == ["possibly-busy", "new"])
    tracker.request(id: "after-burst", at: date(10))
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(10.3)) == "after-burst")
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(10.1)) == "after-burst")
    precondition(tracker.requests.prefix(2).allSatisfy { !$0.previewReceived && !$0.originalReceived })
  }

  static func lateExposureMatchesOriginalRequest() {
    var tracker = preciseTracker()
    tracker.request(id: "timed-out", at: date(0))
    tracker.request(id: "recent", at: date(60))
    precondition(tracker.receive(.original, capturedAt: date(200), exposureDate: date(60.3)) == "recent")
    precondition(tracker.receive(.preview, capturedAt: date(201), exposureDate: date(0.1)) == "timed-out")
    precondition(tracker.receive(.original, capturedAt: date(202), exposureDate: date(0.3)) == "timed-out")
    precondition(tracker.receive(.preview, capturedAt: date(203), exposureDate: date(60.1)) == "recent")
  }

  static func rapidOverlappingExposuresRemainUnassigned() {
    for roles in [[DualPhotoCaptureTracker.Role.preview, .original], [.original, .preview]] {
      var tracker = preciseTracker()
      tracker.request(id: "one", at: date(0))
      tracker.request(id: "two", at: date(0.1))
      for role in roles {
        precondition(tracker.receive(role, capturedAt: .distantFuture, exposureDate: date(0.3)) == nil)
      }
      precondition(tracker.requests.allSatisfy { !$0.previewReceived && !$0.originalReceived })
    }
  }

  static func timestampPrecisionPreventsFalseUniqueness() {
    var tracker = preciseTracker()
    tracker.request(id: "one", at: date(0))
    tracker.request(id: "two", at: date(0.5))
    precondition(tracker.receive(.preview, capturedAt: .distantFuture,
      exposureDate: date(0), exposureUncertainty: 1) == nil)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture,
      exposureDate: date(0.1), exposureUncertainty: 0.001) == "one")
    precondition(tracker.receive(.preview, capturedAt: .distantFuture,
      exposureDate: date(0.6), exposureUncertainty: 0.001) == "two")
  }

  static func companionGapResolvesBufferedExposure() {
    var tracker = preciseTracker(maximumDelay: 3)
    tracker.request(id: "one", at: date(0))
    tracker.request(id: "two", at: date(1))
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(1.6)) == nil)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(0.1)) == "one")
    precondition(tracker.candidateRequestIDs(for: .original, exposureDate: date(1.6)) == ["two"])
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(1.6)) == "two")
    precondition(tracker.receive(.preview, capturedAt: .distantPast, exposureDate: date(1.4)) == "two")
    precondition(tracker.receive(.original, capturedAt: .distantPast, exposureDate: date(0.3)) == "one")
  }

  static func companionGapRejectsInconsistentPair() {
    var tracker = preciseTracker(maximumDelay: 3)
    tracker.request(id: "one", at: date(0))
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(0.1)) == "one")
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(2)) == nil)
    precondition(!tracker.requests[0].originalReceived)
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(0.3)) == "one")
  }

  static func ambiguousBurstDoesNotPoisonFutureCapture() {
    var tracker = preciseTracker()
    tracker.request(id: "one", at: date(0))
    tracker.request(id: "two", at: date(0.1))
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(0.3)) == nil)
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(0.4)) == nil)
    tracker.request(id: "later", at: date(10))
    precondition(tracker.receive(.preview, capturedAt: .distantPast, exposureDate: date(10.1)) == "later")
    precondition(tracker.receive(.original, capturedAt: .distantPast, exposureDate: date(10.3)) == "later")
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(0.4)) == nil)
    precondition(tracker.requests.count == 3)
  }

  static func undatedAmbiguityDoesNotPoisonEXIF() {
    var tracker = preciseTracker()
    precondition(tracker.receive(.preview, capturedAt: .distantPast) == nil)
    tracker.request(id: "one", at: date(0))
    tracker.request(id: "two", at: date(1))
    precondition(tracker.receive(.original, capturedAt: .distantFuture) == nil)
    for shot in burstShots.prefix(4).reversed() {
      let expectedID = shot.requestID == "press-0" ? "one" : "two"
      precondition(tracker.receive(shot.role, capturedAt: .distantFuture,
        exposureDate: date(shot.exposureTime)) == expectedID)
    }
  }

  static func completedExposureTombstonesBlockDuplicates() {
    var tracker = preciseTracker(maximumDelay: 3)
    tracker.request(id: "one", at: date(0))
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(0.1)) == "one")
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(0.3)) == "one")
    tracker.request(id: "two", at: date(0.5))
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(0.1)) == nil)
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(0.3)) == nil)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(0.6)) == "two")
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(0.8)) == "two")
  }

  static func completedUndatedRequestsRemainTombstones() {
    var tracker = preciseTracker(maximumDelay: 3)
    tracker.request(id: "one", at: date(0))
    precondition(tracker.receive(.preview, capturedAt: .distantFuture) == "one")
    tracker.request(id: "two", at: date(1))
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(1.1)) == nil)
    precondition(tracker.candidateRequestIDs(for: .preview, exposureDate: date(1.1)) == ["one", "two"])
    tracker.request(id: "later", at: date(10))
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(10.1)) == "later")
  }

  static func invalidExposureNeverFallsBack() {
    var tracker = preciseTracker()
    tracker.request(id: "one", at: date(0))
    for invalidTime in [Double.nan, .infinity, -.infinity] {
      precondition(tracker.receive(.preview, capturedAt: .distantFuture,
        exposureDate: Date(timeIntervalSince1970: invalidTime)) == nil)
      precondition(tracker.receive(.preview, capturedAt: .distantFuture,
        exposureDate: date(0.1), exposureUncertainty: invalidTime) == nil)
    }
    precondition(tracker.receive(.preview, capturedAt: .distantFuture,
      exposureDate: date(0.1), exposureUncertainty: -1) == nil)
    precondition(!tracker.requests[0].previewReceived)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(0.1)) == "one")
  }

  static func outOfWindowExposureNeverFallsBack() {
    var tracker = preciseTracker()
    tracker.request(id: "one", at: date(0))
    for seconds in [-28_800.0, -0.1, 2, 28_800] {
      precondition(tracker.receive(.preview, capturedAt: date(0.1), exposureDate: date(seconds)) == nil)
    }
    precondition(!tracker.requests[0].previewReceived)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(0.1)) == "one")
  }

  static func candidateQueriesDoNotMutateState() {
    var tracker = preciseTracker()
    tracker.request(id: "one", at: date(0))
    for _ in 0..<3 {
      precondition(tracker.candidateRequestIDs(for: .preview, exposureDate: date(0.1)) == ["one"])
      precondition(tracker.candidateRequestIDs(for: .original, exposureDate: date(10)) == [])
    }
    precondition(!tracker.requests[0].previewReceived && !tracker.requests[0].originalReceived)
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(0.1)) == "one")
  }

  static func requestRegistrationOrderDoesNotDetermineMatch() {
    var tracker = preciseTracker()
    tracker.request(id: "third", at: date(2))
    tracker.request(id: "first", at: date(0))
    tracker.request(id: "second", at: date(1))
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(1.3)) == "second")
    precondition(tracker.receive(.preview, capturedAt: .distantPast, exposureDate: date(0.1)) == "first")
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(2.1)) == "third")
  }

  static func idempotentRequestRetainsExposure() {
    var tracker = preciseTracker()
    tracker.request(id: "one", at: date(0))
    precondition(tracker.receive(.original, capturedAt: .distantFuture, exposureDate: date(0.3)) == "one")
    tracker.request(id: "one", at: date(10))
    precondition(tracker.requests.count == 1)
    precondition(tracker.requests[0].requestedAt == date(0))
    precondition(tracker.requests[0].originalExposure?.date == date(0.3))
    precondition(tracker.receive(.preview, capturedAt: .distantFuture, exposureDate: date(0.1)) == "one")
  }

  static func sameSecondOppositeRolesShareCard() {
    var tracker = DualPhotoCaptureTracker()
    tracker.request(id: "one", at: date(0.3))
    precondition(tracker.receive(.original, capturedAt: .distantFuture,
      exposureDate: date(0), exposureUncertainty: 1) == "one")
    precondition(tracker.receive(.preview, capturedAt: .distantPast,
      exposureDate: date(0), exposureUncertainty: 1) == "one")
    precondition(tracker.requests[0].previewReceived && tracker.requests[0].originalReceived)
  }

  static func wholeSecondTimestampUncertaintyIsConservative() {
    var tracker = DualPhotoCaptureTracker()
    tracker.request(id: "one", at: date(0.2))
    tracker.request(id: "two", at: date(0.7))
    precondition(tracker.receive(.preview, capturedAt: .distantFuture,
      exposureDate: date(0), exposureUncertainty: 1) == nil)
    precondition(tracker.receive(.original, capturedAt: .distantFuture,
      exposureDate: date(1), exposureUncertainty: 1) == nil)
    tracker.request(id: "later", at: date(20.5))
    precondition(tracker.receive(.preview, capturedAt: .distantPast, exposureDate: date(21)) == "later")
    precondition(tracker.receive(.original, capturedAt: .distantPast, exposureDate: date(21)) == "later")
  }

  static func hardwareExposureLatenciesMatchSeparatePresses() {
    let firstPress = Date(timeIntervalSinceReferenceDate: 818_968_017.43352)
    let firstOriginal = firstPress.addingTimeInterval(1.77548)
    let secondPress = firstPress.addingTimeInterval(4.2)
    let secondOriginal = firstPress.addingTimeInterval(5.83048)
    let shots = [Shot(role: .preview, exposureTime: 0.9, requestID: "first"),
      Shot(role: .original, exposureTime: firstOriginal.timeIntervalSince(firstPress), requestID: "first"),
      Shot(role: .preview, exposureTime: 5.1, requestID: "second"),
      Shot(role: .original, exposureTime: secondOriginal.timeIntervalSince(firstPress), requestID: "second")]
    for order in permutations(shots) {
      var tracker = DualPhotoCaptureTracker(receivesDeduplicatedImageData: true)
      tracker.request(id: "first", at: firstPress)
      tracker.request(id: "second", at: secondPress)
      for shot in order {
        precondition(tracker.receive(shot.role, capturedAt: .distantFuture,
          exposureDate: firstPress.addingTimeInterval(shot.exposureTime)) == shot.requestID)
      }
    }
  }
}
#endif
