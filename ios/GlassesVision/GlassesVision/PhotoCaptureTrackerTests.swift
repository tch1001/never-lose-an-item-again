#if CAPTURE_TRACKER_TESTS
@main
struct PhotoCaptureTrackerTests {
  static func main() {
    var tracker = PhotoCaptureTracker()
    precondition(tracker.request(ready: false, now: 0) == .unavailable)
    precondition(tracker.requestedCount == 0)
    for instant in [0.0, 0.1, 0.2] {
      precondition(tracker.request(ready: true, now: instant) == .requested)
    }
    precondition(tracker.outstandingCount == 3 && tracker.savedCount == 0)
    tracker.rejected()
    precondition(tracker.outstandingCount == 2 && tracker.rejectedCount == 1)
    tracker.received()
    tracker.saved()
    precondition(tracker.outstandingCount == 1 && tracker.savedCount == 1)
    precondition(tracker.requestedCount == 3)
    precondition(tracker.expire(now: 180.05) == 0)
    precondition(tracker.expire(now: 181) == 1)
    precondition(!tracker.isReceiving && tracker.expiredCount == 1)
    tracker.received()
    tracker.saved()
    precondition(tracker.savedCount == 2 && tracker.requestedCount == 3)
    precondition(tracker.request(ready: true, now: 200) == .requested)
    tracker.stopReceiving()
    precondition(!tracker.isReceiving && tracker.savedCount == 2)
    for instant in 0..<tracker.limit {
      precondition(tracker.request(ready: true, now: Double(instant)) == .requested)
    }
    precondition(tracker.request(ready: true, now: 30) == .limitReached)
    tracker.recordTransferActivity(now: 179)
    precondition(tracker.expire(now: 200) == 0)
    precondition(tracker.expire(now: 360) == tracker.limit)
    print("Immediate capture tracking fixtures passed.")
  }
}
#endif
