import CoreMedia
import Foundation
import MWDATCamera
import UIKit

struct ProcessedFrame {
  let image: UIImage?
  let width: Int
  let height: Int
}

final class FrameProcessor: @unchecked Sendable {
  private let queue = DispatchQueue(label: "com.fish.glassesvision.frames", qos: .userInitiated)
  private let lock = NSLock()
  private var busy = false
  private var active = true
  private var lastPreviewTime: TimeInterval = 0
  private let relay: VideoRelay

  init(relay: VideoRelay) {
    self.relay = relay
  }

  func invalidate() {
    lock.withLock { active = false }
  }

  func submit(_ frame: VideoFrame, completion: @escaping @Sendable (ProcessedFrame) -> Void) {
    let now = ProcessInfo.processInfo.systemUptime
    lock.lock()
    guard active, !busy, now - lastPreviewTime >= 1.0 / 12.0 else {
      lock.unlock()
      return
    }
    busy = true
    lastPreviewTime = now
    lock.unlock()
    let receivedAt = Date()

    queue.async { [self] in
      defer {
        lock.lock()
        busy = false
        lock.unlock()
      }
      autoreleasepool {
        let image = frame.makeUIImage()
        let pixelBuffer = CMSampleBufferGetImageBuffer(frame.sampleBuffer)
        let width = pixelBuffer.map(CVPixelBufferGetWidth) ?? 0
        let height = pixelBuffer.map(CVPixelBufferGetHeight) ?? 0
        if relay.canAcceptFrame, let image, let jpeg = image.jpegData(compressionQuality: 0.95) {
          lock.withLock {
            if active {
              relay.send(jpeg: jpeg, width: width, height: height, receivedAt: receivedAt)
            }
          }
        }
        completion(ProcessedFrame(image: image, width: width, height: height))
      }
    }
  }
}
