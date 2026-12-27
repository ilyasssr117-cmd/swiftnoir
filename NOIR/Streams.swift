import Foundation
import CommonCrypto
import WebKit
import Darwin

// Port of streams.dart. Extraction does NOT use a webview in Dart
// (checked: webview_flutter appears only in watch.dart for embed
// playback). WKWebView equivalent for that embed path is
// Streams.makeEmbedWebView below; extraction stays HTTP + regex +
// per-site methods, exactly as Dart.

/// One playable candidate. [group] identifies the same video across
/// qualities; [label] is the quality shown in the menu. [referer] is
/// the Referer this candidate's CDN demands ("" = the watch page);
/// [hls] forces the HLS hint for extension-less playlists and
/// disguised segments; [progressive] marks an mp4 behind a URL
/// AVPlayer cannot sniff (.php endpoint, no extension).
struct StreamCandidate: Hashable, Sendable {
    let url: String
    let group: String
    let label: String
    let rank: Int // lower = more trusted source field
    var referer: String = ""
    var hls: Bool = false
    var progressive: Bool = false

    init(_ url: String, _ group: String, _ label: String, _ rank: Int,
         referer: String = "", hls: Bool = false, progressive: Bool = false) {
        self.url = url
        self.group = group
        self.label = label
        self.rank = rank
        self.referer = referer
        self.hls = hls
        self.progressive = progressive
    }

    func copyWith(referer: String? = nil, hls: Bool? = nil,
                  progressive: Bool? = nil, rank: Int? = nil) -> StreamCandidate {
        StreamCandidate(url, group, label, rank ?? self.rank,
                        referer: referer ?? self.referer,
                        hls: hls ?? self.hls,
                        progressive: progressive ?? self.progressive)
    }
}

struct Resolved: Sendable {
    let candidates: [StreamCandidate] // best group first, quality sorted
    let embed: String?
    /// How long candidates may be cached. Short-token sources set low.
    var ttl: TimeInterval = 480
    init(_ candidates: [StreamCandidate], _ embed: String?,
         ttl: TimeInterval = 480) {
        self.candidates = candidates
        self.embed = embed
        self.ttl = ttl
    }
}

enum StreamFormat { case unknown, hls, progressive }

/// Format from evidence, not the URL: probe content-type and magic
/// bytes first, extension only as a last hint.
func detectStreamFormat(url: String, contentType: String = "",
                        head: [UInt8] = []) -> StreamFormat {
    let type = contentType.lowercased()
    let text = head.isEmpty ? ""
        : String(decoding: head.prefix(16).filter { $0 < 128 }, as: UTF8.self)
    if type.contains("mpegurl") || text.hasPrefix("#EXTM3U") { return .hls }
    let ftyp = head.count >= 8 && Array(head[4..<8]) == Array("ftyp".utf8)
    if ftyp || type.hasPrefix("video/") { return .progressive }
    let l = String(url.lowercased().split(separator: "?").first ?? "")
    if l.hasSuffix(".m3u8") { return .hls }
    if l.hasSuffix(".mp4") || l.hasSuffix(".webm") || l.hasSuffix(".mov") {
        return .progressive
    }
    // remote_control.php?file=..._720.mp4 — the mp4 lives in the query.
    if url.lowercased().contains(".mp4") { return .progressive }
    return .unknown
}

/// Per-source extraction profiles (46, one per source). Each site
/// uses its own mechanism first; generic mining is only the fallback.
///  - kvs: flashvars video_alt_url / get_file (session cookie required)
///  - mediaDefinitions: videoUrl is a JSON endpoint listing qualities
///  - setVideoUrl: player setter calls
///  - contentUrl: JSON-LD contentUrl
///  - fileSrc: JW/file: config
///  - rawHls: mined .m3u8 playlist
///  - dedicated profiles below have per-site extractors.
let kSourceProfiles: [String: String] = [
    "enwww.ifuqyou.com": "kvs",
    "watchporn.to": "kvs",
    "www.porngo.com": "kvs",
    "www.porntrex.com": "kvs",
    "www.whoreshub.com": "kvs",
    "x-fetish.tube": "kvs",
    "findhername.net": "kvs",
    "hornyfans.to": "kvs",
    "hornyfap.tv": "kvs",
    "leak.xxx": "kvs",
    "pimpbunny.com": "rawHls",
    "porn4fans.com": "kvs",
    "porndd.com": "kvs",
    "shareanynudes.com": "kvs",
    "sheeshfans.com": "kvs",
    "thothd.com": "kvs",
    "tsthots.com": "kvs",
    "ultrathots.com": "kvs",
    "viralxxxporn.com": "kvs",
    "www.3movs.com": "kvs",
    "x-tg.tube": "kvs",
    "xxthots.com": "kvs",
    "www.redtube.com": "mediaDefinitions",
    "www.youporn.com": "mediaDefinitions",
    "www.tube8.com": "mediaDefinitions",
    "www.xnxx.com": "setVideoUrl",
    "gotanynudes.com": "contentUrl",
    "thotslife.com": "contentUrl",
    "www.tnaflix.com": "fileSrc",
    "thotflix.com": "fileSrc",
    "xxbrits.com": "kvs",
    "porntn.com": "porntnDoorway",
    "www.eporner.com": "epornerXhr",
    "fullporner.com": "fullpornerPlayer",
    "thotchicks.com": "thotplayAes",
    "www.youjizz.com": "dataEncodings",
    "hornyleak.tv": "hdplayerChain",
    "influencersgonewild.com": "fluidMp4",
    "leakporner.com": "kauEmbed",
    "leakslove.com": "lplaygoPacked",
    "pornone.com": "pornoneVid2",
    "www.fpo.xxx": "kvsFlashvars",
    "www.thepornbang.com": "kvsFlashvars",
    "allpornstream.com": "apsMirrors",
    "feettube.net": "xtremestream",
    "x-x-x.tube": "kvs",]

/// Profiles with a dedicated per-site extractor. A dedicated failure
/// must NOT silently degrade into generic mining: it returns no
/// candidates (embed only) and is logged.
let kDedicatedProfiles: Set<String> = [
    "epornerXhr", "fullpornerPlayer", "thotplayAes", "dataEncodings",
    "hdplayerChain", "fluidMp4", "kauEmbed", "porntnDoorway",
    "lplaygoPacked", "pornoneVid2", "kvsFlashvars", "apsMirrors",
    "xtremestream",
]

/// The extraction profile that drives dispatch for [host]
/// (www/enmob/tv subdomain variants of a registered host included).
func profileForHost(_ host: String) -> String? {
    let h = host.lowercased()
    if let exact = kSourceProfiles[h] { return exact }
    for (key, value) in kSourceProfiles {
        let core = rxReplace(#"^(www|enwww|enmob|tv)\."#, key, "")
        if h == core || h.hasSuffix(".\(core)") { return value }
    }
    return nil
}

// MARK: - Crypto (CommonCrypto)

func md5Bytes(_ data: [UInt8]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
    data.withUnsafeBufferPointer { buf in
        _ = CC_MD5(buf.baseAddress, CC_LONG(data.count), &out)
    }
    return out
}

func sha256Bytes(_ data: [UInt8]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBufferPointer { buf in
        _ = CC_SHA256(buf.baseAddress, CC_LONG(data.count), &out)
    }
    return out
}

/// AES-CBC decrypt with PKCS7 padding (Dart encrypt package default).
func aesCBCDecrypt(data: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8]? {
    var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
    var outLen = 0
    let status = data.withUnsafeBufferPointer { d in
        key.withUnsafeBufferPointer { k in
            iv.withUnsafeBufferPointer { v in
                CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        k.baseAddress, key.count, v.baseAddress,
                        d.baseAddress, data.count,
                        &out, out.count, &outLen)
            }
        }
    }
    guard status == kCCSuccess else { return nil }
    return Array(out.prefix(outLen))
}

// MARK: - Streams

/// Strongest extraction:
/// 1. Known player fields first, generic URL mining last.
/// 2. Ad / preview / trailer domains and paths rejected outright.
/// 3. Candidates grouped by same-video identity so quality switching
///    can never jump to a different video.
/// 4. Range probe: content-type + size validated, tiny files (ads)
///    rejected against the expected duration.
/// 5. Embed only when every direct candidate fails.
enum Streams {
    private static let lock = NSLock()
    private static var cache: [String: (r: Resolved, at: Date)] = [:]
    private static var cacheOrder: [String] = []
    private static var gens: [String: Int] = [:]
    private static var flight: [String: Task<Resolved, Never>] = [:]
    private static var rootWarmup: [String: Date] = [:]
    private static let prefetchGate = AsyncGate(2)

    /// Forget a resolved page. Also bumps the page generation: an
    /// in-flight resolve from before invalidation is neither joined
    /// by new callers nor allowed to repopulate the cache.
    static func invalidate(_ pageUrl: String) {
        lock.lock()
        gens[pageUrl] = (gens[pageUrl] ?? 0) + 1
        cache.removeValue(forKey: pageUrl)
        cacheOrder.removeAll { $0 == pageUrl }
        flight.removeValue(forKey: pageUrl)
        lock.unlock()
        Net.clearProbeCache()
    }

