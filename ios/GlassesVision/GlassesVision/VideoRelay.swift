import Foundation

final class VideoRelay: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
  typealias StatusHandler = @Sendable (String, Int, Bool) -> Void

  private let lock = NSLock()
  private var socket: URLSessionWebSocketTask?
  private var connection: URLSession?
  private var handler: StatusHandler?
  private var connected = false
  private var sending = false
  private var lastSent: TimeInterval = 0
  private var sentCount = 0
  private var sendTimeout: DispatchWorkItem?

  var canAcceptFrame: Bool {
    lock.withLock {
      connected && !sending && ProcessInfo.processInfo.systemUptime - lastSent >= 1.0 / 6.0
    }
  }

  func connect(to url: URL, onStatus: @escaping StatusHandler) {
    disconnect()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 10
    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    let task = session.webSocketTask(with: url)
    lock.withLock {
      connection = session
      socket = task
      handler = onStatus
      sentCount = 0
      lastSent = 0
    }
    onStatus("Connecting…", 0, true)
    task.resume()
    receive(on: task)
  }

  func disconnect() {
    let resources = lock.withLock {
      let resources = (socket, connection)
      sendTimeout?.cancel()
      sendTimeout = nil
      socket = nil
      connection = nil
      handler = nil
      connected = false
      sending = false
      return resources
    }
    resources.0?.cancel(with: .goingAway, reason: nil)
    resources.1?.invalidateAndCancel()
  }

  func send(jpeg: Data, width: Int, height: Int, receivedAt: Date) {
    let reservation: (URLSessionWebSocketTask, Int)? = lock.withLock {
      guard let socket, connected, !sending,
        ProcessInfo.processInfo.systemUptime - lastSent >= 1.0 / 6.0 else { return nil }
      sending = true
      lastSent = ProcessInfo.processInfo.systemUptime
      return (socket, sentCount + 1)
    }
    guard let (task, sequence) = reservation else { return }
    let metadata: [String: Any] = [
      "type": "frame", "sequence": sequence, "encoding": "jpeg",
      "width": width, "height": height,
      "receivedAtUnixMilliseconds": receivedAt.timeIntervalSince1970 * 1_000
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: metadata),
      let message = String(data: data, encoding: .utf8) else {
      fail(task, message: "Could not encode frame metadata")
      return
    }
    let timeout = DispatchWorkItem { [weak self, weak task] in
      guard let task else { return }
      self?.fail(task, message: "Server send timed out")
    }
    lock.withLock {
      if socket === task { sendTimeout = timeout }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
    task.send(.string(message)) { [weak self, weak task] error in
      guard let self, let task else { return }
      if let error {
        self.fail(task, message: error.localizedDescription)
        return
      }
      task.send(.data(jpeg)) { [weak self, weak task] error in
        guard let self, let task else { return }
        if let error {
          self.fail(task, message: error.localizedDescription)
          return
        }
        let update: (StatusHandler?, Int) = self.lock.withLock {
          guard self.socket === task else { return (nil, 0) }
          self.sendTimeout?.cancel()
          self.sendTimeout = nil
          self.sending = false
          self.sentCount += 1
          return (self.handler, self.sentCount)
        }
        update.0?("Forwarding", update.1, true)
      }
    }
  }

  private func receive(on task: URLSessionWebSocketTask) {
    task.receive { [weak self, weak task] result in
      guard let self, let task else { return }
      switch result {
      case .success:
        if self.lock.withLock({ self.socket === task }) { self.receive(on: task) }
      case .failure(let error):
        self.fail(task, message: error.localizedDescription)
      }
    }
  }

  private func fail(_ task: URLSessionWebSocketTask, message: String) {
    let update: (StatusHandler?, Int, URLSession?) = lock.withLock {
      guard socket === task else { return (nil, 0, nil) }
      let update = (handler, sentCount, connection)
      sendTimeout?.cancel()
      sendTimeout = nil
      socket = nil
      connection = nil
      handler = nil
      connected = false
      sending = false
      return update
    }
    task.cancel(with: .goingAway, reason: nil)
    update.2?.invalidateAndCancel()
    update.0?(message, update.1, false)
  }

  func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
    didOpenWithProtocol protocol: String?) {
    let update: (StatusHandler?, Int) = lock.withLock {
      guard socket === webSocketTask else { return (nil, 0) }
      connected = true
      return (handler, sentCount)
    }
    update.0?("Connected · waiting for frames", update.1, true)
  }

  func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
    fail(webSocketTask, message: "Server disconnected")
  }
}
