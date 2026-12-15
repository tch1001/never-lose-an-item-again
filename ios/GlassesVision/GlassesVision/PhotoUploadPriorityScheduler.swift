import Foundation

protocol PhotoUploadPriorityTask: AnyObject, Sendable {
  func suspend()
  func resume()
}

extension URLSessionUploadTask: PhotoUploadPriorityTask {}

final class PhotoUploadPriorityScheduler: @unchecked Sendable {
  static let shared = PhotoUploadPriorityScheduler()

  final class PreviewReservation: Sendable {
    private let scheduler: PhotoUploadPriorityScheduler
    private let id: UUID

    fileprivate init(scheduler: PhotoUploadPriorityScheduler, id: UUID) {
      self.scheduler = scheduler
      self.id = id
    }

    func release() { scheduler.releasePreview(id) }
    deinit { release() }
  }

  final class OriginalRegistration: Sendable {
    private let scheduler: PhotoUploadPriorityScheduler
    private let id: UUID

    fileprivate init(scheduler: PhotoUploadPriorityScheduler, id: UUID) {
      self.scheduler = scheduler
      self.id = id
    }

    var isPaused: Bool { scheduler.isPaused(original: id) }
    func finish() { scheduler.unregisterOriginal(id) }
    deinit { finish() }
  }

  private struct Original {
    let task: any PhotoUploadPriorityTask
    let onPauseChanged: (@Sendable (Bool) -> Void)?
    var isPaused: Bool
  }

  private let lock = NSLock()
  private let notifications = DispatchQueue(label: "GlassesVision.photo-upload-pause")
  private var previews: Set<UUID> = []
  private var originals: [UUID: Original] = [:]

  var isPaused: Bool { lock.withLock { !previews.isEmpty } }
  var registeredOriginalCount: Int { lock.withLock { originals.count } }

  func reservePreview() -> PreviewReservation {
    lock.lock()
    let id = UUID()
    previews.insert(id)
    if previews.count == 1 {
      for key in Array(originals.keys) {
        guard var original = originals[key], !original.isPaused else { continue }
        original.task.suspend()
        original.isPaused = true
        originals[key] = original
        notify(original, isPaused: true)
      }
    }
    lock.unlock()
    return PreviewReservation(scheduler: self, id: id)
  }

  func registerOriginal(
    _ task: any PhotoUploadPriorityTask, onPauseChanged: (@Sendable (Bool) -> Void)? = nil
  ) -> OriginalRegistration {
    lock.lock()
    let id = UUID()
    let original = Original(task: task, onPauseChanged: onPauseChanged, isPaused: !previews.isEmpty)
    originals[id] = original
    if !original.isPaused { task.resume() }
    notify(original, isPaused: original.isPaused)
    lock.unlock()
    return OriginalRegistration(scheduler: self, id: id)
  }

  private func releasePreview(_ id: UUID) {
    lock.lock()
    defer { lock.unlock() }
    guard previews.remove(id) != nil, previews.isEmpty else { return }
    for key in Array(originals.keys) {
      guard var original = originals[key], original.isPaused else { continue }
      original.task.resume()
      original.isPaused = false
      originals[key] = original
      notify(original, isPaused: false)
    }
  }

  private func unregisterOriginal(_ id: UUID) {
    lock.lock()
    defer { lock.unlock() }
    guard let original = originals.removeValue(forKey: id) else { return }
    if original.isPaused { notify(original, isPaused: false) }
  }

  private func isPaused(original id: UUID) -> Bool {
    lock.withLock { originals[id]?.isPaused ?? false }
  }

  private func notify(_ original: Original, isPaused: Bool) {
    guard let callback = original.onPauseChanged else { return }
    notifications.async { callback(isPaused) }
  }
}