    static let adTokens: [String] = [
        "preroll", "pre-roll", "vast", "vpaid", "banner", "promo",
        "trailer", "preview", "teaser", "sample", "exoclick",
        "trafficjunky", "juicyads", "popads", "popunder", "clickadu",
        "hilltopads", "adsterra", "propeller", "doubleclick",
        "googlesyndication", "adserver", "ads.", "/ads/", "_ad.",
        "/ad/", "adnetwork", "ero-advertising", "realsrv",
        "tsyndicate", "avads", "adxpansion", "trafficstars",
        "plugrush", "adnium", "poster", "screenshot", "/thumbs/",
        "thumb_", "_thumb.",
    ]

    static func isAd(_ u: String) -> Bool {
        let l = u.lowercased()
        return adTokens.contains { l.contains($0) }
    }

    static func label(_ u: String) -> String {
        let l = u.lowercased()
        for q in ["2160", "1440", "1080", "720", "540", "480", "360", "240"] {
            if l.contains(q) { return "\(q)p" }
        }
        if l.contains("_hq") || l.contains("high") || l.contains("hd") {
            return "HD"
        }
        if l.contains("_lq") || l.contains("low") || l.contains("sd") {
            return "SD"
        }
        if l.contains(".m3u8") { return "Auto" }
        return "Original"
    }

    static func qualityScore(_ u: String) -> Int {
        let l = u.lowercased()
        var s = 0
        if l.contains("2160") { s += 60 }
        if l.contains("1080") { s += 50 }
        if l.contains("720") { s += 40 }
        if l.contains("480") { s += 20 }
        if l.contains("hd") || l.contains("_hq") || l.contains("high") { s += 15 }
        if l.contains("360") || l.contains("240") || l.contains("low") { s -= 20 }
        if l.contains(".mp4") { s += 10 }
        if l.contains(".m3u8") { s += 5 }
        return s
    }

