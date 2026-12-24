import Foundation
import UIKit
import ImageIO

// Search snapshots use stale-while-revalidate. Thumbnail memory is
// cost-bounded; disk images are downsampled, byte/file capped and aged.
// Cache-size accounting is scoped to the directories Clear Cache deletes.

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

// MARK: - Thumbnail cache (bounded progressive preview + final downsample)

/// Two small ImageIO previews restore early visual feedback without the old
/// unbounded repeated decoding. The final poster is decoded once at cell size.
private final class IncrementalThumbDecoder: @unchecked Sendable {
    private let source = CGImageSourceCreateIncremental(nil)
    private let lock = NSLock()
    private var lastDecodedBytes = 0
    private var updates = 0

    func preview(_ data: Data, maxPixel: Int) -> UIImage? {
        lock.lock()
        defer { lock.unlock() }
        guard updates < kMaxThumbnailProgressUpdates,
              data.count >= lastDecodedBytes + 24 * 1024 else { return nil }
        lastDecodedBytes = data.count
        updates += 1
        CGImageSourceUpdateData(source, data as CFData, false)
        guard CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(240, max(120, maxPixel / 3)),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

typealias ThumbnailPreviewHandler = @MainActor @Sendable (UIImage) -> Void

final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()

    private struct Flight {
        let id: UUID
        let task: Task<UIImage?, Never>
    }

    private let memory = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var flights: [String: Flight] = [:]
    private var subscribers: [String: Set<UUID>] = [:]
    private var previewHandlers: [String: [UUID: ThumbnailPreviewHandler]] = [:]
    private let maxObjects = NOIRResourceBudget.current.isLowMemory ? 64 : 100
    private let memoryCostLimit = NOIRResourceBudget.current.thumbnailMemoryBytes
    private let diskByteLimit = NOIRResourceBudget.current.thumbnailDiskBytes
    private let diskFileLimit = NOIRResourceBudget.current.thumbnailDiskFiles
    private let stalePeriod: TimeInterval = 14 * 24 * 3600
    private let diskPruneLock = NSLock()
    private var lastDiskPruneAt = Date.distantPast
    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memory.countLimit = maxObjects
        memory.totalCostLimit = memoryCostLimit
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: nil) { [weak self] _ in
                self?.memory.removeAllObjects()
            }
        pruneDisk()
        lastDiskPruneAt = Date()
    }

    private func dir() -> URL? {
        guard let base = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let d = base.appendingPathComponent("noirThumbs")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func boundedPixel(_ requested: Int) -> Int {
        min(NOIRResourceBudget.current.thumbnailMaxPixel, max(180, requested))
    }

    private func cacheKey(_ url: String, maxPixel: Int) -> String {
        let bucket = min(NOIRResourceBudget.current.thumbnailMaxPixel,
                         max(180, ((maxPixel + 63) / 64) * 64))
        return "\(url)|px=\(bucket)"
    }

    private func fileURL(_ key: String) -> URL? {
        dir()?.appendingPathComponent(DiskCache.fileName(key) + ".img")
    }

    private func cost(_ image: UIImage) -> Int {
        guard let cg = image.cgImage else {
            return Int(image.size.width * image.size.height * 4)
        }
        return cg.bytesPerRow * cg.height
    }

    private func cache(_ image: UIImage, key: String) {
        memory.setObject(image, forKey: key as NSString, cost: cost(image))
    }

    func image(
        url: String, referer: String, targetMaxPixel: Int = 480,
        priority: TaskPriority = .userInitiated,
        onPreview: ThumbnailPreviewHandler? = nil
    ) async -> UIImage? {
        let pixel = boundedPixel(targetMaxPixel)
        let key = cacheKey(url, maxPixel: pixel)
        if let hit = memory.object(forKey: key as NSString) {
            AppDiagnostics.shared.record("Thumbnail memory cache hit")
            if let onPreview {
                Task { @MainActor in onPreview(hit) }
            }
            return hit
        }

        let subscriber = UUID()
        lock.lock()
        let flight: Flight
        if let existing = flights[key] {
            flight = existing
        } else {
            let id = UUID()
            // A visible card uses userInitiated priority. Speculative prefetches
            // explicitly use utility priority and never jump ahead of the UI.
            let task = Task(priority: priority) { [self] in
                let loaded = await load(url: url, referer: referer,
                                        key: key, targetMaxPixel: pixel)
                lock.lock()
                previewHandlers.removeValue(forKey: key)
                if flights[key]?.id == id { flights.removeValue(forKey: key) }
                lock.unlock()
                return loaded
            }
            flight = Flight(id: id, task: task)
            flights[key] = flight
        }
        subscribers[key, default: []].insert(subscriber)
        if let onPreview { previewHandlers[key, default: [:]][subscriber] = onPreview }
        lock.unlock()

        let result = await withTaskCancellationHandler {
            await flight.task.value
        } onCancel: {
            self.removeSubscriber(subscriber, key: key)
        }
        removeSubscriber(subscriber, key: key)
        return result
    }

    private func removeSubscriber(_ id: UUID, key: String) {
        var cancel: Task<UIImage?, Never>?
        lock.lock()
        if subscribers[key]?.remove(id) != nil {
            previewHandlers[key]?.removeValue(forKey: id)
            if subscribers[key]?.isEmpty == true {
                subscribers.removeValue(forKey: key)
                previewHandlers.removeValue(forKey: key)
                cancel = flights.removeValue(forKey: key)?.task
            }
        }
        lock.unlock()
        cancel?.cancel()
    }

    private func publishPreview(_ image: UIImage, key: String) {
        lock.lock()
        let handlers = previewHandlers[key].map { Array($0.values) } ?? []
        lock.unlock()
        for handler in handlers {
            Task { @MainActor in handler(image) }
        }
    }

    private func load(url: String, referer: String, key: String,
                      targetMaxPixel: Int) async -> UIImage? {
        if let f = fileURL(key),
           let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
           let modified = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < stalePeriod,
           let data = try? Data(contentsOf: f, options: .mappedIfSafe),
           let image = downsample(data, maxPixel: targetMaxPixel) {
            AppDiagnostics.shared.record("Thumbnail disk cache hit")
            cache(image, key: key)
            return image
        }

        AppDiagnostics.shared.record("Thumbnail download started")
        // One bounded retry for transient CDN/Referer failures. Each attempt
        // emits at most two small previews; the final poster is decoded once
        // at the cell's physical-pixel size.
        for attempt in 0..<2 {
            if Task.isCancelled { return nil }
            // A new incremental decoder per network attempt prevents a failed
            // first response from contaminating the retry's image bytes.
            let decoder = IncrementalThumbDecoder()
            let data = await Net.getImageBytes(
                url, referer: attempt == 0 ? referer : "",
                timeout: 4.5, maxBytes: NOIRResourceBudget.current.maxImageBytes,
                onProgress: { [weak self] bytes in
                    // ImageIO work runs away from URLSession's delegate queue;
                    // each attempt can publish no more than two tiny previews.
                    Task.detached(priority: .utility) {
                        guard let preview = decoder.preview(
                            bytes, maxPixel: targetMaxPixel) else { return }
                        self?.publishPreview(preview, key: key)
                    }
                })
            if Task.isCancelled { return nil }
            if let data, let image = downsample(data, maxPixel: targetMaxPixel) {
                if Task.isCancelled { return nil }
                if let file = fileURL(key),
                   let jpeg = autoreleasepool(invoking: {
                       image.jpegData(compressionQuality: 0.80)
                   }) {
                    try? jpeg.write(to: file, options: .atomic)
                    pruneDiskIfNeeded()
                }
                cache(image, key: key)
                AppDiagnostics.shared.record("Thumbnail loaded", details: [
                    "bytes": "\\(data.count)",
                    "pixelLimit": "\\(targetMaxPixel)"
                ])
                return image
            }
            if attempt == 0 {
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
        }
        AppDiagnostics.shared.record("Thumbnail failed")
        return nil
    }

    private func downsample(_ data: Data, maxPixel: Int) -> UIImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                return nil
            }
            let px = CGFloat(boundedPixel(maxPixel))
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: px,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldCache: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        }
    }

    /// Speculative poster prefetch is disabled on low-memory devices. Visible
    /// cells load themselves, so they never queue behind off-screen downloads.
    func prefetch(_ videos: [VideoItem], targetMaxPixel: Int = 480) async {
        let limit = NOIRResourceBudget.current.thumbnailPrefetchCount
        await withTaskGroup(of: Void.self) { group in
            for video in videos.prefix(limit) {
                group.addTask {
                    let ref = video.referer.isEmpty ? video.url : video.referer
                    _ = await self.image(url: video.thumb, referer: ref,
                                         targetMaxPixel: targetMaxPixel,
                                         priority: .utility)
                }
            }
            await group.waitForAll()
        }
    }

    private func pruneDiskIfNeeded() {
        diskPruneLock.lock()
        let now = Date()
        guard now.timeIntervalSince(lastDiskPruneAt) >= 30 else {
            diskPruneLock.unlock()
            return
        }
        lastDiskPruneAt = now
        diskPruneLock.unlock()
        pruneDisk()
    }

    private func pruneDisk() {
        guard let directory = dir(),
              let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
        else { return }
        let now = Date()
        var live: [(url: URL, modified: Date, size: Int64)] = []
        for file in files {
            let values = try? file.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modified = values?.contentModificationDate ?? .distantPast
            let size = Int64(values?.fileSize ?? 0)
            if now.timeIntervalSince(modified) >= stalePeriod {
                try? FileManager.default.removeItem(at: file)
            } else {
                live.append((file, modified, size))
            }
        }
        var bytes = live.reduce(Int64(0)) { $0 + $1.size }
        var count = live.count
        for entry in live.sorted(by: { $0.modified < $1.modified }) {
            if bytes <= diskByteLimit && count <= diskFileLimit { break }
            try? FileManager.default.removeItem(at: entry.url)
            bytes -= entry.size
            count -= 1
        }
    }

    func clear() async {
        lock.lock()
        let tasks = flights.values.map(\.task)
        flights.removeAll()
        subscribers.removeAll()
        previewHandlers.removeAll()
        lock.unlock()
        tasks.forEach { $0.cancel() }
        memory.removeAllObjects()
        if let d = dir(),
           let files = try? FileManager.default.contentsOfDirectory(
               at: d, includingPropertiesForKeys: nil) {
            for f in files { try? FileManager.default.removeItem(at: f) }
        }
    }
}

