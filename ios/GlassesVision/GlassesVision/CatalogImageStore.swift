import Foundation
import ImageIO
import UIKit

@MainActor
final class CatalogImageStore {
  static let shared = CatalogImageStore()
  private let images = NSCache<NSURL, UIImage>()
  private var pending: [URL: Task<UIImage, Error>] = [:]
  private let session: URLSession

  private init() {
    images.totalCostLimit = 64 * 1024 * 1024
    let configuration = URLSessionConfiguration.default
    configuration.urlCache = URLCache(memoryCapacity: 32 * 1024 * 1024,
      diskCapacity: 128 * 1024 * 1024, diskPath: "CatalogImages")
    configuration.timeoutIntervalForRequest = 10
    configuration.httpMaximumConnectionsPerHost = 4
    session = URLSession(configuration: configuration)
  }

  static func thumbnailURL(_ url: URL?) -> URL? {
    guard let url, url.path.hasPrefix("/media/"),
      var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
    components.queryItems = (components.queryItems ?? []).filter { $0.name != "thumbnail" }
      + [URLQueryItem(name: "thumbnail", value: "true")]
    return components.url
  }

  func cached(_ url: URL) -> UIImage? { images.object(forKey: url as NSURL) }

  func load(_ url: URL) async throws -> UIImage {
    if let image = cached(url) { return image }
    if let task = pending[url] { return try await task.value }
    let session = session
    let task = Task<UIImage, Error> {
      let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
      let (data, response) = try await session.data(for: request)
      guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
        throw CatalogAPIError.unexpectedResponse
      }
      return try await Task.detached(priority: .userInitiated) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
            kCGImageSourceShouldCacheImmediately: true,
          ] as CFDictionary) else { throw CatalogAPIError.unexpectedResponse }
        return UIImage(cgImage: image)
      }.value
    }
    pending[url] = task
    defer { pending[url] = nil }
    let image = try await task.value
    let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
    images.setObject(image, forKey: url as NSURL, cost: cost)
    return image
  }

  func prefetch(_ urls: [URL]) async {
    await withTaskGroup(of: Void.self) { group in
      for url in urls.prefix(6) {
        group.addTask { _ = try? await self.load(url) }
      }
    }
  }
}
