import CoreMedia
import CoreVideo
import Foundation

struct StreamStatistics: Sendable {
  var elapsed: TimeInterval = 0
  var frames = 0
  var totalBytes = 0
  var framesPerSecond: Double = 0
  var megabitsPerSecond: Double = 0
  var peakMegabitsPerSecond: Double = 0
  var width = 0
  var height = 0

  var averageFramesPerSecond: Double { elapsed > 0 ? Double(frames) / elapsed : 0 }
  var averageMegabitsPerSecond: Double { elapsed > 0 ? Double(totalBytes) * 8 / elapsed / 1_000_000 : 0 }
  var megabytes: Double { Double(totalBytes) / 1_000_000 }
  var averageFrameKilobytes: Double { frames > 0 ? Double(totalBytes) / Double(frames) / 1_000 : 0 }
}

struct StreamRateCounter {
  private let startedAt: TimeInterval
  private var lastSnapshotAt: TimeInterval
  private var lastSnapshotFrames = 0
  private var lastSnapshotBytes = 0
  private var statistics = StreamStatistics()

  init(at time: TimeInterval) {
    startedAt = time
    lastSnapshotAt = time
  }

  mutating func record(bytes: Int, width: Int, height: Int) {
    statistics.frames += 1
    statistics.totalBytes += max(0, bytes)
    statistics.width = width
    statistics.height = height
  }

  mutating func snapshot(at time: TimeInterval) -> StreamStatistics {
    statistics.elapsed = max(0, time - startedAt)
    let interval = time - lastSnapshotAt
    if interval > 0 {
      statistics.framesPerSecond = Double(statistics.frames - lastSnapshotFrames) / interval
      statistics.megabitsPerSecond = Double(statistics.totalBytes - lastSnapshotBytes) * 8 / interval / 1_000_000
      if interval >= 0.5 {
        statistics.peakMegabitsPerSecond = max(statistics.peakMegabitsPerSecond, statistics.megabitsPerSecond)
      }
      lastSnapshotAt = time
      lastSnapshotFrames = statistics.frames
      lastSnapshotBytes = statistics.totalBytes
    }
    return statistics
  }
}

final class StreamMeter: @unchecked Sendable {
  private let lock = NSLock()
  private var counter = StreamRateCounter(at: ProcessInfo.processInfo.systemUptime)

  func record(_ sampleBuffer: CMSampleBuffer) {
    var bytes = CMSampleBufferGetTotalSampleSize(sampleBuffer)
    var width = 0
    var height = 0
    if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
      width = CVPixelBufferGetWidth(pixelBuffer)
      height = CVPixelBufferGetHeight(pixelBuffer)
      bytes = CVPixelBufferGetDataSize(pixelBuffer)
      if bytes == 0 {
        if CVPixelBufferIsPlanar(pixelBuffer) {
          bytes = (0..<CVPixelBufferGetPlaneCount(pixelBuffer)).reduce(0) { total, plane in
            total + CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
              * CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
          }
        } else {
          bytes = CVPixelBufferGetBytesPerRow(pixelBuffer) * height
        }
      }
    }
    lock.withLock { counter.record(bytes: bytes, width: width, height: height) }
  }

  func reset() {
    lock.withLock { counter = StreamRateCounter(at: ProcessInfo.processInfo.systemUptime) }
  }

  func snapshot() -> StreamStatistics {
    lock.withLock { counter.snapshot(at: ProcessInfo.processInfo.systemUptime) }
  }
}
