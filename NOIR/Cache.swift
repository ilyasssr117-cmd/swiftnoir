import Foundation
import UIKit
import ImageIO

// Port of cache.dart: disk search cache (stale-while-revalidate),
// thumbnail cache bounded in count (600) and age (14 days) and
// downsampled on disk, cache-size accounting scoped to exactly the
// directories Clear Cache can delete.

private func cacheBaseDirs() -> [URL] {
    let fm = FileManager.default
    var bases: [URL] = []
    if let c = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
        bases.append(c)
    }
    bases.append(fm.temporaryDirectory)
    return bases
}

private func ownedCacheDirs() -> [URL] {
    cacheBaseDirs().flatMap {
        [$0.appendingPathComponent("noirThumbs"),
         $0.appendingPathComponent("noir_search")]
    }
}

/// Bytes this app's caches actually own: thumbnail cache + search
/// lists, in both cache and temp. Scoped so the Settings number is
/// exactly what Clear Cache can delete.
func cacheSizeBytes() async -> Int {
    var total = 0
    var seen = 0
    let fm = FileManager.default
    for d in ownedCacheDirs() {
        guard let en = fm.enumerator(at: d, includingPropertiesForKeys: [.fileSizeKey],
                                     options: [], errorHandler: nil) else { continue }
        for case let f as URL in en {
            if let size = try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += size
                seen += 1
                if seen > 4000 { return total }
            }
        }
    }
    return total
}

/// Delete thumbnail + search caches and return the size that remains,
/// so Settings can show the refreshed number immediately.
func clearAllCaches() async -> Int {
    await ImageCache.shared.clear()
    await DiskCache.clear()
    // Remove the owned directories outright so nothing countable survives.
    for d in ownedCacheDirs() {
        try? FileManager.default.removeItem(at: d)
    }
    return await cacheSizeBytes()
}

func formatCacheSize(_ bytes: Int) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 {
        return "\(Int((Double(bytes) / 1024).rounded())) KB"
    }
    return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
}

/// Search results kept on disk so Home opens instantly with last
/// time's videos while fresh ones load (stale-while-revalidate).
enum DiskCache {
    private static let maxFiles = 24
    private static let lock = NSLock()

    private static func root() -> URL? {
        guard let base = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let d = base.appendingPathComponent("noir_search")
        // Clear Cache deletes the directory; recreate on next use.
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// FNV-1a, stable across launches (String.hashCode is not).
    static func fileName(_ key: String) -> String {
        var h: UInt32 = 0x811c9dc5
        for c in key.utf16 {
            h ^= UInt32(c)
            h = h &* 0x01000193
        }
        return String(h, radix: 16) + ".json"
    }

    static func read(key: String) async -> (items: [VideoItem], at: Date)? {
        lock.lock()
        defer { lock.unlock() }
        guard let d = root() else { return nil }
        let f = d.appendingPathComponent(fileName(key))
        guard let data = try? Data(contentsOf: f),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let j = obj as? [String: Any],
              (j["k"] as? String) == key, // hash collision guard
              let rawItems = j["items"] as? [Any],
              let atMs = (j["at"] as? NSNumber)?.doubleValue else { return nil }
        var items: [VideoItem] = []
        let dec = JSONDecoder()
        for e in rawItems {
            guard let itemData = try? JSONSerialization.data(withJSONObject: e),
                  let item = try? dec.decode(VideoItem.self, from: itemData)
            else { continue }
            if isDisplayableResult(item) { items.append(item) }
        }
        if items.isEmpty { return nil }
        return (items, Date(timeIntervalSince1970: atMs / 1000))
    }

    static func write(key: String, items: [VideoItem]) async {
        if items.isEmpty { return }
        lock.lock()
        defer { lock.unlock() }
        guard let d = root() else { return }
        let enc = JSONEncoder()
        guard let itemsData = try? enc.encode(items),
              let itemsObj = try? JSONSerialization.jsonObject(with: itemsData)
        else { return }
        let obj: [String: Any] = [
            "k": key,
            "at": Int(Date().timeIntervalSince1970 * 1000),
            "items": itemsObj,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? data.write(to: d.appendingPathComponent(fileName(key)))
        prune(d)
    }

    private static func prune(_ d: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: d, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        if files.count <= maxFiles { return }
        let sorted = files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            return a < b
        }
        for f in sorted.prefix(files.count - maxFiles) {
            try? fm.removeItem(at: f)
        }
    }

    static func clear() async {
        lock.lock()
        defer { lock.unlock() }
        guard let d = root(),
              let files = try? FileManager.default.contentsOfDirectory(
                at: d, includingPropertiesForKeys: nil) else { return }
        for f in files { try? FileManager.default.removeItem(at: f) }
    }
}

// MARK: - Thumbnail cache (memory + disk, downsampled)

/// Bounded in count (600) and age (14 days), resized on disk so a
/// 1280px poster is not decoded again and again at full size.
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()

