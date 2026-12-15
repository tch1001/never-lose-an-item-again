#if PHOTO_UPLOAD_PRIORITY_TESTS
import Foundation

@main
struct PhotoUploadPrioritySchedulerTests {
  static func main() throws {
    try reservationsHoldNewOriginals()
    try preemptionIsBalanced()
    try finishedOriginalsStayFinished()
    try reservationsReleaseOnDeinit()
    try callbacksAreOrderedAndReentrant()
    try concurrentReservationsAndCompletion()
    print("Photo upload priority fixtures passed: holds, preemption, balanced resume, cleanup, callbacks and concurrency.")
  }

  private static func reservationsHoldNewOriginals() throws {
    let scheduler = PhotoUploadPriorityScheduler()
    let first = scheduler.reservePreview()
    let second = scheduler.reservePreview()
    let task = PriorityTaskRecorder()
    let original = scheduler.registerOriginal(task)
    try expect(scheduler.isPaused && original.isPaused, "Reservation synchronously holds new original")
    try expect(task.calls.isEmpty, "New tasks stay initially suspended without an extra suspend")
    first.release()
    first.release()
    try expect(task.calls.isEmpty, "Partial or repeated release cannot start an original")
    second.release()
    try expect(task.calls == ["resume"] && !original.isPaused, "Last release starts original once")
    second.release()
    try expect(task.calls == ["resume"], "Final release is idempotent")
    original.finish()
    try expect(scheduler.registeredOriginalCount == 0, "Unregister held-then-started original")
  }

  private static func preemptionIsBalanced() throws {
    let scheduler = PhotoUploadPriorityScheduler()
    let firstTask = PriorityTaskRecorder()
    let secondTask = PriorityTaskRecorder()
    let firstOriginal = scheduler.registerOriginal(firstTask)
    let secondOriginal = scheduler.registerOriginal(secondTask)
    let first = scheduler.reservePreview()
    let second = scheduler.reservePreview()
    try expect(firstTask.calls == ["resume", "suspend"] && secondTask.calls == firstTask.calls,
      "First reservation synchronously suspends all active originals once")
    first.release()
    try expect(firstOriginal.isPaused && secondOriginal.isPaused, "Every original waits for every preview")
    second.release()
    let third = scheduler.reservePreview()
    third.release()
    try expect(firstTask.calls == ["resume", "suspend", "resume", "suspend", "resume"],
      "Repeated bursts balance suspend and resume")
    try expect(secondTask.calls == firstTask.calls, "Separate tasks share one coordinator")
    try expect(firstTask.isBalanced && secondTask.isBalanced, "No duplicate resume or suspend")
    firstOriginal.finish()
    secondOriginal.finish()
  }

  private static func finishedOriginalsStayFinished() throws {
    let scheduler = PhotoUploadPriorityScheduler()
    let activeTask = PriorityTaskRecorder()
    let active = scheduler.registerOriginal(activeTask)
    let preview = scheduler.reservePreview()
    let heldTask = PriorityTaskRecorder()
    let held = scheduler.registerOriginal(heldTask)
    active.finish()
    held.finish()
    active.finish()
    held.finish()
    preview.release()
    try expect(activeTask.calls == ["resume", "suspend"], "Never resume unregistered active task")
    try expect(heldTask.calls.isEmpty, "Never start unregistered held task")
    try expect(!active.isPaused && !held.isPaused && scheduler.registeredOriginalCount == 0,
      "Completion clears registration and pause state")
    var abandoned: PhotoUploadPriorityScheduler.OriginalRegistration? = scheduler.registerOriginal(heldTask)
    try expect(abandoned != nil && scheduler.registeredOriginalCount == 1, "Register abandoned task")
    abandoned = nil
    try expect(scheduler.registeredOriginalCount == 0, "Registration deinit unregisters")
  }

  private static func reservationsReleaseOnDeinit() throws {
    let scheduler = PhotoUploadPriorityScheduler()
    var preview: PhotoUploadPriorityScheduler.PreviewReservation? = scheduler.reservePreview()
    let task = PriorityTaskRecorder()
    let original = scheduler.registerOriginal(task)
    try expect(preview != nil && original.isPaused, "Retain preview while preparing bytes")
    preview = nil
    try expect(!scheduler.isPaused && task.calls == ["resume"], "Abandoned preview releases on deinit")
    original.finish()
  }

  private static func callbacksAreOrderedAndReentrant() throws {
    let scheduler = PhotoUploadPriorityScheduler()
    let recorder = PauseRecorder()
    let delivered = DispatchSemaphore(value: 0)
    let task = PriorityTaskRecorder()
    let original = scheduler.registerOriginal(task) { paused in
      _ = scheduler.isPaused
      _ = scheduler.registeredOriginalCount
      recorder.append(paused)
      delivered.signal()
    }
    let first = scheduler.reservePreview()
    first.release()
    let second = scheduler.reservePreview()
    original.finish()
    second.release()
    for _ in 0..<5 {
      try expect(delivered.wait(timeout: .now() + 2) == .success, "Callbacks never deadlock coordinator")
    }
    try expect(recorder.values == [false, true, false, true, false], "Ordered async events reset on finish")
  }

  private static func concurrentReservationsAndCompletion() throws {
    let scheduler = PhotoUploadPriorityScheduler()
    let task = PriorityTaskRecorder()
    let original = scheduler.registerOriginal(task)
    let barrierReservation = scheduler.reservePreview()
    DispatchQueue.concurrentPerform(iterations: 200) { _ in
      let preview = scheduler.reservePreview()
      let heldTask = PriorityTaskRecorder()
      let held = scheduler.registerOriginal(heldTask)
      held.finish()
      preview.release()
      preview.release()
    }
    try expect(task.calls == ["resume", "suspend"], "Overlapping reservations cannot resume early")
    try expect(scheduler.registeredOriginalCount == 1, "Concurrent registrations clean up")
    barrierReservation.release()
    DispatchQueue.concurrentPerform(iterations: 200) { _ in
      let preview = scheduler.reservePreview()
      preview.release()
    }
    try expect(!scheduler.isPaused && task.isBalanced, "Concurrent edges remain balanced")
    original.finish()
    try expect(scheduler.registeredOriginalCount == 0, "Final cleanup")
  }

  static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw PriorityFixtureError(message: message) }
  }
}

private struct PriorityFixtureError: Error {
  let message: String
}

private final class PriorityTaskRecorder: PhotoUploadPriorityTask, @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [String] = []
  private var suspended = true
  private var balanced = true

  var calls: [String] { lock.withLock { recorded } }
  var isBalanced: Bool { lock.withLock { balanced } }

  func suspend() {
    lock.withLock {
      if suspended { balanced = false }
      suspended = true
      recorded.append("suspend")
    }
  }

  func resume() {
    lock.withLock {
      if !suspended { balanced = false }
      suspended = false
      recorded.append("resume")
    }
  }
}

private final class PauseRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [Bool] = []
  var values: [Bool] { lock.withLock { recorded } }
  func append(_ value: Bool) { lock.withLock { recorded.append(value) } }
}
#endif
