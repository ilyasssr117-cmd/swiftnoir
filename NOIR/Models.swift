import Foundation

/// Port of models.dart. Existing Dart keys t/u/th/s/r/c/g are preserved;
/// qq is NOIR's query-scoped Tier-2 confirmation. `score` is never persisted.
struct VideoItem: Codable, Hashable, Identifiable, Sendable {
    let title: String
    let url: String
    let thumb: String
    let seconds: Int // duration, always > 0 for search results
    var referer: String = ""
    var score: Int = 0
    /// Channel / performer / model name(s) from the search card, when the
    /// source exposes them ("" when it does not). Smart-search signal:
    /// a performer can be in the video without being in the title.
    var channel: String = ""
    /// Tag / category names from the search card, space-joined.
    var tags: String = ""
    /// Normalized exact query that produced this card from a clean response
    /// with page-level term evidence. Empty means the card has no source-level
    /// query confirmation. Binding the marker to the query prevents a cached
    /// generic card from being admitted for a different search.
    var sourceQueryConfirmation: String = ""
    /// Stable identity for one extracted source/page/card occurrence.
    /// A UUID protects synthetic/legacy records until a source slot is assigned.
    var occurrenceID: String = UUID().uuidString

    var id: String { occurrenceID.isEmpty ? key : occurrenceID }

    init(title: String, url: String, thumb: String, seconds: Int,
         referer: String = "", score: Int = 0,
         channel: String = "", tags: String = "",
         sourceQueryConfirmation: String = "", occurrenceID: String = "") {
        self.title = title
        self.url = url
        self.thumb = thumb
        self.seconds = seconds
        self.referer = referer
        self.score = score
        self.channel = channel
        self.tags = tags
        self.sourceQueryConfirmation = sourceQueryConfirmation
        self.occurrenceID = occurrenceID.isEmpty ? UUID().uuidString : occurrenceID
    }

    func withScore(_ s: Int) -> VideoItem {
        VideoItem(title: title, url: url, thumb: thumb, seconds: seconds,
                  referer: referer, score: s, channel: channel, tags: tags,
                  sourceQueryConfirmation: sourceQueryConfirmation,
                  occurrenceID: occurrenceID)
    }

    func withSourceQueryConfirmation(_ queryKey: String) -> VideoItem {
        VideoItem(title: title, url: url, thumb: thumb, seconds: seconds,
                  referer: referer, score: score, channel: channel, tags: tags,
                  sourceQueryConfirmation: queryKey,
                  occurrenceID: occurrenceID)
    }

    func withOccurrenceID(_ id: String) -> VideoItem {
        VideoItem(title: title, url: url, thumb: thumb, seconds: seconds,
                  referer: referer, score: score, channel: channel, tags: tags,
                  sourceQueryConfirmation: sourceQueryConfirmation,
                  occurrenceID: id)
    }
    /// Dart name.
    func copyWith(score: Int? = nil) -> VideoItem { withScore(score ?? self.score) }

    var durationText: String {
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        let mm = h > 0 ? String(format: "%02d", m) : "\(m)"
        return "\(h > 0 ? "\(h):" : "")\(mm):\(String(format: "%02d", s))"
    }
    /// Dart name.
    var duration: String { durationText }