    /// Same-video identity: strip quality tokens, extension and query.
    static func groupKey(_ u: String) -> String {
        var s = String(u.lowercased().split(separator: "?").first ?? "")
        s = rxReplace(#"\.(mp4|m3u8|webm)$"#, s, "")
        s = rxReplace(#"[-_./](2160|1440|1080|720|540|480|360|240)p?"#, s, "")
        s = rxReplace(#"[-_](hq|lq|hd|sd|high|low|orig|original)"#, s, "")
        return s
    }

    static func extract(html rawHtml: String, pageUrl: String) -> [StreamCandidate] {
        // JSON-escaped pages hide every URL behind \/ and \u0026.
        let html = rawHtml
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "\\u003d", with: "=")
        var found: [String: Int] = [:] // url -> best (lowest) rank
        func add(_ raw: String?, _ rank: Int) {
            guard let raw, !raw.isEmpty else { return }
            var s = raw.replacingOccurrences(of: "\\/", with: "/")
                .replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespaces)
            // download=true variants serve an attachment/placeholder.
            s = rxReplace(#"[?&]download=true"#, s, "")
            s = rxReplace(#"[?&]download_filename=[^&]*"#, s, "")
            if s.hasPrefix("//") { s = "https:" + s }
            if s.hasPrefix("/") {
                guard let r = resolveUrl(pageUrl, s) else { return }
                s = r
            }
            if !s.hasPrefix("http") || isAd(s) { return }
            let l = s.lowercased()
            // Image candidates are never streams.
            if rxHas(#"\.(jpg|jpeg|png|gif|webp|svg)(\?|$)"#,
                     String(l.split(separator: "#").first ?? "")) { return }
            // Trusted player fields (rank <= 1) may carry
            // extension-less token URLs; generic mining must show an
            // extension. Probing still validates either way.
            if rank >= 2 && !l.contains(".mp4") && !l.contains(".m3u8")
                && !l.contains(".webm") && !l.contains("get_file") { return }
            if let old = found[s] {
                if rank < old { found[s] = rank }
            } else {
                found[s] = rank
            }
        }

        // Ranked patterns: trusted player fields first.
        let patterns: [(String, Int)] = [
            (#"setVideoUrl(?:High|Low|HLS)\s*\(\s*['"]([^'"]+)['"]"#, 0),
            (#"(?:video_alt_url|video_url|alt_url)\s*[:=]\s*['"]([^'"]+)['"]"#, 0),
            (#"['"](https?://[^'"]*get_file[^'"]*)['"]"#, 1),
            (#"<meta[^>]+property=["']og:video(?::url)?["'][^>]+content=["']([^"']+)["']"#, 1),
            (#"<meta[^>]+name=["']twitter:player:stream["'][^>]+content=["']([^"']+)["']"#, 1),
            (#""contentUrl"\s*:\s*"([^"]+)""#, 1),
            (#""(?:videoUrl|video_url|streamUrl|stream_url|hlsUrl|mp4Url)"\s*:\s*"([^"]+)""#, 1),
            (#"(?:file|src|source|url)\s*[:=]\s*['"](https?://[^'"]+\.(?:mp4|m3u8|webm)(?:\?[^'"]*)?)['"]"#, 2),
            (#"<(?:video|source)[^>]+src=["']([^"']+)["']"#, 2),
            (#"data-(?:src|video|file|stream)=["']([^"']+\.(?:mp4|m3u8)[^"']*)["']"#, 2),
            (#"(https?://[^\s"'<>]+\.(?:mp4|m3u8)(?:\?[^\s"'<>]*)?)"#, 3),
        ]
        for (p, rank) in patterns {
            for m in rxMatches(p, html) { add(m[1], rank) }
        }
        // Base64-hidden URLs.
        for m in rxMatches(#"['"]([A-Za-z0-9+/=]{40,})['"]"#, html) {
            guard let g = m[1], let data = Data(base64Encoded: g),
                  let dec = String(data: data, encoding: .utf8),
                  dec.hasPrefix("http") else { continue }
            add(dec, 2)
        }
        // Percent-encoded URLs.
        for m in rxMatches(#"(https%3A%2F%2F[^\s]+)"#, html) {
            guard let g = m[1], let dec = percentDecode(g) else { continue }
            add(dec, 3)
        }

        return found.map { (url, rank) in
            StreamCandidate(url, groupKey(url), label(url), rank,
                            hls: detectStreamFormat(url: url) == .hls,
                            progressive: detectStreamFormat(url: url) == .progressive)
        }.sorted { a, b in
            a.rank != b.rank ? a.rank < b.rank
                : qualityScore(b.url) < qualityScore(a.url)
        }
    }

    static func embedGuess(_ pageUrl: String) -> String? {
        let host = hostOf(pageUrl)
        if host.isEmpty && URL(string: pageUrl) == nil { return nil }
        if host.contains("xvideos") {
            if let id = rxFirst(#"video\.([a-z0-9]+)"#, pageUrl)?[1] {
                return "https://www.xvideos.com/embedframe/\(id)"
            }
        }
        if host.contains("pornhub") {
            if let k = URLComponents(string: pageUrl)?.queryItems?
                .first(where: { $0.name == "viewkey" })?.value {
                return "https://www.pornhub.com/embed/\(k)"
            }
        }
        if host.contains("x-fetish") {
            if let id = rxFirst(#"/video/(\d+)"#, pageUrl)?[1] {
                return "https://x-fetish.tube/embed/\(id)/"
            }
        }
        if host.contains("eporner") {
            if let id = rxFirst(#"video-([A-Za-z0-9]+)"#, pageUrl)?[1] {
                return "https://www.eporner.com/embed/\(id)/"
            }
        }
        if host.contains("redtube") {
            let path = URLComponents(string: pageUrl)?.path ?? ""
            if let id = rxFirst(#"/(\d+)"#, path)?[1] {
                return "https://embed.redtube.com/?id=\(id)"
            }
        }
        return nil
    }

    // MARK: Resolve

    static func resolve(pageUrl: String, expectedSeconds: Int = 0) async -> Resolved {
        await resolve(pageUrl, expectedSeconds: expectedSeconds)
    }

    /// Warm the existing single-flight resolver for the first likely taps.
    /// The same cache is consumed by WatchView on tap, so a completed warmup
    /// avoids a second extraction/probe pass.
    static func prefetch(_ videos: [VideoItem]) async {
        await withTaskGroup(of: Void.self) { group in
            for video in videos.prefix(2) {
                group.addTask {
                    guard await prefetchGate.acquire() else { return }
                    defer { prefetchGate.release() }
                    guard !Task.isCancelled else { return }
                    _ = await resolve(video.url, expectedSeconds: video.seconds)
                }
            }
            await group.waitForAll()
        }
    }

    /// Resolve + validate. [expectedSeconds] rejects ad-sized files.
    /// One in-flight resolve per page AND generation.
    static func resolve(_ pageUrl: String, expectedSeconds: Int = 0) async -> Resolved {
        lock.lock()
        if let existing = flight[pageUrl] {
            lock.unlock()
            return await existing.value
        }
        let gen = gens[pageUrl] ?? 0
        let task = Task<Resolved, Never> {
            let r = await resolveCached(pageUrl, expectedSeconds: expectedSeconds,
                                        gen: gen)
            lock.lock()
            // Only clear our own flight (a post-invalidate caller may
            // have installed a newer one).
            if (gens[pageUrl] ?? 0) == gen { flight.removeValue(forKey: pageUrl) }
            lock.unlock()
            return r
        }
        flight[pageUrl] = task
        lock.unlock()
        return await task.value
    }

    private static func resolveCached(_ pageUrl: String, expectedSeconds: Int,
                                      gen: Int) async -> Resolved {
        lock.lock()
        if let hit = cache[pageUrl],
           Date().timeIntervalSince(hit.at) < hit.r.ttl {
            cacheOrder.removeAll { $0 == pageUrl }
            cacheOrder.append(pageUrl) // most recently used
            lock.unlock()
            return hit.r
        }
        lock.unlock()
        let res = await resolveInternal(pageUrl, expectedSeconds: expectedSeconds)
        lock.lock()
        if !res.candidates.isEmpty && gen == (gens[pageUrl] ?? 0) {
            if cache[pageUrl] == nil { cacheOrder.append(pageUrl) }
            cache[pageUrl] = (res, Date())
            while cacheOrder.count > 20 {
                cache.removeValue(forKey: cacheOrder.removeFirst())
            }
        }
        lock.unlock()
        return res
    }

    private static func resolveInternal(_ pageUrl: String,
                                        expectedSeconds: Int) async -> Resolved {
        let embed = embedGuess(pageUrl)
        // Per-site verified methods first; generic mining is the fallback.
        if let site = await resolveSite(pageUrl), !site.candidates.isEmpty {
            let valid = await probeBatch(Array(site.candidates.prefix(4)),
                                         pageUrl: pageUrl,
                                         expectedSeconds: expectedSeconds)
            // Strict CDNs must not erase a verified extraction:
            // unprobed trusted candidates still go to the player.
            let pool = valid.isEmpty ? site.candidates : valid
            var seen = Set<String>()
            let same = pool.filter { seen.insert($0.label).inserted }
            return Resolved(same, embed, ttl: site.ttl)
        }
        let profile = profileForHost(hostOf(pageUrl))
        if let profile, kDedicatedProfiles.contains(profile) {
            // Dedicated extractor produced nothing: do not guess.
            // Stage name stays generic — profile ids embed source names
            // and this string is shown in Diagnostics.
            Diag.note("streams.dedicatedEmpty",
                      NSError(domain: "streams", code: 1))
            return Resolved([], embed)
        }
        var candidates: [StreamCandidate] = []
        // KVS tube family: visit the site root FIRST so the account
        // token cookie is set, then the video page; without that
        // order get_file 403s even with cookies. Warmup once per
        // host per 10 min.
        let pageHost = hostOf(pageUrl)
        if pageHost == "x-fetish.tube" || pageHost == "x-tg.tube"
            || pageHost == "x-x-x.tube" {
            if let origin = originOf(pageUrl) {
                lock.lock()
                let warmed = rootWarmup[pageHost]
                let needWarm = warmed == nil
                    || Date().timeIntervalSince(warmed!) > 600
                if needWarm { rootWarmup[pageHost] = Date() }
                lock.unlock()
                if needWarm {
                    _ = await Net.get("\(origin)/", referer: "\(origin)/",
                                      timeout: 8)
                }
            }
        }
        if let r = await Net.get(pageUrl, referer: pageUrl, timeout: 10) {
            candidates = await Task.detached(priority: .userInitiated) {
                extract(html: r.body, pageUrl: pageUrl)
            }.value
        }
        if candidates.isEmpty, let embed {
            if let er = await Net.get(embed, referer: pageUrl, timeout: 8) {
                candidates = await Task.detached(priority: .userInitiated) {
                    extract(html: er.body, pageUrl: embed)
                }.value
            }
        }
        candidates = await expandJsonEndpoints(candidates, pageUrl: pageUrl)
        // Shared-profile dispatch: prefer candidates from the
        // profile's own verified field; only if none exist keep the
        // wider pool (logged).
        if let profile, !candidates.isEmpty {
            func fromProfile(_ c: StreamCandidate) -> Bool {
                switch profile {
                case "setVideoUrl": return c.rank == 0
                case "kvs", "mediaDefinitions", "contentUrl": return c.rank <= 1
                case "fileSrc": return c.rank <= 2
                case "rawHls": return c.hls
                default: return true
                }
            }
            let own = candidates.filter(fromProfile)
            if !own.isEmpty {
                candidates = own
            } else {
                Diag.note("streams.profileFieldMissing",
                          NSError(domain: "streams", code: 1))
            }
        }
        if candidates.isEmpty { return Resolved([], embed) }

        // Probe in batches; a second batch runs only if the first
        // found none (poster/preview candidates can fill batch one).
        var top = Array(candidates.prefix(4))
        var valid = await probeBatch(top, pageUrl: pageUrl,
                                     expectedSeconds: expectedSeconds)
        var off = 4
        while valid.isEmpty && off < 16 && off < candidates.count {
            let more = Array(candidates[off..<min(off + 4, candidates.count)])
            valid = await probeBatch(more, pageUrl: pageUrl,
                                     expectedSeconds: expectedSeconds)
            if !valid.isEmpty { top = more }
            off += 4
        }
        // If probing killed everything (strict CDN), fall back to
        // unprobed trusted-rank candidates rather than nothing.
        let pool = valid.isEmpty ? top.filter { $0.rank <= 1 } : valid
        if pool.isEmpty { return Resolved([], embed) }

        // Best group first (qualities sorted, one per label), other
        // groups after as failure fallback only.
        let bestGroup = pool[0].group
        var same = pool.filter { $0.group == bestGroup }
            .sorted { qualityScore($0.url) > qualityScore($1.url) }
        var seen = Set<String>()
        same = same.filter { seen.insert($0.label).inserted }
        let rest = pool.filter { $0.group != bestGroup }
        return Resolved(same + rest, embed)
    }

    /// mediaDefinitions sites: the trusted videoUrl is a JSON
    /// endpoint returning [{quality, videoUrl}...]. Fetch it and
    /// mine the real stream URLs.
    private static func expandJsonEndpoints(_ candidates: [StreamCandidate],
                                            pageUrl: String) async -> [StreamCandidate] {
        let endpoints = candidates.filter {
            $0.rank <= 1
                && !$0.url.lowercased().contains(".mp4")
                && !$0.url.lowercased().contains(".m3u8")
                && !$0.url.lowercased().contains("get_file")
        }.prefix(2)
        if endpoints.isEmpty { return candidates }
        var expanded: [StreamCandidate] = []
        for e in endpoints {
            guard let r = await Net.get(e.url, referer: pageUrl, timeout: 8)
            else { continue }
            for c in extract(html: r.body, pageUrl: pageUrl) {
                expanded.append(StreamCandidate(c.url, c.group, c.label, 0))
            }
        }
        if expanded.isEmpty { return candidates }
        var seen = Set<String>()
        return expanded.filter { seen.insert($0.url).inserted }
            + candidates.filter { seen.insert($0.url).inserted }
    }

    private static func resolveSite(_ pageUrl: String) async -> Resolved? {
        let profile = profileForHost(hostOf(pageUrl))
        switch profile {
        case "epornerXhr": return await eporner(pageUrl)
        case "fullpornerPlayer": return await fullporner(pageUrl)
        case "thotplayAes": return await thotchicks(pageUrl)
        case "dataEncodings": return await youjizz(pageUrl)
        case "hdplayerChain": return await hornyleak(pageUrl)
        case "fluidMp4": return await influencers(pageUrl)
        case "kauEmbed": return await leakporner(pageUrl)
        case "porntnDoorway": return await porntn(pageUrl)
        case "lplaygoPacked": return await leakslove(pageUrl)
        case "pornoneVid2": return await pornone(pageUrl)
        case "kvsFlashvars": return await kvsFlashvars(pageUrl)
        case "apsMirrors": return await allPornStream(pageUrl)
        case "xtremestream": return await feettube(pageUrl)
        default: return nil // shared profile: field-ranked extraction
        }
    }

    static func heightOf(_ label: String) -> Int {
        Int(rxFirst(#"(\d+)"#, label)?[1] ?? "") ?? 0
    }

    static func sortedByHeight(_ list: [StreamCandidate]) -> [StreamCandidate] {
        list.sorted { heightOf($0.label) > heightOf($1.label) }
    }

    // ---- Per-site verified methods ----

    /// eporner: page hash (32 hex) -> 4x8 hex chunks -> base36
    /// joined -> /xhr/video/{id}?hash=... -> sources.mp4/hls.
    static func epornerDerivedHash(_ h: String) -> String {
        stride(from: 0, to: 32, by: 8).map { i -> String in
            let start = h.index(h.startIndex, offsetBy: i)
            let end = h.index(start, offsetBy: 8)
            let n = Int(h[start..<end], radix: 16) ?? 0
            return String(n, radix: 36)
        }.joined()
    }

    private static func jsonObject(_ body: String) -> Any? {
        guard let data = body.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func eporner(_ pageUrl: String) async -> Resolved? {
        guard let id = rxFirst(#"video-([A-Za-z0-9]+)"#, pageUrl)?[1],
              let page = await Net.get(pageUrl, referer: pageUrl, timeout: 10),
              let hash = rxFirst(#"hash\s*[:=]\s*["']([\da-f]{32})"#, page.body)?[1]
        else { return nil }
        let xhr = "https://www.eporner.com/xhr/video/\(id)"
            + "?hash=\(epornerDerivedHash(hash))"
            + "&domain=www.eporner.com&pixelRatio=3&playerWidth=0&playerHeight=0"
            + "&fallback=false&embed=false&supportedFormats=hls,dash,vp9,mp4"
            + "&_=\(Int(Date().timeIntervalSince1970 * 1000))"
        guard let r = await Net.get(xhr, referer: pageUrl, timeout: 10),
              let j = jsonObject(r.body) as? [String: Any],
              (j["available"] as? Bool) == true,
              let sources = j["sources"] as? [String: Any] else { return nil }
        var out: [StreamCandidate] = []
        if let mp4 = sources["mp4"] as? [String: Any] {
            for (label, info) in mp4 {
                let src = (info as? [String: Any])?["src"] as? String ?? ""
                if src.hasPrefix("http") {
                    out.append(StreamCandidate(src, "eporner:\(id)", label, 0,
                                               referer: pageUrl))
                }
            }
        }
        if let hls = sources["hls"] as? [String: Any],
           let auto = hls["auto"] as? [String: Any],
           let src = auto["src"] as? String, src.hasPrefix("http") {
            out.append(StreamCandidate(src, "eporner:\(id)", "Auto", 0,
                                       referer: pageUrl, hls: true))
        }
        if out.isEmpty { return nil }
        return Resolved(sortedByHeight(out), nil, ttl: 30 * 60)
    }

    /// fullporner: /player/{rawId}/{bitmask} iframe; real id = rawId
    /// reversed; stream = xiaoshenke.net/vid/{id}/{quality}.
    /// Referer must be the site root.
    private static func fullporner(_ pageUrl: String) async -> Resolved? {
        guard let page = await Net.get(pageUrl, referer: "https://fullporner.com/",
                                       timeout: 10),
              let m = rxFirst(#"/player/([^/"]+)/(\d+)"#, page.body),
              let rawId = m[1], let bitmask = Int(m[2] ?? "") else { return nil }
        let id = String(rawId.reversed())
        let qualities: [(Int, Int)] = [(1, 360), (2, 480), (4, 720), (8, 1080)]
        let out: [StreamCandidate] = qualities.compactMap { bit, q in
            bitmask & bit != 0
                ? StreamCandidate("https://xiaoshenke.net/vid/\(id)/\(q)",
                                  "fullporner:\(id)", "\(q)p", 0,
                                  referer: "https://fullporner.com/")
                : nil
        }
        if out.isEmpty { return nil }
        return Resolved(sortedByHeight(out), nil, ttl: 20 * 60)
    }

    /// thotchicks: thotplay embed carries AES-encrypted videoURL
    /// (CryptoJS/OpenSSL Salted__, passphrase in page, rotates every
    /// fetch). Token TTL 120s: cache 45s max. Segments demand the
    /// embed URL as Referer.
    private static func thotchicks(_ pageUrl: String) async -> Resolved? {
        guard let page = await Net.get(pageUrl, referer: pageUrl, timeout: 10),
              let id = rxFirst(#"thotplay\.com/e/([A-Za-z0-9]+)"#, page.body)?[1]
        else { return nil }
        let embed = "https://thotplay.com/e/\(id)"
        guard let r = await Net.get(embed, referer: pageUrl, timeout: 10),
              let enc = rxFirst(#"videoURL\s*=\s*['"]([^'"]+)['"]"#, r.body)?[1],
              let key = rxFirst(#"decryptLink\([^,]+,\s*['"]([^'"]+)['"]"#, r.body)?[1],
              let master = cryptoJsDecrypt(enc, passphrase: key),
              master.hasPrefix("http") else { return nil }
        var out: [StreamCandidate] = []
        if let masterResp = await Net.get(master, referer: embed, timeout: 8) {
            let lines = masterResp.body.split(separator: "\n").map(String.init)
            for i in lines.indices {
                guard let res = rxFirst(#"RESOLUTION=\d+x(\d+)"#, lines[i])?[1]
                else { continue }
                for k in (i + 1)..<lines.count {
                    let line = lines[k].trimmingCharacters(in: .whitespaces)
                    if line.isEmpty || line.hasPrefix("#") { continue }
                    if let url = resolveUrl(master, line) {
                        out.append(StreamCandidate(url, "thotchicks:\(id)",
                                                   "\(res)p", 0,
                                                   referer: embed, hls: true))
                    }
                    break
                }
            }
        }
        if out.isEmpty {
            out.append(StreamCandidate(master, "thotchicks:\(id)", "Auto", 0,
                                       referer: embed, hls: true))
        }
        return Resolved(sortedByHeight(out), nil, ttl: 45)
    }

    /// CryptoJS AES passphrase decrypt: OpenSSL Salted__ payload,
    /// EVP_BytesToKey (MD5, 1 iteration) -> AES-256 key + IV, CBC/PKCS7.
    static func cryptoJsDecrypt(_ base64Payload: String,
                                passphrase: String) -> String? {
        guard let rawData = Data(base64Encoded: base64Payload) else { return nil }
        let raw = [UInt8](rawData)
        guard raw.count >= 16,
              String(decoding: raw[0..<8], as: UTF8.self) == "Salted__"
        else { return nil }
        let salt = Array(raw[8..<16])
        let cipherText = Array(raw[16...])
        let pass = [UInt8](passphrase.utf8)
        var derived: [UInt8] = []
        var prev: [UInt8] = []
        while derived.count < 48 {
            prev = md5Bytes(prev + pass + salt)
            derived += prev
        }
        guard let plain = aesCBCDecrypt(data: cipherText,
                                        key: Array(derived[0..<32]),
                                        iv: Array(derived[32..<48]))
        else { return nil }
        return String(bytes: plain, encoding: .utf8)
    }

    /// youjizz: dataEncodings JSON in page, signed mp4 + HLS per quality.
    private static func youjizz(_ pageUrl: String) async -> Resolved? {
        guard let page = await Net.get(pageUrl, referer: "https://www.youjizz.com/",
                                       timeout: 10),
              let m = rxFirst(#"var dataEncodings\s*=\s*(\[.*?\]);"#, page.body,
                              options: [.dotMatchesLineSeparators])?[1],
              let list = jsonObject(m) as? [Any] else { return nil }
        let group = "youjizz:\(URLComponents(string: pageUrl)?.path ?? "")"
        var out: [StreamCandidate] = []
        for entry in list {
            guard let e = entry as? [String: Any] else { continue }
            var file = e["filename"] as? String ?? ""
            if file.hasPrefix("//") { file = "https:" + file }
            if !file.hasPrefix("http") || isAd(file) { continue }
            let name = e["name"] as? String ?? ""
            let isHls = file.contains("_hls")
            // Prefer progressive mp4; keep Auto HLS as fallback.
            if isHls && name != "Auto" { continue }
            out.append(StreamCandidate(file, group,
                                       name.isEmpty ? label(file) : name, 0,
                                       referer: "https://www.youjizz.com/",
                                       hls: isHls))
        }
        if out.isEmpty { return nil }
        return Resolved(sortedByHeight(out), nil, ttl: 2 * 3600)
    }

    /// hornyleak: /embed/{id}/ -> hdplayer embed -> JW file: HLS
    /// master (extension-less, segments disguised as .txt TS).
    private static func hornyleak(_ pageUrl: String) async -> Resolved? {
        guard let id = rxFirst(#"/video/(\d+)/"#, pageUrl)?[1] else { return nil }
        let embedUrl = "https://www.hornyleak.tv/embed/\(id)/"
        guard let embed = await Net.get(embedUrl, referer: pageUrl, timeout: 10),
              let playerUrl = rxFirst(
                  #"<iframe[^>]+src=["'](https://[^"']+/embed/[^"']+)["']"#,
                  embed.body)?[1] else { return nil }
        var r = await Net.get(playerUrl, referer: embedUrl, timeout: 15)
        if r == nil {
            r = await Net.get(playerUrl, referer: embedUrl, timeout: 15)
        }
        guard let r,
              let file = rxFirst(
                  #"file:\s*["'](https://[^"']+)["']\s*,\s*type:\s*["']hls["']"#,
                  r.body)?[1] else { return nil }
        return Resolved(
            [StreamCandidate(file, "hornyleak:\(id)", "Auto", 0,
                             referer: playerUrl, hls: true)],
            nil, ttl: 30 * 60)
    }

    /// influencersgonewild: direct mp4, stored CDN host often dead —
    /// the page's own JS rewrites to cdn04/cdn05. Referer non-www.
    private static func influencers(_ pageUrl: String) async -> Resolved? {
        guard let page = await Net.get(
            pageUrl, referer: "https://influencersgonewild.com/", timeout: 10)
        else { return nil }
        let raw = rxFirst(
            #"<video[^>]*>\s*<source\s+src=["']([^"']+)["'][^>]*type=["']video/mp4["']"#,
            page.body)?[1]
            ?? rxFirst(
                #"(https://cdn\d+\.influencersgonewild\.net/videos/[^"']+\.mp4)"#,
                page.body)?[1]
        guard let raw else { return nil }
        var live: [String]
        if let hosts = rxFirst(#"cdn_hosts\s*=\s*\[([^\]]+)\]"#, page.body)?[1] {
            live = rxMatches(#""(cdn\d+)""#, hosts).compactMap { $0[1] }
        } else {
            live = ["cdn05", "cdn04"]
        }
        if live.isEmpty { live = ["cdn05", "cdn04"] }
        let path = URLComponents(string: raw)?.path ?? ""
        let out: [StreamCandidate] = live.enumerated().map { i, host in
            StreamCandidate("https://\(host).influencersgonewild.net\(path)",
                            "igw:\(path)", i == 0 ? "Original" : "Mirror", i,
                            referer: pageUrl)
        }
        return Resolved(out, nil, ttl: 2 * 3600)
    }

    /// porntn: hosted videos carry KVS flashvars; doorway videos
    /// link via btn-play to the same slug on the host site.
    private static func porntn(_ pageUrl: String) async -> Resolved? {
        guard let page = await Net.get(pageUrl, referer: pageUrl, timeout: 10)
        else { return nil }
        var candidates = extract(html: page.body, pageUrl: pageUrl)
            .filter { $0.rank <= 1 }
            .map { $0.copyWith(referer: pageUrl) }
        if candidates.isEmpty {
            let door = rxFirst(
                #"class="btn-play"[^>]*href=["']([^"']+)["']|href=["']([^"']+)["'][^>]*class="btn-play""#,
                page.body)
            guard let target = door?[1] ?? door?[2],
                  target.hasPrefix("http"),
                  let hostPage = await Net.get(target, referer: pageUrl, timeout: 10)
            else { return nil }
            candidates = extract(html: hostPage.body, pageUrl: target)
                .filter { $0.rank <= 1 }
                .map { $0.copyWith(referer: target) }
        }
        if candidates.isEmpty { return nil }
        return Resolved(candidates, nil, ttl: 20 * 60)
    }

    /// leakporner: kau API (nonce from page) per player, dispatch on
    /// the EMBED HOST. Only the verified luluvids host is used;
    /// vidara/my3cloud/streamtape hosts are skipped, not guessed.
    private static func leakporner(_ pageUrl: String) async -> Resolved? {
        guard let page = await Net.get(pageUrl, referer: "https://tv.leakporner.com/",
                                       timeout: 10),
              let postId = rxFirst(#"id="kauvideo"[^>]*data-post-id="(\d+)""#,
                                   page.body)?[1],
              let cfgRaw = rxFirst(#"kauCfg\s*=\s*(\{[^}]+\})"#, page.body)?[1],
              let cfg = jsonObject(cfgRaw.replacingOccurrences(of: "\\/", with: "/"))
                  as? [String: Any] else { return nil }
        let api = cfg["api"] as? String ?? ""
        let nonce = cfg["nonce"] as? String ?? ""
        if api.isEmpty || nonce.isEmpty { return nil }
        var players = Array(Set(rxMatches(#"data-player="(player\d+)""#, page.body)
            .compactMap { $0[1] })).sorted()
        if players.isEmpty { players = ["player1"] }
        for player in players {
            guard let kau = await Net.postJson(
                api, ["id": postId, "p": player], referer: pageUrl,
                extraHeaders: ["X-WP-Nonce": nonce,
                               "Origin": "https://tv.leakporner.com"]),
                let kauJson = jsonObject(kau.body) as? [String: Any]
            else { continue }
            let embedUrl = kauJson["u"] as? String ?? ""
            if !hostOf(embedUrl).contains("luluvids") { continue }
            guard let embed = await Net.get(embedUrl, referer: pageUrl, timeout: 10)
            else { continue }
            let unpacked = unpackDeanEdwards(embed.body) ?? embed.body
            guard let file = rxFirst(#"sources:\s*\[\{file:"([^"]+)"\}"#,
                                     unpacked)?[1] else { continue }
            return Resolved(
                [StreamCandidate(file, "leakporner:\(postId)", "Auto", 0,
                                 referer: embedUrl, hls: true)],
                nil, ttl: 10 * 60)
        }
        return nil
    }

    /// leakslove: PLAYER 02 packed JW config -> HLS master. Token
    /// rotates per fetch: extract at play time, short cache.
    private static func leakslove(_ pageUrl: String) async -> Resolved? {
        guard let page = await Net.get(pageUrl, referer: "https://leakslove.com/",
                                       timeout: 10) else { return nil }
        let tabs = rxMatches(#"<a[^>]+class="myLink"[^>]+href=["']([^"']+)["']"#,
                             page.body).compactMap { $0[1] }
        let embedUrl = tabs.first { $0.contains("lplaygo") }
            ?? (tabs.count > 1 ? tabs[1] : nil)
        guard let embedUrl,
              let embed = await Net.get(embedUrl, referer: pageUrl, timeout: 15),
              let unpacked = unpackDeanEdwards(embed.body),
              let file = rxFirst(#"sources:\[\{file:"([^"]+)"\}"#, unpacked)?[1]
        else { return nil }
        return Resolved(
            [StreamCandidate(file, "leakslove:\(embedUrl)", "Auto", 0,
                             referer: embedUrl, hls: true)],
            nil, ttl: 10 * 60)
    }

    /// Dean Edwards packer unpack (no eval): parse p/a/c/k args and
    /// substitute base-a word tokens, highest index first.
    static func unpackDeanEdwards(_ html: String) -> String? {
        guard let start = html.range(of: "eval(function(p,a,c,k,e,d)")
        else { return nil }
        let tail = String(html[start.lowerBound...])
        guard let m = rxFirst(
            #"\('((?:\\.|[^'\\])*)'\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*'((?:\\.|[^'\\])*)'\.split\('\|'\)"#,
            tail, options: [.dotMatchesLineSeparators]),
            let pRaw = m[1], let a = Int(m[2] ?? ""),
            let c = Int(m[3] ?? ""), let kRaw = m[4], a > 0 else { return nil }
        func unescape(_ s: String) -> String {
            var out = s
                .replacingOccurrences(of: "\\'", with: "'")
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
            // \uXXXX
            for match in rxMatches(#"\\u([0-9a-fA-F]{4})"#, out) {
                if let hex = match[1], let n = UInt32(hex, radix: 16),
                   let scalar = UnicodeScalar(n), let whole = match[0] {
                    out = out.replacingOccurrences(of: whole,
                                                   with: String(Character(scalar)))
                }
            }
            return out
        }
        var p = unescape(pRaw)
        let k = unescape(kRaw).split(separator: "|",
                                     omittingEmptySubsequences: false)
            .map(String.init)
        func token(_ i: Int) -> String {
            let digits = Array(
                "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
            if i == 0 { return "0" }
            var s = ""
            var n = i
            while n > 0 {
                s = String(digits[n % a]) + s
                n /= a
            }
            return s
        }
        if c > 0 {
            for i in stride(from: c - 1, through: 0, by: -1) {
                if i < k.count && !k[i].isEmpty {
                    let tok = NSRegularExpression.escapedPattern(for: token(i))
                    p = rxReplace("\\b\(tok)\\b", p, k[i])
                }
            }
        }
        return p
    }

    /// pornone: only s{NNN}.pornone.com/vid2/ signed mp4s matching
    /// the video id; ad clips and LIVE cards rejected.
    private static func pornone(_ pageUrl: String) async -> Resolved? {
        guard let page = await Net.get(pageUrl, referer: pageUrl, timeout: 10,
                                       desktopUa: true) else { return nil }
        let path = URLComponents(string: pageUrl)?.path ?? ""
        let id = rxFirst(#"/(\d+)/?$"#, path)?[1]
        var out: [StreamCandidate] = []
        var seen = Set<String>()
        let body = page.body.replacingOccurrences(of: "\\/", with: "/")
        for m in rxMatches(#"https://s\d+\.pornone\.com/vid2/[^"'\s]+\.mp4[^"'\s]*"#,
                           body) {
            guard let raw = m[0] else { continue }
            let u = raw.replacingOccurrences(of: "&amp;", with: "&")
            if !seen.insert(u).inserted { continue }
            if let id, !u.contains("/\(id)/") && !u.contains("/\(id)_") { continue }
            let height = rxFirst(#"_(\d+)x(\d+)_\d+k\.mp4"#, u)
                .flatMap { Int($0[2] ?? "") } ?? 0
            out.append(StreamCandidate(u, "pornone:\(id ?? "")",
                                       height > 0 ? "\(height)p" : label(u), 0,
                                       referer: pageUrl))
        }
        if out.isEmpty { return nil }
        return Resolved(sortedByHeight(out), nil, ttl: 20 * 60)
    }

    /// fpo.xxx / thepornbang (KVS): ONLY flashvars video_url /
    /// video_alt_url(_hd) are streams. Previews/VAST rejected.
    /// Tokens are IP-bound; extraction+playback share the connection.
    private static func kvsFlashvars(_ pageUrl: String) async -> Resolved? {
        guard let page = await Net.get(pageUrl, referer: pageUrl, timeout: 10)
        else { return nil }
        let body = page.body.replacingOccurrences(of: "\\/", with: "/")
        var out: [StreamCandidate] = []
        var seen = Set<String>()
        for key in ["video_alt_url2", "video_alt_url", "video_url"] {
            for m in rxMatches("\(key)\\s*[:=]\\s*['\"]([^'\"]+)['\"]", body) {
                guard var u = m[1]?.replacingOccurrences(of: "&amp;", with: "&")
                    .trimmingCharacters(in: .whitespaces) else { continue }
                if u.hasPrefix("//") { u = "https:" + u }
                if u.hasPrefix("/") {
                    guard let r = resolveUrl(pageUrl, u) else { continue }
                    u = r
                }
                let l = u.lowercased()
                if !u.hasPrefix("http") || isAd(u) { continue }
                if l.contains("_preview") || l.contains("vast") { continue }
                if !l.contains("get_file") && !l.contains("get_stream")
                    && !l.contains(".mp4") { continue }
                if !seen.insert(u).inserted { continue }
                var lab = label(u)
                if lab == "Original" && key != "video_url" { lab = "720p" }
                if lab == "Original" { lab = "SD" }
                out.append(StreamCandidate(u, "kvs:\(pageUrl)", lab, 0,
                                           referer: pageUrl, progressive: true))
            }
        }
        if out.isEmpty { return nil }
        return Resolved(sortedByHeight(out), nil, ttl: 10 * 60)
    }

    /// allpornstream: mirrors in the RSC payload as double-escaped
    /// embed_url + hosting_provider. Preference mixdrop > streamtape
    /// > filemoon. Doodstream-only posts never shown; its Cloudflare
    /// is not bypassed. A preview mp4 is never returned.
    private static func allPornStream(_ pageUrl: String) async -> Resolved? {
        guard let page = await Net.get(pageUrl, referer: pageUrl, timeout: 12)
        else { return nil }
        let mirrors = apsMirrors(page.body)
        let rank = ["mixdrop": 0, "streamtape": 1, "filemoon": 2]
        let ordered = mirrors.filter { rank[$0.value] != nil }
            .sorted { rank[$0.value]! < rank[$1.value]! }
        var out: [StreamCandidate] = []
        for e in ordered {
            let c: StreamCandidate?
            switch e.value {
            case "mixdrop": c = await mixdrop(e.key, referer: pageUrl)
            case "streamtape": c = await streamtape(e.key, referer: pageUrl)
            default: c = await filemoon(e.key, referer: pageUrl)
            }
            if let c { out.append(c) }
        }
        if out.isEmpty { return nil }
        return Resolved(out, nil, ttl: 10 * 60)
    }

    /// Parse RSC mirrors: embed URL -> provider (testable).
    static func apsMirrors(_ body: String) -> [String: String] {
        let flat = body
            .replacingOccurrences(of: "\\\\\"", with: "\"")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\/", with: "/")
        var mirrors: [String: String] = [:]
        let pattern = #""embed_url"\s*:\s*"(https?://[^"]+/e/[^"]+)""#
            + #"(?:[^}]{0,200}?"hosting_provider"\s*:\s*"([^"]+)")?"#
        for m in rxMatches(pattern, flat) {
            guard let embed = m[1] else { continue }
            var provider = (m[2] ?? "").lowercased()
            if provider.isEmpty {
                let host = hostOf(embed)
                provider = (host.contains("mixdrp") || host.contains("mxdrop"))
                    ? "mixdrop"
                    : host.contains("streamtape") ? "streamtape"
                    : (host.contains("filemoon") || host.contains("vidhide"))
                    ? "filemoon"
                    : host.contains("dood") ? "doodstream" : "other"
            }
            if mirrors[embed] == nil { mirrors[embed] = provider }
        }
        return mirrors
    }

    /// Mixdrop embed: packed JS unpacks to MDCore.wurl signed mp4.
    private static func mixdrop(_ embed: String,
                                referer: String) async -> StreamCandidate? {
        guard let page = await Net.get(embed, referer: referer, timeout: 12)
        else { return nil }
        let text = unpackDeanEdwards(page.body) ?? page.body
        let m = rxFirst(#"MDCore\.wurl\s*=\s*"([^"]+)""#, text)?[1]
            ?? rxFirst(#"wurl\s*=\s*"([^"]+\.mp4[^"]*)""#, text)?[1]
        guard var u = m else { return nil }
        if u.hasPrefix("//") { u = "https:" + u }
        if !u.hasPrefix("http") || isAd(u) { return nil }
        return StreamCandidate(u, "aps:mixdrop", "Original", 0, referer: embed)
    }

    /// Streamtape embed: the real get_video link is assembled by JS
    /// into #botlink via substring(); static divs are decoy tokens.
    private static func streamtape(_ embed: String,
                                   referer: String) async -> StreamCandidate? {
        guard let page = await Net.get(embed, referer: referer, timeout: 12),
              let u = streamtapeUrl(page.body) else { return nil }
        return StreamCandidate(u, "aps:streamtape", "Original", 1,
                               referer: embed, progressive: true)
    }

    /// Evaluate the #botlink JS assembly exactly (testable).
    static func streamtapeUrl(_ html: String) -> String? {
        let pattern = #"getElementById\('botlink'\)\.innerHTML\s*=\s*['"]([^'"]*)['"]\s*\+\s*(?:''\+\s*)?\('([^']*)'\)((?:\.substring\(\d+\))*)"#
        guard let bm = rxFirst(pattern, html),
              let head = bm[1], var rest = bm[2] else { return nil }
        for n in rxMatches(#"substring\((\d+)\)"#, bm[3] ?? "") {
            let cut = Int(n[1] ?? "") ?? 0
            if cut < rest.count { rest = String(rest.dropFirst(cut)) }
        }
        var u = head + rest
        if u.hasPrefix("//") { u = "https:" + u }
        if u.contains("get_video") && u.contains("token=") {
            if !u.contains("stream=1") { u += "&stream=1" }
            return u
        }
        return nil
    }

    /// Filemoon/Vidhide family: packed JW config file: m3u8.
    private static func filemoon(_ embed: String,
                                 referer: String) async -> StreamCandidate? {
        guard let page = await Net.get(embed, referer: referer, timeout: 12)
        else { return nil }
        let text = unpackDeanEdwards(page.body) ?? page.body
        let m = rxFirst(#"file\s*:\s*"([^"]+\.m3u8[^"]*)""#, text)?[1]
            ?? rxFirst(#"sources:\[\{file:"([^"]+)""#, text)?[1]
        guard var u = m else { return nil }
        if u.hasPrefix("//") { u = "https:" + u }
        if !u.hasPrefix("http") || isAd(u) { return nil }
        return StreamCandidate(u, "aps:filemoon", label(u), 2,
                               referer: embed, hls: u.contains(".m3u8"))
    }

    /// feettube / xtremestream. Route A: xs1 plain HLS variants.
    /// Route B: proto_api token (IP-bound) + AES-128 key + XOR
    /// manifest; encrypted CDN segments are served decrypted
    /// through a loopback HLS proxy (see FeetProxy).
    private static func feettube(_ pageUrl: String) async -> Resolved? {
        guard let page = await Net.get(pageUrl, referer: "https://feettube.net/",
                                       timeout: 12),
              let m = rxFirst(
                  #"((?:pervl\d+|j\d+|xporn)\.xtremestream\.xyz)/player/index\.php\?data=([0-9a-f]{32})"#,
                  page.body),
              let host = m[1], let vid = m[2] else { return nil }
        let player = "https://\(host)/player/index.php?data=\(vid)"
        // Route A: plain HLS master with quality variants.
        if let master = await Net.get(
            "https://\(host)/player/xs1.php?data=\(vid)",
            referer: player, timeout: 10),
           master.body.contains("#EXTM3U") {
            var out: [StreamCandidate] = []
            let lines = master.body.split(separator: "\n").map(String.init)
            for i in lines.indices {
                guard let res = rxFirst(#"RESOLUTION=\d+x(\d+)"#, lines[i])?[1]
                else { continue }
                for k in (i + 1)..<lines.count {
                    let line = lines[k].trimmingCharacters(in: .whitespaces)
                    if line.isEmpty || line.hasPrefix("#") { continue }
                    if let url = resolveUrl(player, line) {
                        out.append(StreamCandidate(url, "feettube:\(vid)",
                                                   "\(res)p", 0,
                                                   referer: player, hls: true))
                    }
                    break
                }
            }
            if !out.isEmpty, await xs1SegmentOk(out[0].url, referer: player) {
                return Resolved(sortedByHeight(out), nil, ttl: 20 * 60)
            }
            // Some hosts serve xs1 playlists whose segments 404;
            // those are route-B hosts — fall through, never return
            // a playlist that cannot play.
        }
        // Route B: token + key + manifest, same connection.
        guard let playerPage = await Net.get(player, referer: pageUrl, timeout: 10),
              let tm = rxFirst(#"XSFTK\.boot\("([0-9a-f]{32})",\s*"([^"]+)""#,
                               playerPage.body),
              let token = tm[2] else { return nil }
        let hdr = ["X-XS-P": "1"]
        let key = await Net.getBytes(
            "https://\(host)/player/proto_api.php?data=\(vid)&op=key&vt=\(token)",
            referer: player, extraHeaders: hdr)
        let encManifest = await Net.getBytes(
            "https://\(host)/player/proto_api.php?data=\(vid)&op=manifest&vt=\(token)",
            referer: player, extraHeaders: hdr)
        guard let key, key.count == 16, let encManifest,
              let manifest = feetManifest([UInt8](encManifest), vid: vid,
                                          token: token) else { return nil }
        let cdns = (manifest["cdn"] as? [Any] ?? []).map { "\($0)" }
        if cdns.isEmpty { return nil }
        var out: [StreamCandidate] = []
        for (qKey, value) in manifest {
            guard let q = Int(qKey), let info = value as? [String: Any]
            else { continue }
            let n = (info["n"] as? NSNumber)?.intValue ?? 0
            if n <= 0 { continue }
            let durs = (info["durs"] as? [Any] ?? [])
                .compactMap { ($0 as? NSNumber)?.doubleValue }
            if let url = await FeetProxy.register(
                vid: vid, quality: q, key: [UInt8](key), cdns: cdns,
                segments: n, durations: durs, referer: player) {
                out.append(StreamCandidate(url, "feettube:\(vid)", "\(q)p", 0,
                                           referer: player, hls: true))
            }
        }
        if out.isEmpty { return nil }
        return Resolved(sortedByHeight(out), nil, ttl: 20 * 60)
    }

    /// Route-A acceptance: variant playlist's first segment must
    /// probe as real TS/video.
    private static func xs1SegmentOk(_ variantUrl: String,
                                     referer: String) async -> Bool {
        guard let variant = await Net.get(variantUrl, referer: referer, timeout: 10),
              variant.body.contains("#EXTM3U") else { return false }
        for line in variant.body.split(separator: "\n") {
            let seg = line.trimmingCharacters(in: .whitespaces)
            if seg.isEmpty || seg.hasPrefix("#") { continue }
            guard let url = resolveUrl(variantUrl, seg) else { return false }
            return await Net.probe(url, referer).ok
        }
        return false
    }

    /// Manifest decrypt: XOR with repeating SHA256("M|{vid}|{token}").
    static func feetManifest(_ encrypted: [UInt8], vid: String,
                             token: String) -> [String: Any]? {
        let mask = sha256Bytes([UInt8]("M|\(vid)|\(token)".utf8))
        let plain = encrypted.enumerated().map { i, b in b ^ mask[i % 32] }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(plain))
        else { return nil }
        return obj as? [String: Any]
    }

    /// AES-128-CBC segment decrypt, IV = segment index big-endian.
    /// Nil when decryption fails (Dart throws; proxy answers 502).
    static func feetSegment(_ data: [UInt8], key: [UInt8], index: Int) -> Data? {
        var iv = [UInt8](repeating: 0, count: 16)
        var n = index
        var i = 15
        while i >= 0 && n > 0 {
            iv[i] = UInt8(n & 0xff)
            n >>= 8
            i -= 1
        }
        guard let plain = aesCBCDecrypt(data: data, key: key, iv: iv)
        else { return nil }
        return Data(plain)
    }

    /// Probe concurrently but return on the FIRST valid candidate
    /// (plus 200ms grace for a better one already in flight).
    /// Remaining candidates ride along unprobed as failure fallback;
    /// if every probe fails, all are awaited.
    private static func probeBatch(_ batch: [StreamCandidate], pageUrl: String,
                                   expectedSeconds: Int) async -> [StreamCandidate] {
        if batch.isEmpty { return [] }
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var valid: [Int: StreamCandidate] = [:]
            var settled = 0
        }
        let box = Box()
        for (i, c) in batch.enumerated() {
            Task {
                let p = await Net.probe(c.url,
                                        c.referer.isEmpty ? pageUrl : c.referer)
                let tooSmall = expectedSeconds >= 180 && p.bytes > 0
                    && p.bytes < 3 * 1024 * 1024
                box.lock.lock()
                if p.ok && !tooSmall {
                    let fmt = detectStreamFormat(url: c.url, contentType: p.type,
                                                 head: p.head)
                    box.valid[i] = c.copyWith(
                        hls: c.hls || fmt == .hls,
                        progressive: c.progressive || fmt == .progressive)
                }
                box.settled += 1
                box.lock.unlock()
            }
        }
        func state() -> (valid: [Int: StreamCandidate], settled: Int) {
            box.lock.lock(); defer { box.lock.unlock() }
            return (box.valid, box.settled)
        }
        // Wait for first valid or all settled.
        while true {
            let s = state()
            if !s.valid.isEmpty || s.settled == batch.count { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if !state().valid.isEmpty && state().settled < batch.count {
            // Brief grace so a higher-quality probe landing right
            // behind the first valid still wins ordering.
            let deadline = Date().addingTimeInterval(0.2)
            while Date() < deadline && state().settled < batch.count {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        let valid = state().valid
        if valid.isEmpty {
            // Honest empty: wait for every probe to settle.
            while state().settled < batch.count {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            if state().valid.isEmpty { return [] }
            return probeBatchResult(state().valid, batch)
        }
        return probeBatchResult(valid, batch)
    }

    private static func probeBatchResult(
        _ valid: [Int: StreamCandidate],
        _ batch: [StreamCandidate]) -> [StreamCandidate] {
        valid.keys.sorted().map { valid[$0]! }
            + batch.enumerated().filter { valid[$0.offset] == nil }.map { $0.element }
    }

    /// Embed playback webview (watch.dart _playEmbed): JS
    /// unrestricted, loaded with the watch page's headers. Embed is
    /// only used when every direct candidate fails.
    @MainActor
    static func makeEmbedWebView(embed: String, referer: String) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let web = WKWebView(frame: .zero, configuration: config)
        if let url = URL(string: embed) {
            var req = URLRequest(url: url)
            for (k, v) in netHeaders(referer, forUrl: embed) {
                req.setValue(v, forHTTPHeaderField: k)
            }
            web.load(req)
        }
        return web
    }
}

// MARK: - FeetProxy (loopback HLS proxy for AES segments)

/// Serves a playlist whose segments are fetched from the CDN and
/// AES-128-CBC decrypted on the fly. AVPlayer and the downloader
/// only ever see plain MPEG-TS on 127.0.0.1. POSIX sockets only
/// (Foundation/Darwin, no external deps).
enum FeetProxy {
    struct Session {
        let vid: String
        let quality: Int
        let key: [UInt8]
        let cdns: [String]
        let segments: Int
        let durations: [Double]
        let referer: String
    }

    private static let lock = NSLock()
    private static var serverFd: Int32 = -1
    private static var serverPort: UInt16 = 0
    private static var sessions: [String: Session] = [:]
    private static var sessionOrder: [String] = []
    /// Downloaded .ts files served as one-segment HLS (see
    /// registerLocalFile).
    struct LocalFile {
        let path: String
        let duration: Double
    }
    private static var localFiles: [String: LocalFile] = [:]
    private static var localOrder: [String] = []
    private static var sigpipeIgnored = false
    private static var seq = 0
    /// At most 2 segments buffered/decrypted at once (RAM bound).
    private static let segmentGate = DispatchSemaphore(value: 2)

    static func register(vid: String, quality: Int, key: [UInt8],
                         cdns: [String], segments: Int,
                         durations: [Double], referer: String) async -> String? {
        lock.lock()
        if serverFd < 0 {
            guard startServer() else { lock.unlock(); return nil }
        }
        let id = "\(seq)"
        seq += 1
        sessions[id] = Session(vid: vid, quality: quality, key: key,
                               cdns: cdns, segments: segments,
                               durations: durations, referer: referer)
        sessionOrder.append(id)
        while sessionOrder.count > 8 {
            sessions.removeValue(forKey: sessionOrder.removeFirst())
        }
        let port = serverPort
        lock.unlock()
        return "http://127.0.0.1:\(port)/feet/\(id)/index.m3u8"
    }

    /// Serve a downloaded raw MPEG-TS file to AVPlayer, which will
    /// not open a .ts file URL: a one-segment VOD playlist whose
    /// single segment is the file itself (video/mp2t, Range
    /// supported so seeking/buffering can byte-range into it).
    /// Returns the playlist URL, or the direct segment URL when the
    /// duration is unknown (no honest EXTINF to declare). Nil when
    /// the proxy cannot start; caller falls back to the file URL.
    static func registerLocalFile(_ url: URL, duration: Double) -> String? {
        lock.lock()
        if serverFd < 0 {
            guard startServer() else { lock.unlock(); return nil }
        }
        let id = "local\(seq)"
        seq += 1
        localFiles[id] = LocalFile(path: url.path, duration: duration)
        localOrder.append(id)
        while localOrder.count > 4 {
            localFiles.removeValue(forKey: localOrder.removeFirst())
        }
        let port = serverPort
        lock.unlock()
        let base = "http://127.0.0.1:\(port)/local/\(id)"
        return duration > 0 ? "\(base)/index.m3u8" : "\(base)/file.ts"
    }

    /// Caller holds lock.
    private static func startServer() -> Bool {
        // A client (AVPlayer) vanishing mid-send must never kill the
        // app with SIGPIPE: ignore it process-wide once, and set
        // SO_NOSIGPIPE per socket as belt and braces.
        if !sigpipeIgnored {
            sigpipeIgnored = true
            signal(SIGPIPE, SIG_IGN)
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { return false }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes,
                   socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes,
                   socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bound != 0 || listen(fd, 16) != 0 {
            close(fd)
            return false
        }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        if named != 0 {
            close(fd)
            return false
        }
        serverFd = fd
        serverPort = UInt16(bigEndian: actual.sin_port)
        DispatchQueue.global(qos: .userInitiated).async { acceptLoop(fd) }
        return true
    }

    private static func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                let e = errno
                switch e {
                case EINTR, ECONNABORTED:
                    continue // transient; listener still healthy
                case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                    // Out of fds/memory: back off instead of spinning
                    // at 100% CPU until something else closes.
                    Thread.sleep(forTimeInterval: 0.1)
                    continue
                default:
                    // EBADF/EINVAL/ENOTSOCK etc: the listener is dead.
                    // A tight `continue` here spun forever; recreate
                    // the listener (new ephemeral port — old session
                    // URLs are dead either way, new registrations get
                    // the new port) with backoff, then exit this loop.
                    recreateListener(replacing: fd)
                    return
                }
            }
            var yes: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes,
                       socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async {
                handle(client)
            }
        }
    }

    /// Listener died under acceptLoop: start a fresh one with
    /// exponential backoff. No-op if another path already restarted
    /// it (register/registerLocalFile check serverFd < 0 under lock).
    private static func recreateListener(replacing deadFd: Int32) {
        var delay = 0.5
        for _ in 0..<5 {
            lock.lock()
            if serverFd >= 0 && serverFd != deadFd {
                lock.unlock()
                return // already replaced (e.g. by a registration)
            }
            // Do not close(deadFd): on EBADF the number may already
            // have been reused by an unrelated open file.
            serverFd = -1
            serverPort = 0
            let ok = startServer() // spawns its own acceptLoop
            lock.unlock()
            if ok { return }
            Thread.sleep(forTimeInterval: delay)
            delay *= 2
        }
        // Gave up: serverFd stays -1, next register() retries fresh.
    }

    private static func handle(_ client: Int32) {
        defer { close(client) }
        var buf = [UInt8](repeating: 0, count: 8192)
        let n = recv(client, &buf, buf.count, 0)
        if n <= 0 { return }
        let request = String(decoding: buf[0..<n], as: UTF8.self)
        let firstLine = request.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { respond(client, 404, "text/plain", Data()); return }
        let method = String(parts[0])
        let path = String(parts[1])
        let segs = path.split(separator: "/").map(String.init)
        if segs.count >= 3 && segs[0] == "local" {
            handleLocal(client, id: segs[1], name: segs[2],
                        method: method, request: request)
            return
        }
        lock.lock()
        let session = segs.count >= 3 ? sessions[segs[1]] : nil
        lock.unlock()
        guard let session, segs.count >= 3 else {
            respond(client, 404, "text/plain", Data())
            return
        }
        if segs[2] == "index.m3u8" {
            var b = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n"
                + "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"
            for i in 0..<session.segments {
                let d = i < session.durations.count ? session.durations[i] : 3.0
                b += String(format: "#EXTINF:%.3f,\nseg%d.ts\n", d, i)
            }
            b += "#EXT-X-ENDLIST\n"
            respond(client, 200, "application/vnd.apple.mpegurl", Data(b.utf8))
            return
        }
        guard let segMatch = rxFirst(#"seg(\d+)\.ts"#, segs[2]),
              let i = Int(segMatch[1] ?? "") else {
            respond(client, 404, "text/plain", Data())
            return
        }
        segmentGate.wait()
        defer { segmentGate.signal() }
        let cdn = session.cdns[i % session.cdns.count]
        let url = "https://\(cdn)/cdn/down/\(session.vid)/"
            + "\(session.quality)_enc/\(session.quality)\(i).html"
        // Bridge async fetch onto this connection thread.
        let sem = DispatchSemaphore(value: 0)
        var plain: Data?
        Task {
            if let raw = await Net.getBytes(url, referer: session.referer,
                                            timeout: 20) {
                plain = Streams.feetSegment([UInt8](raw), key: session.key,
                                            index: i)
            }
            sem.signal()
        }
        sem.wait()
        if let plain {
            respond(client, 200, "video/mp2t", plain)
        } else {
            respond(client, 502, "text/plain", Data())
        }
    }


    /// Downloaded .ts: one-segment playlist, or the file itself as
    /// video/mp2t with Range support (streamed in chunks — a whole
    /// download is never loaded into RAM).
    private static func handleLocal(_ client: Int32, id: String, name: String,
                                    method: String, request: String) {
        lock.lock()
        let file = localFiles[id]
        lock.unlock()
        guard let file else {
            respond(client, 404, "text/plain", Data())
            return
        }
        if name == "index.m3u8" {
            let d = max(file.duration, 1)
            let b = "#EXTM3U\n#EXT-X-VERSION:3\n"
                + "#EXT-X-TARGETDURATION:\(Int(ceil(d)))\n"
                + "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"
                + String(format: "#EXTINF:%.3f,\nfile.ts\n", d)
                + "#EXT-X-ENDLIST\n"
            respond(client, 200, "application/vnd.apple.mpegurl", Data(b.utf8),
                    headOnly: method == "HEAD")
            return
        }
        guard name == "file.ts",
              let handle = FileHandle(forReadingAtPath: file.path) else {
            respond(client, 404, "text/plain", Data())
            return
        }
        defer { try? handle.close() }
        let size = Int64(handle.seekToEndOfFile())
        // Range: bytes=start-end | start- | -suffix (single range;
        // AVPlayer never asks for multipart here).
        var start: Int64 = 0
        var end: Int64 = size - 1
        var partial = false
        if let range = headerValue("Range", in: request),
           range.hasPrefix("bytes=") {
            let spec = range.dropFirst(6).split(separator: "-",
                                                omittingEmptySubsequences: false)
            if spec.count == 2 {
                if let lo = Int64(spec[0]) {
                    start = lo
                    end = Int64(spec[1]) ?? (size - 1)
                } else if let suffix = Int64(spec[1]), suffix > 0 {
                    start = max(0, size - suffix)
                    end = size - 1
                }
                partial = true
            }
        }
        guard size > 0, start >= 0, start < size, end >= start else {
            respond(client, 404, "text/plain", Data())
            return
        }
        end = min(end, size - 1)
        let length = end - start + 1
        var head = "HTTP/1.1 \(partial ? 206 : 200) "
            + "\(partial ? "Partial Content" : "OK")\r\n"
            + "Content-Type: video/mp2t\r\n"
            + "Accept-Ranges: bytes\r\n"
            + "Content-Length: \(length)\r\n"
        if partial {
            head += "Content-Range: bytes \(start)-\(end)/\(size)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        guard sendAll(client, Data(head.utf8)), method != "HEAD" else { return }
        handle.seek(toFileOffset: UInt64(start))
        var remaining = length
        while remaining > 0 {
            let chunk = handle.readData(ofLength: Int(min(remaining, 262_144)))
            if chunk.isEmpty { break }
            if !sendAll(client, chunk) { break }
            remaining -= Int64(chunk.count)
        }
    }

    private static func headerValue(_ name: String, in request: String) -> String? {
        for line in request.split(separator: "\r\n").dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2,
               kv[0].trimmingCharacters(in: .whitespaces)
                   .caseInsensitiveCompare(name) == .orderedSame {
                return kv[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// Send all bytes; false when the client is gone. EINTR retries,
    /// EPIPE/ECONNRESET just end the response (SIGPIPE is ignored
    /// process-wide and SO_NOSIGPIPE is set, so this cannot kill us).
    @discardableResult
    private static func sendAll(_ client: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < data.count {
                let w = send(client, raw.baseAddress!.advanced(by: sent),
                             data.count - sent, 0)
                if w < 0 && errno == EINTR { continue }
                if w <= 0 { return false }
                sent += w
            }
            return true
        }
    }

    private static func respond(_ client: Int32, _ status: Int,
                                _ contentType: String, _ body: Data,
                                headOnly: Bool = false) {
        let reason = status == 200 ? "OK" : (status == 404 ? "Not Found" : "Bad Gateway")
        let head = "HTTP/1.1 \(status) \(reason)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        if !headOnly { data += body }
        sendAll(client, data)
    }
}
