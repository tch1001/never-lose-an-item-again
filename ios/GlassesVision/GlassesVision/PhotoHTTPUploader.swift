import Foundation

final class PhotoHTTPUploader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  enum Priority: Sendable { case preview, original }

  private let lock = NSLock()
  private let progress: @Sendable (Double) -> Void
  private let bodyLength: Int64
  private let priority: Priority
  private let scheduler: PhotoUploadPriorityScheduler
  private let onPauseChanged: (@Sendable (Bool) -> Void)?
  private var originalRegistration: PhotoUploadPriorityScheduler.OriginalRegistration?
  private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
  private var session: URLSession?
  private var task: URLSessionUploadTask?
  private var response: URLResponse?
  private var responseData = Data()
  private var lastProgress = 0.0
  private var finished = false
  private static let maximumResponseBytes = 64 * 1024

  private init(
    bodyLength: Int, priority: Priority, scheduler: PhotoUploadPriorityScheduler,
    onPauseChanged: (@Sendable (Bool) -> Void)?, progress: @escaping @Sendable (Double) -> Void
  ) {
    self.bodyLength = Int64(bodyLength)
    self.priority = priority
    self.scheduler = scheduler
    self.onPauseChanged = onPauseChanged
    self.progress = progress
  }

  static func upload(
    for request: URLRequest, from data: Data, configuration: URLSessionConfiguration? = nil,
    requestTimeout: TimeInterval = 60, resourceTimeout: TimeInterval = 240,
    priority: Priority = .original, scheduler: PhotoUploadPriorityScheduler = .shared,
    onPauseChanged: (@Sendable (Bool) -> Void)? = nil,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> (Data, URLResponse) {
    try Task.checkCancellation()
    let uploader = PhotoHTTPUploader(bodyLength: data.count, priority: priority, scheduler: scheduler,
      onPauseChanged: onPauseChanged, progress: progress)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        uploader.start(request, data: data, configuration: configuration,
          requestTimeout: requestTimeout, resourceTimeout: resourceTimeout, continuation: continuation)
      }
    } onCancel: {
      uploader.finish(.failure(CancellationError()))
    }
  }

  private func start(
    _ request: URLRequest, data: Data, configuration: URLSessionConfiguration?,
    requestTimeout: TimeInterval, resourceTimeout: TimeInterval,
    continuation: CheckedContinuation<(Data, URLResponse), Error>
  ) {
    let settings = configuration?.copy() as? URLSessionConfiguration ?? .ephemeral
    settings.timeoutIntervalForRequest = requestTimeout
    settings.timeoutIntervalForResource = resourceTimeout
    settings.httpMaximumConnectionsPerHost = 1
    settings.httpCookieStorage = nil
    settings.urlCredentialStorage = nil
    settings.urlCache = nil
    settings.waitsForConnectivity = false
    var uploadRequest = request
    uploadRequest.httpBody = nil
    uploadRequest.timeoutInterval = requestTimeout
    uploadRequest.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
    lock.lock()
    guard !finished else {
      lock.unlock()
      continuation.resume(throwing: CancellationError())
      return
    }
    self.continuation = continuation
    let session = URLSession(configuration: settings, delegate: self, delegateQueue: nil)
    let task = session.uploadTask(with: uploadRequest, from: data)
    self.session = session
    self.task = task
    switch priority {
    case .preview:
      task.resume()
    case .original:
      originalRegistration = scheduler.registerOriginal(task, onPauseChanged: onPauseChanged)
    }
    lock.unlock()
  }

  private func finish(_ result: Result<(Data, URLResponse), Error>) {
    lock.lock()
    guard !finished else { lock.unlock(); return }
    finished = true
    let continuation = self.continuation
    let session = self.session
    let task = self.task
    self.continuation = nil
    self.session = nil
    self.task = nil
    originalRegistration?.finish()
    originalRegistration = nil
    responseData = Data()
    lock.unlock()
    task?.cancel()
    session?.invalidateAndCancel()
    continuation?.resume(with: result)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
    totalBytesSent: Int64, totalBytesExpectedToSend: Int64
  ) {
    lock.lock()
    guard !finished, task === self.task, bodyLength > 0, totalBytesSent > 0 else {
      lock.unlock()
      return
    }
    let fraction = min(1, Double(totalBytesSent) / Double(bodyLength))
    guard fraction > lastProgress else { lock.unlock(); return }
    lastProgress = fraction
    lock.unlock()
    progress(fraction)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard response is HTTPURLResponse else {
      completionHandler(.cancel)
      finish(.failure(URLError(.badServerResponse)))
      return
    }
    guard response.expectedContentLength <= Int64(Self.maximumResponseBytes) else {
      completionHandler(.cancel)
      finish(.failure(URLError(.dataLengthExceedsMaximum)))
      return
    }
    lock.lock()
    let accepts = !finished
    if accepts { self.response = response }
    lock.unlock()
    completionHandler(accepts ? .allow : .cancel)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    lock.lock()
    guard !finished else { lock.unlock(); return }
    guard data.count <= Self.maximumResponseBytes - responseData.count else {
      lock.unlock()
      finish(.failure(URLError(.dataLengthExceedsMaximum)))
      return
    }
    responseData.append(data)
    lock.unlock()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error {
      finish(.failure(error))
      return
    }
    lock.lock()
    let result: Result<(Data, URLResponse), Error> = response.map { .success((responseData, $0)) }
      ?? .failure(URLError(.badServerResponse))
    lock.unlock()
    finish(result)
  }
}
