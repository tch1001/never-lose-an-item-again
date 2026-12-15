#if CATALOG_CACHE_TESTS
import Foundation

@main
struct CatalogCacheTests {
  static func main() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = CatalogCache(directory: directory)
    let item = CatalogItem(id: "one", name: "My laptop", suggestedName: "Laptop", category: "Electronics",
      reviewed: false, thumbnailUrl: "/media/one.png", firstSeen: Date(timeIntervalSince1970: 10),
      lastSeen: Date(timeIntervalSince1970: 20), sightingCount: 1, timestampProvenance: "phone_receipt")
    let page = CatalogPage(items: [item], categories: ["Electronics"], total: 1)
    precondition(page.matching(CatalogFilter(query: "LAPTOP", needsReview: true)).total == 1)
    precondition(page.matching(CatalogFilter(category: "Tools")).total == 0)
    let initialGeneration = await cache.generation(for: "server-one")
    let stored = await cache.store(page, key: "server-one", generation: initialGeneration)
    precondition(stored)
    let otherServer = await cache.load(CatalogPage.self, key: "server-two")
    precondition(otherServer == nil)
    let restarted = CatalogCache(directory: directory)
    let restored = await restarted.load(CatalogPage.self, key: "server-one")
    precondition(restored?.value.items.first?.id == "one")
    precondition(restored?.value.items.first?.lastSeen == item.lastSeen)
    let oldGeneration = await restarted.generation(for: "server-one")
    await restarted.store(CatalogPage(items: [], categories: [], total: 0), key: "server-one", generation: oldGeneration)
    let empty = await restarted.load(CatalogPage.self, key: "server-one")
    precondition(empty?.value.items.isEmpty == true)
    await restarted.remove(key: "server-one")
    let removed = await restarted.load(CatalogPage.self, key: "server-one")
    precondition(removed == nil)
    let staleStored = await restarted.store(page, key: "server-one", generation: oldGeneration)
    precondition(!staleStored)
    let stillRemoved = await restarted.load(CatalogPage.self, key: "server-one")
    precondition(stillRemoved == nil)
    let diskAfterInvalidation = CatalogCache(directory: directory)
    let diskRemoved = await diskAfterInvalidation.load(CatalogPage.self, key: "server-one")
    precondition(diskRemoved == nil)
    let newGeneration = await restarted.generation(for: "server-one")
    let freshStored = await restarted.store(page, key: "server-one", generation: newGeneration)
    precondition(freshStored && newGeneration != oldGeneration)
    let staleRemoval = await restarted.remove(key: "server-one", generation: oldGeneration)
    precondition(!staleRemoval)
    let preserved = await restarted.load(CatalogPage.self, key: "server-one")
    precondition(preserved?.value.items.first?.id == "one")
    let unrelatedGeneration = await restarted.generation(for: "server-two")
    precondition(unrelatedGeneration == 0)

    let displaced = directory.appendingPathExtension("displaced")
    defer { try? FileManager.default.removeItem(at: displaced) }
    try FileManager.default.moveItem(at: directory, to: displaced)
    try Data().write(to: directory)
    await restarted.remove(key: "server-one")
    try FileManager.default.removeItem(at: directory)
    try FileManager.default.moveItem(at: displaced, to: directory)
    let afterFailedDiskRemoval = await restarted.load(CatalogPage.self, key: "server-one")
    precondition(afterFailedDiskRemoval == nil)
    let finalGeneration = await restarted.generation(for: "server-one")
    let replaced = await restarted.store(page, key: "server-one", generation: finalGeneration)
    precondition(replaced)
    let finalDisk = CatalogCache(directory: directory)
    let persisted = await finalDisk.load(CatalogPage.self, key: "server-one")
    precondition(persisted?.value.items.first?.id == "one")
    print("Catalog disk cache, generation guards, failed disk invalidation and local filter fixtures passed.")
  }
}
#endif
