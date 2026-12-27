import Foundation
import Combine

/// Port of store.dart. Persistence keys and defaults are identical to
/// the Dart version (UserDefaults standing in for SharedPreferences):
///   favorites/history/downloads — JSON string of [VideoItem] (t/u/th/s/r/c/g)
///   searches                    — [String]
///   progress                    — JSON string of {key: fraction}
///   ageConfirmed  (false)       autoplay      (true)
///   autoplayNext  (true)        haptics       (true)
///   themeMode     ("dark")      quality       ("auto")   speed (1.0)
///
/// Dart has no watch-later list; favorites/history/downloads/searches
/// are the only collections, ported with exactly Dart's semantics.
/// Main-thread confined, like Dart's single isolate (UI + Downloads
/// call it on the main thread); deliberately not @MainActor so
/// nonisolated helpers (Haptics) can read settings synchronously.
final class Store: ObservableObject {
    static let shared = Store()
    /// Dart name.
    static var instance: Store { shared }

    private let defaults: UserDefaults
    private var saveWork: DispatchWorkItem?

    @Published var favorites: [VideoItem] = []
    @Published var history: [VideoItem] = []
    @Published var downloads: [VideoItem] = []
    @Published var searches: [String] = []
    /// Not @Published on purpose: Dart's setProgress writes disk without
    /// notifying, so playback ticks never rebuild the UI.
    private(set) var progress: [String: Double] = [:]
    /// Insertion order of `progress` keys (Dart's map is ordered; the
    /// 300-entry cap evicts the oldest key).
    private var progressOrder: [String] = []
    private var favKeys: Set<String> = []

    @Published var ageConfirmed = false
    @Published var autoplay = true
    @Published var autoplayNext = true
    @Published var haptics = true
    @Published var themeMode = "dark" // dark | light | system
    @Published var quality = "auto" // auto | high | low
    @Published var speed = 1.0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    /// Dart `init()`: UserDefaults is synchronous, so loading happens in
    /// `init`; this exists for call-site parity and simply reloads.
    func initialize() { load() }

