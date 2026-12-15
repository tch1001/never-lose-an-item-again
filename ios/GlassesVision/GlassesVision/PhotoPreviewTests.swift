#if PHOTO_PREVIEW_TESTS
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct PhotoPreviewTests {
  static func main() throws {
    let context = CGContext(data: nil, width: 3000, height: 4000, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 3000, height: 4000))
    let original = NSMutableData()
    let destination = CGImageDestinationCreateWithData(original, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, [
      kCGImagePropertyOrientation: 6,
      kCGImagePropertyExifDictionary: ["DateTimeOriginal": "2026:12:15 03:00:00",
        "OffsetTimeOriginal": "+08:00", "SubsecTimeOriginal": "125"],
    ] as CFDictionary)
    precondition(CGImageDestinationFinalize(destination))
    let untouched = original as Data
    let source = CGImageSourceCreateWithData(original, nil)!
    let dimensions = try PhotoPreview.dimensions(untouched)
    precondition(dimensions.width == 3000 && dimensions.height == 4000)
    let expectedDate = ISO8601DateFormatter().date(from: "2026-12-14T19:00:00Z")!
    precondition(abs(PhotoPreview.exposureDate(untouched)!.timeIntervalSince(expectedDate) - 0.125) < 0.001)
    let preview = try PhotoPreview.jpeg(from: source)
    precondition(preview.count <= 256 * 1024)
    let previewSource = CGImageSourceCreateWithData(preview as CFData, nil)!
    precondition(CGImageSourceGetType(previewSource) as String? == UTType.jpeg.identifier)
    let properties = CGImageSourceCopyPropertiesAtIndex(previewSource, 0, nil)! as NSDictionary
    precondition(properties[kCGImagePropertyPixelWidth] as? Int == 480)
    precondition(properties[kCGImagePropertyPixelHeight] as? Int == 360)
    precondition(original as Data == untouched)
    precondition(PhotoPreview.exposureDate(preview) == nil)
    let localClockImage = NSMutableData()
    let localClockDestination = CGImageDestinationCreateWithData(localClockImage, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(localClockDestination, context.makeImage()!, [
      kCGImagePropertyExifDictionary: ["DateTimeOriginal": "2026:12:15 03:00:00", "SubsecTimeOriginal": "125"],
    ] as CFDictionary)
    precondition(CGImageDestinationFinalize(localClockDestination))
    precondition(PhotoPreview.exposureDate(localClockImage as Data) == nil)
    let inferredDate = PhotoPreview.exposureDate(localClockImage as Data,
      assumingTimeZone: TimeZone(identifier: "Asia/Singapore"))!
    precondition(abs(inferredDate.timeIntervalSince(expectedDate) - 0.125) < 0.001)
    if CommandLine.arguments.count > 1 {
      let url = URL(fileURLWithPath: CommandLine.arguments[1])
      let realSource = CGImageSourceCreateWithURL(url as CFURL, nil)!
      let realPreview = try PhotoPreview.jpeg(from: realSource)
      print("Real photo preview: \(realPreview.count) bytes")
      if CommandLine.arguments.count > 2 {
        try realPreview.write(to: URL(fileURLWithPath: CommandLine.arguments[2]), options: .atomic)
      }
    }
    print("Photo preview sizing, orientation and original-preservation fixtures passed.")
  }
}
#endif