    /// Preserve query parameters: they may distinguish separate video IDs.
    var key: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Unicode-aware normalized title (Arabic/accented titles must not
    /// collapse to an empty dedupe key).
    var titleKey: String {
        title.lowercased()
            .replacingOccurrences(of: "[^\\p{L}\\p{N}]+", with: " ",
                                  options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: Codable (t/u/th/s/r/c/g, with Dart fromJson fallbacks)

    private enum CodingKeys: String, CodingKey {
        case t, u, th, s, r, c, g, qq, oid
        case title, url, thumb, duration, referer, channel, tags
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(title, forKey: .t)
        try c.encode(url, forKey: .u)
        try c.encode(thumb, forKey: .th)
        try c.encode(seconds, forKey: .s)
        try c.encode(referer, forKey: .r)
        try c.encode(channel, forKey: .c)
        try c.encode(tags, forKey: .g)
        if !sourceQueryConfirmation.isEmpty {
            try c.encode(sourceQueryConfirmation, forKey: .qq)
        }
        if !occurrenceID.isEmpty {
            try c.encode(occurrenceID, forKey: .oid)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func str(_ keys: [CodingKeys]) -> String {
            for k in keys {
                if let v = (try? c.decodeIfPresent(String.self, forKey: k)) ?? nil {
                    return v
                }
                if let v = (try? c.decodeIfPresent(Double.self, forKey: k)) ?? nil {
                    return "\(v)"
                }
            }
            return ""
        }
        title = str([.t, .title])
        url = str([.u, .url])
        thumb = str([.th, .thumb])
        if let v = (try? c.decodeIfPresent(Double.self, forKey: .s)) ?? nil {
            seconds = Int(v)
        } else {
            seconds = parseDuration(str([.duration]))
        }
        referer = str([.r, .referer])
        channel = str([.c, .channel])
        tags = str([.g, .tags])
        sourceQueryConfirmation = str([.qq])
        let storedOccurrenceID = str([.oid])
        occurrenceID = storedOccurrenceID.isEmpty
            ? UUID().uuidString : storedOccurrenceID
        score = 0
    }
}

/// The one displayability rule, shared by fresh parsing, disk cache,
/// Store restoration and seed preparation: real URL, real thumbnail,
/// duration >= 30s. Restored items must re-pass it (a cache written by
/// an older build, or a missing duration defaulting to 0, must not
/// resurrect sub-30s results after restart).
func isDisplayableResult(_ v: VideoItem) -> Bool {
    !v.url.trimmingCharacters(in: .whitespaces).isEmpty
        && !v.thumb.trimmingCharacters(in: .whitespaces).isEmpty
        && v.seconds >= 30
}

/// "12:46" / "1:02:03" / "25 min" / "25" (minutes) -> seconds, 0 if unknown.
func parseDuration(_ raw: String) -> Int {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if t.isEmpty { return 0 }
    if let m = rxFirst(#"(\d{1,2}):([0-5]\d)(?::([0-5]\d))?"#, t),
       let a = Int(m[1] ?? ""), let b = Int(m[2] ?? "") {
        if let c = m[3], let ci = Int(c) { return a * 3600 + b * 60 + ci }
        return a * 60 + b
    }
    if let m = rxFirst(#"(\d+)\s*h(?:ours?|rs?)?\s*(\d+)\s*m"#, t),
       let a = Int(m[1] ?? ""), let b = Int(m[2] ?? "") {
        return a * 3600 + b * 60
    }
    if let m = rxFirst(#"(\d+(?:\.\d+)?)\s*(?:min|mins|minutes)\b"#, t),
       let v = Double(m[1] ?? "") {
        return Int((v * 60).rounded())
    }
    if let plain = Double(t), plain > 0 {
        return Int((plain * 60).rounded()) // bare number = minutes
    }
    return 0
}

// MARK: - Shared regex helpers (internal; used by Search/Streams)

/// Drain Foundation temporaries now instead of when the thread next idles.
@inline(__always)
func noirPool<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(ObjectiveC)
    return try autoreleasepool(invoking: body)
    #else
    return try body()
    #endif
}

/// Compile each pattern once. NSRegularExpression is thread-safe.
private let rxCacheLock = NSLock()
private var rxCache: [String: NSRegularExpression] = [:]
func noirRegex(_ pattern: String,
               _ options: NSRegularExpression.Options = []) -> NSRegularExpression? {
    let key = "\(options.rawValue)|\(pattern)"
    rxCacheLock.lock(); defer { rxCacheLock.unlock() }
    if let hit = rxCache[key] { return hit }
    guard let re = try? NSRegularExpression(pattern: pattern, options: options)
    else { return nil }
    if rxCache.count >= 128 { rxCache.removeAll() } // hard cap
    rxCache[key] = re
    return re
}

/// All matches as capture-group arrays (index 0 = whole match, nil = absent).
func rxMatches(_ pattern: String, _ s: String,
               options: NSRegularExpression.Options = []) -> [[String?]] {
    guard let re = noirRegex(pattern, options) else { return [] }
    let ns = s as NSString
    return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
        (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }
}

func rxFirst(_ pattern: String, _ s: String,
             options: NSRegularExpression.Options = []) -> [String?]? {
    rxMatches(pattern, s, options: options).first
}

func rxHas(_ pattern: String, _ s: String,
           options: NSRegularExpression.Options = []) -> Bool {
    rxFirst(pattern, s, options: options) != nil
}

/// Dart String.replaceAll(RegExp) with a literal replacement.
func rxReplace(_ pattern: String, _ s: String, _ replacement: String,
               options: NSRegularExpression.Options = []) -> String {
    guard let re = noirRegex(pattern, options) else { return s }
    return re.stringByReplacingMatches(
        in: s, range: NSRange(location: 0, length: (s as NSString).length),
        withTemplate: NSRegularExpression.escapedTemplate(for: replacement))
}

/// Host of a URL string, lowercased ("" when unparseable). Dart:
/// Uri.tryParse(url)?.host.toLowerCase() ?? ''.
func hostOf(_ url: String) -> String {
    URLComponents(string: url)?.host?.lowercased() ?? ""
}

/// Dart Uri.resolve for the cases the engine uses (absolute path,
/// relative path, protocol-relative already handled by callers).
func resolveUrl(_ base: String, _ ref: String) -> String? {
    guard let b = URL(string: base) else { return nil }
    return URL(string: ref, relativeTo: b)?.absoluteURL.absoluteString
}

/// Dart Uri.origin: scheme://host[:port].
func originOf(_ url: String) -> String? {
    guard let c = URLComponents(string: url), let scheme = c.scheme,
          let host = c.host, !host.isEmpty else { return nil }
    if let port = c.port { return "\(scheme)://\(host):\(port)" }
    return "\(scheme)://\(host)"
}

/// Percent-decode like Dart Uri.decodeComponent (throws -> nil here).
/// '+' is NOT a space in decodeComponent.
func percentDecode(_ s: String) -> String? {
    s.removingPercentEncoding
}