    private func load() {
        favorites = loadList("favorites")
        favKeys = Set(favorites.map(\.key))
        history = loadList("history")
        downloads = loadList("downloads")
        searches = defaults.stringArray(forKey: "searches") ?? []
        ageConfirmed = defaults.bool(forKey: "ageConfirmed") // default false
        autoplay = defaults.object(forKey: "autoplay") as? Bool ?? true
        autoplayNext = defaults.object(forKey: "autoplayNext") as? Bool ?? true
        haptics = defaults.object(forKey: "haptics") as? Bool ?? true
        themeMode = defaults.string(forKey: "themeMode") ?? "dark"
        quality = defaults.string(forKey: "quality") ?? "auto"
        speed = defaults.object(forKey: "speed") as? Double ?? 1.0
        if let raw = defaults.string(forKey: "progress"),
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: data) {
            progress = decoded
            progressOrder = Array(decoded.keys)
        } else {
            progress = [:]
            progressOrder = []
        }
    }

    private func loadList(_ key: String) -> [VideoItem] {
        guard let raw = defaults.string(forKey: key),
              let data = raw.data(using: .utf8),
              let items = try? JSONDecoder().decode([VideoItem].self, from: data)
        else { return [] }
        // Restored items must re-pass the displayability rule.
        return items.filter(isDisplayableResult)
    }

    /// UI updates now; disk writes are coalesced (a burst of taps = one
    /// write). @Published already notified by the mutation itself.
    private func save() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func flush() {
        let encoder = JSONEncoder()
        func json(_ items: [VideoItem]) -> String {
            guard let data = try? encoder.encode(items) else { return "[]" }
            return String(decoding: data, as: UTF8.self)
        }
        defaults.set(json(favorites), forKey: "favorites")
        defaults.set(json(history), forKey: "history")
        defaults.set(json(downloads), forKey: "downloads")
        defaults.set(searches, forKey: "searches")
        if let data = try? encoder.encode(progress) {
            defaults.set(String(decoding: data, as: UTF8.self), forKey: "progress")
        }
        defaults.set(ageConfirmed, forKey: "ageConfirmed")
        defaults.set(autoplay, forKey: "autoplay")
        defaults.set(autoplayNext, forKey: "autoplayNext")
        defaults.set(haptics, forKey: "haptics")
        defaults.set(themeMode, forKey: "themeMode")
        defaults.set(quality, forKey: "quality")
        defaults.set(speed, forKey: "speed")
    }

    /// Persist immediately, cancelling any pending coalesced write.
    private func saveNow() {
        save()
        saveWork?.cancel()
        saveWork = nil
        flush()
    }

    // MARK: Favorites

    func isFav(_ v: VideoItem) -> Bool { favKeys.contains(v.key) }

    func toggleFav(_ v: VideoItem) {
        if favKeys.remove(v.key) != nil {
            favorites.removeAll { $0.key == v.key }
        } else {
            if v.thumb.trimmingCharacters(in: .whitespaces).isEmpty { return } // never stored
            favKeys.insert(v.key)
            favorites.insert(v, at: 0)
        }
        save()
    }

    /// Delete one favorite (per-item delete in Library).
    func removeFavorite(_ v: VideoItem) {
        guard favKeys.remove(v.key) != nil else { return }
        favorites.removeAll { $0.key == v.key }
        save()
    }

    /// Undo of a per-item removal: put the video back where it was.
    func restore(_ v: VideoItem, at index: Int, favorite: Bool) {
        if favorite {
            guard favKeys.insert(v.key).inserted else { return }
            favorites.insert(v, at: min(index, favorites.count))
        } else {
            guard !history.contains(where: { $0.key == v.key }) else { return }
            history.insert(v, at: min(index, history.count))
        }
        save()
    }

    func clearFavorites() {
        favorites = []
        favKeys = []
        save()
    }

    // MARK: History

    func addHistory(_ v: VideoItem) {
        if v.thumb.trimmingCharacters(in: .whitespaces).isEmpty { return }
        history.removeAll { $0.key == v.key }
        history.insert(v, at: 0)
        if history.count > 100 { history = Array(history.prefix(100)) }
        save()
    }

    /// Delete one history entry (per-item delete in Library).
    func removeHistory(_ v: VideoItem) {
        let before = history.count
        history.removeAll { $0.key == v.key }
        if history.count != before { save() }
    }

    func clearHistory() {
        history = []
        progress = [:]
        progressOrder = []
        save()
    }

    // MARK: Downloads (persisted list; files owned by Downloads)

    func addDownload(_ v: VideoItem) {
        if v.thumb.trimmingCharacters(in: .whitespaces).isEmpty { return }
        downloads.removeAll { $0.key == v.key }
        downloads.insert(v, at: 0)
        save()
    }

    /// Remove a deleted download and persist immediately: the file is
    /// already gone, so killing the app must not resurrect the entry.
    func removeDownload(_ v: VideoItem) {
        let before = downloads.count
        downloads.removeAll { $0.key == v.key }
        if downloads.count == before { return }
        saveNow()
    }

    // MARK: Searches

    func addSearch(_ q: String) {
        let q = q.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return }
        searches.removeAll { $0 == q }
        searches.insert(q, at: 0)
        if searches.count > 20 { searches = Array(searches.prefix(20)) }
        save()
    }

    func removeSearch(_ q: String) {
        let before = searches.count
        searches.removeAll { $0 == q }
        if searches.count != before { save() }
    }

    func clearSearches() {
        searches = []
        save()
    }

    // MARK: Playback progress

    func progressOf(_ v: VideoItem) -> Double { progress[v.key] ?? 0 }

    func setProgress(_ v: VideoItem, _ f: Double) {
        if f <= 0.02 || f >= 0.98 {
            if progress.removeValue(forKey: v.key) == nil { return }
            progressOrder.removeAll { $0 == v.key }
        } else {
            if progress[v.key] == nil { progressOrder.append(v.key) }
            progress[v.key] = f
            if progress.count > 300, let oldest = progressOrder.first {
                progress.removeValue(forKey: oldest)
                progressOrder.removeFirst()
            }
        }
        // No notify: avoid rebuilds (progress is not @Published).
        if let data = try? JSONEncoder().encode(progress) {
            defaults.set(String(decoding: data, as: UTF8.self), forKey: "progress")
        }
    }

    // MARK: Settings

    func setAge() {
        ageConfirmed = true
        saveNow()
    }

    func setAutoplay(_ v: Bool) {
        autoplay = v
        save()
    }

    func setAutoplayNext(_ v: Bool) {
        autoplayNext = v
        save()
    }

    func setHaptics(_ v: Bool) {
        haptics = v
        save()
    }

    func setThemeMode(_ v: String) {
        themeMode = v
        // Persist now, not after the debounce: killing the app right
        // after switching appearance must not resurrect the old mode.
        saveNow()
    }

    func setQuality(_ v: String) {
        quality = v
        save()
    }

    func setSpeed(_ v: Double) {
        speed = v
        save()
    }
}