    private let memory = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var flights: [String: Task<UIImage?, Never>] = [:]
    private let maxObjects = 600
    private let stalePeriod: TimeInterval = 14 * 24 * 3600
    /// Downsample bound (widgets render thumbs at memWidth 720).
    private let maxPixel: CGFloat = 720

    private init() {
        memory.countLimit = maxObjects
    }

    private func dir() -> URL? {
        guard let base = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let d = base.appendingPathComponent("noirThumbs")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func fileURL(_ url: String) -> URL? {
        dir()?.appendingPathComponent(DiskCache.fileName(url) + ".img")
    }

    func image(url: String, referer: String) async -> UIImage? {
        if let hit = memory.object(forKey: url as NSString) { return hit }
        lock.lock()
        if let flight = flights[url] {
            lock.unlock()
            return await flight.value
        }
        let task = Task<UIImage?, Never> { [self] in
            let img = await load(url: url, referer: referer)
            lock.lock()
            flights.removeValue(forKey: url)
            lock.unlock()
            return img
        }
        flights[url] = task
        lock.unlock()
        return await task.value
    }

    private func load(url: String, referer: String) async -> UIImage? {
        // Disk first (age-bounded).
        if let f = fileURL(url),
           let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
           let modified = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < stalePeriod,
           let data = try? Data(contentsOf: f),
           let img = downsample(data) {
            memory.setObject(img, forKey: url as NSString)
            return img
        }
        // Image gate, not the search page gate (Dart
        // CachedNetworkImage likewise bypasses _pageGate). Bounded
        // retry: a stalled host must not hold a black card for the
        // full 15s — 8s, then one retry without the referer (some
        // CDNs 403 the page referer but serve the image bare).
        var data = await Net.getImageBytes(url, referer: referer,
                                           timeout: 8,
                                           maxBytes: 8 * 1024 * 1024)
        if data == nil {
            try? await Task.sleep(nanoseconds: 400_000_000)
            data = await Net.getImageBytes(url, referer: "",
                                           timeout: 8,
                                           maxBytes: 8 * 1024 * 1024)
        }
        guard let data, let img = downsample(data) else { return nil }
        // Store the downsampled JPEG, not the original poster.
        if let f = fileURL(url), let jpeg = img.jpegData(compressionQuality: 0.85) {
            try? jpeg.write(to: f)
            pruneDisk()
        }
        memory.setObject(img, forKey: url as NSString)
        return img
    }

    private func downsample(_ data: Data) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        else { return UIImage(data: data) }
        return UIImage(cgImage: cg)
    }

    private func pruneDisk() {
        guard let d = dir(),
              let files = try? FileManager.default.contentsOfDirectory(
                at: d, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let now = Date()
        var live: [(URL, Date)] = []
        for f in files {
            let modified = (try? f.resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            if now.timeIntervalSince(modified) >= stalePeriod {
                try? FileManager.default.removeItem(at: f)
            } else {
                live.append((f, modified))
            }
        }
        if live.count > maxObjects {
            for (f, _) in live.sorted(by: { $0.1 < $1.1 })
                .prefix(live.count - maxObjects) {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    func clear() async {
        memory.removeAllObjects()
        if let d = dir(),
           let files = try? FileManager.default.contentsOfDirectory(
               at: d, includingPropertiesForKeys: nil) {
            for f in files { try? FileManager.default.removeItem(at: f) }
        }
    }
}
