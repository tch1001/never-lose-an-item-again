import CryptoKit
import Foundation

struct CatalogSnapshot<Value: Codable & Sendable>: Codable, Sendable {
  let value: Value
  let savedAt: Date
}

actor CatalogCache {
  static let shared = CatalogCache()
  private let directory: URL
  private let memory = NSCache<NSString, NSData>()
  private var generations: [String: UInt64] = [:]
  private var invalidatedKeys: Set<String> = []

  init(directory: URL? = nil) {
    self.directory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("CatalogSnapshots", isDirectory: true)
    memory.totalCostLimit = 8 * 1024 * 1024
  }

  func load<Value: Codable & Sendable>(_ type: Value.Type, key: String) -> CatalogSnapshot<Value>? {
    let data = memory.object(forKey: key as NSString).map { $0 as Data }
      ?? (invalidatedKeys.contains(key) ? nil : try? Data(contentsOf: path(for: key)))
    guard let data, let snapshot = try? JSONDecoder().decode(CatalogSnapshot<Value>.self, from: data) else { return nil }
    memory.setObject(data as NSData, forKey: key as NSString, cost: data.count)
    return snapshot
  }

  func generation(for key: String) -> UInt64 { generations[key, default: 0] }

  func isCurrent(_ generation: UInt64, key: String) -> Bool {
    generation == self.generation(for: key)
  }

  @discardableResult
  func store<Value: Codable & Sendable>(_ value: Value, key: String, generation: UInt64) -> Bool {
    guard isCurrent(generation, key: key) else { return false }
    guard let data = try? JSONEncoder().encode(CatalogSnapshot(value: value, savedAt: Date())) else { return true }
    memory.setObject(data as NSData, forKey: key as NSString, cost: data.count)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: path(for: key), options: .atomic)
      invalidatedKeys.remove(key)
    } catch {
      invalidatedKeys.insert(key)
    }
    return true
  }

  @discardableResult
  func remove(key: String, generation: UInt64? = nil) -> Bool {
    if let generation, !isCurrent(generation, key: key) { return false }
    invalidate(keys: [key])
    return true
  }

  func invalidate(keys: [String]) {
    for key in keys {
      generations[key, default: 0] &+= 1
      invalidatedKeys.insert(key)
      memory.removeObject(forKey: key as NSString)
      try? FileManager.default.removeItem(at: path(for: key))
    }
  }

  private func path(for key: String) -> URL {
    let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent(digest + ".json")
  }
}
