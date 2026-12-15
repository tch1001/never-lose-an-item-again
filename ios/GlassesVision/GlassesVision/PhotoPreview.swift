import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PhotoPreview {
  enum Failure: Error { case invalidImage }

  static func dimensions(_ data: Data) throws -> (width: Int, height: Int) {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      width > 0, height > 0 else { throw Failure.invalidImage }
    return (width, height)
  }

  static func exposureDate(_ data: Data, assumingTimeZone: TimeZone? = nil) -> Date? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
      let exif = properties[kCGImagePropertyExifDictionary] as? [String: Any],
      let timestamp = exif["DateTimeOriginal"] as? String else { return nil }
    let offset = exif["OffsetTimeOriginal"] as? String
    guard offset != nil || assumingTimeZone != nil else { return nil }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = offset == nil ? "yyyy:MM:dd HH:mm:ss" : "yyyy:MM:dd HH:mm:ssXXXXX"
    formatter.timeZone = assumingTimeZone
    formatter.isLenient = false
    guard let date = formatter.date(from: timestamp + (offset ?? "")) else { return nil }
    let subsecond = (exif["SubsecTimeOriginal"] as? String).flatMap { Double("0." + $0) } ?? 0
    return date.addingTimeInterval(subsecond.isFinite && subsecond >= 0 && subsecond < 1 ? subsecond : 0)
  }

  static func saveQuickShot(_ data: Data, captureID: String) throws -> URL {
    guard let identifier = UUID(uuidString: captureID),
      let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw Failure.invalidImage }
    let directory = try FileManager.default.url(for: .applicationSupportDirectory,
      in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent("GlassesCaptures/QuickPreviews", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(identifier.uuidString + ".jpg")
    try jpeg(from: source).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    return url
  }

  static func exposureUncertainty(_ data: Data) -> TimeInterval {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
      let exif = properties[kCGImagePropertyExifDictionary] as? [String: Any],
      let subsecond = exif["SubsecTimeOriginal"] as? String,
      subsecond.count >= 2, subsecond.allSatisfy(\.isNumber) else { return 1 }
    return 0.25
  }

  static func jpeg(from source: CGImageSource) throws -> Data {
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 480,
    ] as CFDictionary) else { throw Failure.invalidImage }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
      throw Failure.invalidImage
    }
    CGImageDestinationAddImage(destination, image,
      [kCGImageDestinationLossyCompressionQuality: 0.25] as CFDictionary)
    guard CGImageDestinationFinalize(destination), output.length <= 256 * 1024 else {
      throw Failure.invalidImage
    }
    return output as Data
  }
}
