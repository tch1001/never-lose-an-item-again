import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum CaptureQualityMode: String, CaseIterable, Identifiable {
  case buttonPhoto
  case highVideo

  var id: String { rawValue }
  var isPhoto: Bool { self != .highVideo }

  var title: String {
    switch self {
    case .buttonPhoto: return "Glasses button · preview + full photo"
    case .highVideo: return "High video · 2 fps"
    }
  }

  var buttonTitle: String {
    switch self {
    case .buttonPhoto: return "Arm glasses camera button"
    case .highVideo: return "Start glasses camera"
    }
  }
}

struct CapturedGlassesPhoto {
  let fileURL: URL
  let width: Int
  let height: Int
  let bytes: Int
  let timestamp: Date
  let preview: UIImage

  nonisolated static func save(_ data: Data, timestamp: Date, captureID: String? = nil) throws -> CapturedGlassesPhoto {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      width > 0, height > 0 else {
      throw CaptureQualityError.invalidImage
    }
    let identifier = CGImageSourceGetType(source).map { $0 as String }
    let suffix = identifier.flatMap { UTType($0)?.preferredFilenameExtension } ?? "image"
    let directory = try FileManager.default.url(for: .applicationSupportDirectory,
      in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("GlassesCaptures", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let photoID = captureID.flatMap(UUID.init(uuidString:)) ?? UUID()
    let url = directory.appendingPathComponent("\(photoID.uuidString).\(suffix)")
    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    let previewData = try PhotoPreview.jpeg(from: source)
    let previewDirectory = directory.appendingPathComponent("Previews", isDirectory: true)
    try? FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)
    try? previewData.write(to: previewDirectory.appendingPathComponent(photoID.uuidString + ".jpg"),
      options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    guard let image = UIImage(data: previewData) else { throw CaptureQualityError.invalidImage }
    UserDefaults.standard.set(url.lastPathComponent, forKey: "capture.latestOriginal")
    UserDefaults.standard.set(timestamp.timeIntervalSince1970, forKey: "capture.latestTimestamp")
    return CapturedGlassesPhoto(fileURL: url, width: width, height: height,
      bytes: data.count, timestamp: timestamp, preview: image)
  }

  nonisolated static func restoreLatest() throws -> CapturedGlassesPhoto? {
    let directory = try FileManager.default.url(for: .applicationSupportDirectory,
      in: .userDomainMask, appropriateFor: nil, create: false)
      .appendingPathComponent("GlassesCaptures", isDirectory: true)
    let savedName = UserDefaults.standard.string(forKey: "capture.latestOriginal")
    let url: URL
    if let savedName, savedName == (savedName as NSString).lastPathComponent,
      FileManager.default.fileExists(atPath: directory.appendingPathComponent(savedName).path) {
      url = directory.appendingPathComponent(savedName)
    } else {
      let files = try FileManager.default.contentsOfDirectory(at: directory,
        includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey], options: .skipsHiddenFiles)
      guard let latest = files.filter({
        (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
      }).max(by: {
        let first = try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let second = try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return (first ?? .distantPast) < (second ?? .distantPast)
      }) else { return nil }
      url = latest
    }
    let data = try Data(contentsOf: url)
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      let previewData = try? PhotoPreview.jpeg(from: source),
      let image = UIImage(data: previewData) else { throw CaptureQualityError.invalidImage }
    let timestamp = savedName == url.lastPathComponent
      ? Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "capture.latestTimestamp"))
      : ((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date())
    return CapturedGlassesPhoto(fileURL: url, width: width, height: height, bytes: data.count,
      timestamp: timestamp, preview: image)
  }

  nonisolated static func savedEntries() -> [PhotoUploadEntry] {
    guard let support = try? FileManager.default.url(for: .applicationSupportDirectory,
      in: .userDomainMask, appropriateFor: nil, create: false),
      let files = try? FileManager.default.contentsOfDirectory(
        at: support.appendingPathComponent("GlassesCaptures", isDirectory: true),
        includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: .skipsHiddenFiles) else { return [] }
    return files.compactMap { url in
      guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int,
        let resource = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
      return PhotoUploadEntry(id: url.lastPathComponent, width: width, height: height,
        byteCount: resource.fileSize ?? 0, savedAt: resource.contentModificationDate ?? Date(),
        capturedAt: nil, phase: .saved)
    }.sorted { $0.savedAt < $1.savedAt }
  }

  nonisolated static func previewData(from url: URL) throws -> Data {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
      throw CaptureQualityError.invalidImage
    }
    return try PhotoPreview.jpeg(from: source)
  }

  nonisolated static func sendOriginal(from url: URL, to server: URL, capturedAt: Date? = nil,
    clientCaptureID: String? = nil) async throws -> String {
    let jpeg = try originalJPEG(from: url)
    guard let jpegSource = CGImageSourceCreateWithData(jpeg as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(jpegSource, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int else {
      throw CaptureQualityError.invalidImage
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 180
    configuration.timeoutIntervalForResource = 600
    let session = URLSession(configuration: configuration)
    let socket = session.webSocketTask(with: server)
    socket.resume()
    let timeout = Task {
      do { try await Task.sleep(for: .seconds(180)) } catch { return }
      socket.cancel(with: .goingAway, reason: nil)
    }
    defer {
      timeout.cancel()
      socket.cancel(with: .normalClosure, reason: nil)
      session.invalidateAndCancel()
    }
    var metadata: [String: Any] = ["type": "frame", "sequence": 1, "encoding": "jpeg",
      "width": width, "height": height, "receivedAtUnixMilliseconds": Date().timeIntervalSince1970 * 1000,
      "client_capture_id": clientCaptureID ?? url.lastPathComponent]
    if let capturedAt { metadata["capturedAtUnixMilliseconds"] = capturedAt.timeIntervalSince1970 * 1000 }
    let encoded = try JSONSerialization.data(withJSONObject: metadata)
    try await socket.send(.string(String(decoding: encoded, as: UTF8.self)))
    try await socket.send(.data(jpeg))
    let reply = try await socket.receive()
    guard case .string(let text) = reply,
      let response = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
      response["type"] as? String == "stored", response["sequence"] as? Int == 1,
      response["queued_for_inference"] is Bool,
      let sourceID = response["source_id"] as? String, !sourceID.isEmpty else {
      throw CaptureQualityError.notQueued
    }
    return sourceID
  }

  nonisolated static func originalJPEG(from url: URL) throws -> Data {
    let original = try Data(contentsOf: url)
    guard let source = CGImageSourceCreateWithData(original as CFData, nil) else {
      throw CaptureQualityError.invalidImage
    }
    let jpeg: Data
    if CGImageSourceGetType(source).map({ $0 as String }) == UTType.jpeg.identifier {
      jpeg = original
    } else {
      guard let encoded = UIImage(data: original)?.jpegData(compressionQuality: 1) else {
        throw CaptureQualityError.invalidImage
      }
      jpeg = encoded
    }
    guard jpeg.count <= 8 * 1024 * 1024 else { throw CaptureQualityError.uploadTooLarge }
    return jpeg
  }
}

enum CaptureQualityError: LocalizedError {
  case invalidImage
  case uploadTooLarge
  case notQueued

  var errorDescription: String? {
    switch self {
    case .invalidImage: return "The glasses returned an unreadable photo. Retry the capture; the app will not upscale or invent image detail."
    case .uploadTooLarge: return "The original is saved, but its JPEG exceeds the server’s 8 MB frame limit. Use Share original to export it without reducing resolution."
    case .notQueued: return "The server did not confirm that the photo was queued for processing. The original is saved; check the server and retry."
    }
  }
}
