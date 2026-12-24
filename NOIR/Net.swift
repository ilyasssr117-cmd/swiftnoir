import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Port of net.dart. No cooldowns exist in Dart: the controls are the
// 24-wide page gate, per-request timeouts, the scoped cookie jar and
// the probe cache/flight dedupe. All preserved here.

let kUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
    + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 "
    + "Mobile/15E148 Safari/604.1"

/// Desktop UA for sources that serve fewer cards to mobile.
let kDesktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    + "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

/// Structured internal diagnostics (never shown in UI, source names
/// never displayed): stage + error category + HTTP status only.
/// URLs, cookies and tokens are never recorded.
enum Diag {
    private static let lock = NSLock()
    private static var _log: [String] = []
    static var log: [String] { lock.lock(); defer { lock.unlock() }; return _log }
    static func note(_ stage: String, _ error: Any, status: Int? = nil) {
        let kind = String(describing: type(of: error))
        lock.lock()
        _log.append("\(stage) \(kind)\(status.map { " http=\($0)" } ?? "")")
        if _log.count > 100 { _log.removeFirst() }
        lock.unlock()
        AppDiagnostics.shared.record("Network error", details: [
            "stage": String(stage.prefix(40)),
            "errorType": kind,
            "httpStatus": status.map(String.init) ?? "none"
        ])
    }
    static func clearForTest() { lock.lock(); _log = []; lock.unlock() }
}

/// Instrumentation: request totals and currently active network operations.
enum NetStats {
    private static let lock = NSLock()
    private static var _pageGets = 0
    private static var _probes = 0
    private static var _activePageGets = 0
    private static var _activeProbes = 0

    static var pageGets: Int { lock.lock(); defer { lock.unlock() }; return _pageGets }
    static var probes: Int { lock.lock(); defer { lock.unlock() }; return _probes }
    static var activePageGets: Int { lock.lock(); defer { lock.unlock() }; return _activePageGets }
    static var activeProbes: Int { lock.lock(); defer { lock.unlock() }; return _activeProbes }

    static func beginPageGet() {
        lock.lock()
        _pageGets += 1
        _activePageGets += 1
        lock.unlock()
    }
    static func endPageGet() {
        lock.lock()
        _activePageGets = max(0, _activePageGets - 1)
        lock.unlock()
    }
    static func beginProbe() {
        lock.lock()
        _probes += 1
        _activeProbes += 1
        lock.unlock()
    }
    static func endProbe() {
        lock.lock()
        _activeProbes = max(0, _activeProbes - 1)
        lock.unlock()
    }

    // Compatibility hooks for the existing logic harness.
    static func incPageGets() { beginPageGet(); endPageGet() }
    static func incProbes() { beginProbe(); endProbe() }
    static func reset() {
        lock.lock()
        _pageGets = 0
        _probes = 0
        _activePageGets = 0
        _activeProbes = 0
        lock.unlock()
    }
}

// MARK: - Scoped cookie jar (RFC 6265 subset, as in Dart)
//
// Many CDNs bind the stream URL to the session cookie set by the
// search/watch page. Capture Set-Cookie and replay it ONLY inside its
// declared scope: Domain (host-only when absent; a Domain attribute
// that does not domain-match the origin is rejected), Path, Secure
// (https only) and Expires/Max-Age. A cookie set by a subdomain is
// never sent to its parent unless its Domain attribute says so.
// URLSession's own cookie storage is disabled; this jar is the only one.

private struct JarCookie {
    let name: String
    let value: String
    let domain: String
    let hostOnly: Bool
    let path: String
    let secure: Bool
    let expires: Date?
    var expired: Bool { expires.map { $0 <= Date() } ?? false }
}

private let jarLock = NSLock()
private var jar: [JarCookie] = []

private func domainMatches(_ host: String, _ domain: String) -> Bool {
    host == domain || host.hasSuffix(".\(domain)")
}

private func pathMatches(_ requestPath: String, _ cookiePath: String) -> Bool {
    let p = requestPath.isEmpty ? "/" : requestPath
    if p == cookiePath { return true }
    if !p.hasPrefix(cookiePath) { return false }
    let idx = p.index(p.startIndex, offsetBy: cookiePath.count)
    return cookiePath.hasSuffix("/") || p[idx] == "/"
}

private func defaultCookiePath(_ uriPath: String) -> String {
    if !uriPath.hasPrefix("/") { return "/" }
    guard let i = uriPath.lastIndex(of: "/"), i > uriPath.startIndex else { return "/" }
    return String(uriPath[..<i])
}

private func captureCookies(url: String, respHeaders: [String: String]) {
    guard let raw = respHeaders["set-cookie"], !raw.isEmpty,
          let comp = URLComponents(string: url), let host0 = comp.host,
          !host0.isEmpty else { return }
    let originHost = host0.lowercased()
    // Joined header: cookies are separated by a comma that precedes a
    // token followed by '='; the comma inside Expires= does not.
    let parts = rxSplit(#",\s*(?=[A-Za-z0-9_\-\.]+=)"#, raw)
    jarLock.lock()
    defer { jarLock.unlock() }
    for part in parts {
        let segs = part.split(separator: ";", omittingEmptySubsequences: false)
            .map(String.init)
        guard let first0 = segs.first else { continue }
        let first = first0.trimmingCharacters(in: .whitespaces)
        guard let eq = first.firstIndex(of: "="), eq > first.startIndex else { continue }
        let name = String(first[..<eq]).trimmingCharacters(in: .whitespaces)
        let value = String(first[first.index(after: eq)...])
            .trimmingCharacters(in: .whitespaces)
        var domain = originHost
        var hostOnly = true
        var path = defaultCookiePath(comp.path)
        var secure = false
        var expires: Date?
        var reject = false
        for seg in segs.dropFirst() {
            let a = seg.trimmingCharacters(in: .whitespaces)
            let i = a.firstIndex(of: "=")
            let k = (i.map { String(a[..<$0]) } ?? a)
                .trimmingCharacters(in: .whitespaces).lowercased()
            let v = i.map { String(a[a.index(after: $0)...]) }
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            switch k {
            case "domain":
                var d = v.lowercased()
                if d.hasPrefix(".") { d = String(d.dropFirst()) }
                if d.isEmpty || !domainMatches(originHost, d) {
                    reject = true
                } else {
                    domain = d
                    hostOnly = false
                }
            case "path":
                if v.hasPrefix("/") { path = v }
            case "secure":
                secure = true
            case "max-age":
                if let secs = Int(v) {
                    expires = Date().addingTimeInterval(TimeInterval(secs))
                }
            case "expires":
                if expires == nil { expires = parseHttpDate(v) }
            default:
                break
            }
        }
        if reject { continue }
        jar.removeAll { $0.name == name && $0.domain == domain && $0.path == path }
        let cookie = JarCookie(name: name, value: value, domain: domain,
                               hostOnly: hostOnly, path: path, secure: secure,
                               expires: expires)
        if !cookie.expired { jar.append(cookie) }
    }
}

private func parseHttpDate(_ v: String) -> Date? {
    let fmts = ["EEE, dd MMM yyyy HH:mm:ss zzz",
                "EEEE, dd-MMM-yy HH:mm:ss zzz",
                "EEE MMM d HH:mm:ss yyyy"]
    for f in fmts {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = f
        if let d = df.date(from: v) { return d }
    }
    return nil
}

/// Split by regex (Dart String.split(RegExp)).
func rxSplit(_ pattern: String, _ s: String) -> [String] {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return [s] }
    let ns = s as NSString
    var out: [String] = []
    var last = 0
    for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
        out.append(ns.substring(with: NSRange(location: last,
                                              length: m.range.location - last)))
        last = m.range.location + m.range.length
    }
    out.append(ns.substring(from: last))
    return out
}

/// Test seam: seed the jar as if [url] had sent Set-Cookie.
func storeCookiesForTest(_ url: String, _ setCookie: String) {
    captureCookies(url: url, respHeaders: ["set-cookie": setCookie])
}

/// Test seam: empty the jar between cases.
func clearCookiesForTest() { jarLock.lock(); jar = []; jarLock.unlock() }

func cookieHeaderFor(_ url: String) -> String? {
    guard let comp = URLComponents(string: url), let host0 = comp.host,
          !host0.isEmpty else { return nil }
    let host = host0.lowercased()
    jarLock.lock()
    jar.removeAll { $0.expired }
    // Longer paths first so a more specific cookie wins a name clash.
    let sorted = jar.sorted { $0.path.count > $1.path.count }
    jarLock.unlock()
    var pairs: [(String, String)] = []
    var seen = Set<String>()
    for c in sorted {
        let hostOk = c.hostOnly ? host == c.domain : domainMatches(host, c.domain)
        if !hostOk { continue }
        if c.secure && (comp.scheme?.lowercased() ?? "") != "https" { continue }
        if !pathMatches(comp.path, c.path) { continue }
        if seen.insert(c.name).inserted { pairs.append((c.name, c.value)) }
    }
    if pairs.isEmpty { return nil }
    return pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
}

/// Referer is ALWAYS sent. Cookies are scoped to [forUrl] only,
/// unless [sessionCookies] is set: stream CDNs demand the watch
/// page's own session cookies on a different CDN host, so
/// playback/download/probe opt in explicitly for the page that
/// issued the stream URL. Nothing else merges jars.
func netHeaders(_ referer: String, forUrl: String? = nil,
                desktopUa: Bool = false,
                sessionCookies: Bool = false) -> [String: String] {
    let forCookies = forUrl.flatMap { cookieHeaderFor($0) }
    let refCookies = sessionCookies ? cookieHeaderFor(referer) : nil
    var jars: [String] = []
    if let forCookies, !jars.contains(forCookies) { jars.append(forCookies) }
    if let refCookies, !jars.contains(refCookies) { jars.append(refCookies) }
    var h: [String: String] = [
        "User-Agent": desktopUa ? kDesktopUA : kUA,
        "Referer": referer.isEmpty ? "https://www.google.com/" : referer,
        "Accept": "text/html,application/xhtml+xml,application/json,*/*",
        "Accept-Language": "en-US,en;q=0.9",
    ]
    // Origin alongside Referer; the KVS tube family expects it on get_file.
    if let origin = originOf(referer) { h["Origin"] = origin }
    if !jars.isEmpty { h["Cookie"] = jars.joined(separator: "; ") }
    return h
}

// MARK: - Cancellation-aware request gates

/// A small FIFO semaphore. Queued requests are removed when their task is
/// cancelled, so a new query does not sit behind stale requests.
final class AsyncGate: @unchecked Sendable {
    private enum State { case notStarted, queued }
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let max: Int
    private var active = 0
    private var waiting: [Waiter] = []
    private var states: [UUID: State] = [:]
    private let lock = NSLock()

    init(_ max: Int) { self.max = max }

    private func register(_ id: UUID) {
        lock.lock(); states[id] = .notStarted; lock.unlock()
    }

    func acquire(timeout: TimeInterval? = nil) async -> Bool {
        let id = UUID()
        register(id)
        let timeoutTask: Task<Void, Never>? = timeout.map { duration in
            Task { [weak self] in
                let nanos = UInt64(Swift.max(0, duration) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled else { return }
                self?.cancel(id)
            }
        }
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enqueue(id, continuation: continuation)
            }
        } onCancel: {
            cancel(id)
        }
        timeoutTask?.cancel()
        return acquired
    }

    private func enqueue(_ id: UUID,
                         continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if states[id] == nil {
            // Cancellation ran before the continuation was installed.
            lock.unlock()
            continuation.resume(returning: false)
        } else if active < max {
            active += 1
            states.removeValue(forKey: id)
            lock.unlock()
            continuation.resume(returning: true)
        } else {
            states[id] = .queued
            waiting.append(Waiter(id: id, continuation: continuation))
            lock.unlock()
        }
    }

    private func cancel(_ id: UUID) {
        lock.lock()
        guard let state = states[id] else { lock.unlock(); return }
        states.removeValue(forKey: id)
        var continuation: CheckedContinuation<Bool, Never>?
        if case .queued = state,
           let index = waiting.firstIndex(where: { $0.id == id }) {
            continuation = waiting.remove(at: index).continuation
        }
        lock.unlock()
        continuation?.resume(returning: false)
    }

    func release() {
        lock.lock()
        while !waiting.isEmpty {
            let waiter = waiting.removeFirst()
            guard states.removeValue(forKey: waiter.id) != nil else { continue }
            lock.unlock()
            waiter.continuation.resume(returning: true)
            return // slot handed directly to the next live waiter
        }
        active = Swift.max(0, active - 1)
        lock.unlock()
    }
}

/// Device-aware budgets. iPhone XS has 4 GB of physical RAM, so it uses
/// the conservative profile: fewer concurrent HTML parses/downloads, fewer
/// thumbnail decodes, and a smaller decoded-image cache. The faster profile
/// is used only on devices with more than 4 GB of physical memory.
struct NOIRResourceBudget: Equatable {
    let isLowMemory: Bool
    let maxConcurrentPageRequests: Int
    let maxConcurrentImageRequests: Int
    let maxConcurrentSearchParses: Int
    let maxConcurrentMirrorChecks: Int
    let maxPageBodyBytes: Int
    let maxImageBytes: Int
    let thumbnailMemoryBytes: Int
    let thumbnailDiskBytes: Int64
    let thumbnailDiskFiles: Int
    let thumbnailPrefetchCount: Int
    let thumbnailMaxPixel: Int
    let maxSearchRawItems: Int
    let maxSearchPoolItems: Int
    let maxSourcePageItems: Int
    let maxCumulativeItems: Int
    let searchPoolEntries: Int
    let searchMemoryEntries: Int

    static func forPhysicalMemory(_ bytes: UInt64) -> NOIRResourceBudget {
        let low = bytes <= 4_294_967_296 // 4 GiB; includes iPhone XS (4 GB).
        return NOIRResourceBudget(
            isLowMemory: low,
            maxConcurrentPageRequests: low ? 10 : 12,
            maxConcurrentImageRequests: low ? 4 : 5,
            maxConcurrentSearchParses: low ? 2 : 4,
            maxConcurrentMirrorChecks: low ? 3 : 5,
            maxPageBodyBytes: low ? 1024 * 1024 : 1500 * 1024,
            maxImageBytes: 8 * 1024 * 1024,
            thumbnailMemoryBytes: low ? 24 * 1024 * 1024 : 40 * 1024 * 1024,
            thumbnailDiskBytes: low ? 80 * 1024 * 1024 : 112 * 1024 * 1024,
            thumbnailDiskFiles: low ? 120 : 160,
            thumbnailPrefetchCount: low ? 0 : 2,
            thumbnailMaxPixel: low ? 480 : 720,
            maxSearchRawItems: low ? 600 : 1000,
            maxSearchPoolItems: low ? 480 : 800,
            maxSourcePageItems: low ? 48 : 64,
            maxCumulativeItems: low ? 48 : 64,
            searchPoolEntries: low ? 2 : 3,
            searchMemoryEntries: low ? 6 : 10
        )
    }

    static let current = NOIRResourceBudget.forPhysicalMemory(
        ProcessInfo.processInfo.physicalMemory)
}

let kMaxConcurrentPageRequests = NOIRResourceBudget.current.maxConcurrentPageRequests
let kMaxConcurrentImageRequests = NOIRResourceBudget.current.maxConcurrentImageRequests
let kMaxThumbnailProgressUpdates = 2
private let pageGate = AsyncGate(kMaxConcurrentPageRequests)

/// Thumbnail traffic has its own conservative budget and cannot starve search.
private let imageGate = AsyncGate(kMaxConcurrentImageRequests)

/// Largest HTML/search page body we read; lower on 4 GB devices to bound DOM memory.
let kMaxBody = NOIRResourceBudget.current.maxPageBodyBytes
/// Hard cap for one binary response (AES segment / manifest / key).
let kMaxSegmentBytes = 16 * 1024 * 1024

// MARK: - Streaming fetch with byte cap

private struct RawResponse: Sendable {
    let status: Int
    let headers: [String: String] // lowercased keys
    let data: Data
    let finalUrl: String
    let oversize: Bool
}

private enum FetchRace: Sendable {
    case response(RawResponse?)
    case timeout
}

private final class FetchDelegate: NSObject, URLSessionDataDelegate,
    @unchecked Sendable {
    private let cap: Int
    private var data = Data()
    private var status = 0
    private var headers: [String: String] = [:]
    private var finalUrl = ""
    private var oversize = false
    private var finished = false
    private var continuation: CheckedContinuation<RawResponse?, Never>?
    private var dataTask: URLSessionDataTask?
    private var nextProgressBytes = 32 * 1024
    private var progressEmissions = 0
    private let onProgress: (@Sendable (Data) -> Void)?
    private let lock = NSLock()

    init(cap: Int, onProgress: (@Sendable (Data) -> Void)? = nil) {
        self.cap = cap
        self.onProgress = onProgress
    }

    func run(session: URLSession, request: URLRequest) async -> RawResponse? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                let task = session.dataTask(with: request)
                lock.lock()
                let alreadyFinished = finished
                if !alreadyFinished {
                    continuation = c
                    dataTask = task
                }
                lock.unlock()
                if alreadyFinished {
                    task.cancel()
                    c.resume(returning: nil)
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        lock.lock()
        let task = dataTask
        lock.unlock()
        task?.cancel()
        finish(nil)
    }

    private func finish(_ value: RawResponse?) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            status = http.statusCode
            finalUrl = http.url?.absoluteString ?? ""
            for (k, v) in http.allHeaderFields {
                headers[String(describing: k).lowercased()] = String(describing: v)
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive chunk: Data) {
        var preview: Data?
        var cappedResponse: RawResponse?
        lock.lock()
        if data.count < cap {
            data.append(chunk.prefix(cap - data.count))
        }
        // At most two progressive snapshots: one early preview and one
        // refinement. The previous adaptive callback decoded the same poster
        // many times and competed with SwiftUI scrolling on 4 GB devices.
        if self.onProgress != nil
            && progressEmissions < kMaxThumbnailProgressUpdates
            && data.count >= nextProgressBytes {
            preview = Data(data.prefix(min(data.count, 512 * 1024)))
            progressEmissions += 1
            nextProgressBytes = 256 * 1024
        }
        if data.count >= cap {
            // get() accepts a capped prefix; getBytes() rejects oversize.
            if chunk.count > 0 && data.count == cap { oversize = true }
            cappedResponse = RawResponse(status: status, headers: headers,
                                          data: data, finalUrl: finalUrl,
                                          oversize: oversize)
        }
        lock.unlock()
        if let preview { onProgress?(preview) }
        if let cappedResponse {
            dataTask.cancel()
            finish(cappedResponse)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if error != nil && status == 0 {
            finish(nil)
        } else {
            finish(RawResponse(status: status, headers: headers, data: data,
                               finalUrl: finalUrl, oversize: false))
        }
    }
}

private func makeSession(delegate: FetchDelegate) -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.httpCookieStorage = nil
    cfg.httpShouldSetCookies = false
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    cfg.urlCache = nil
    return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
}

/// Enforce a real wall-clock deadline. URLRequest.timeoutInterval is an
/// idle-data timeout on Apple platforms, so a server that trickles bytes can
/// otherwise keep a search request alive far beyond the requested budget.
private func rawFetch(_ request: URLRequest, cap: Int,
                      timeout: TimeInterval? = nil,
                      onProgress: (@Sendable (Data) -> Void)? = nil) async -> RawResponse? {
    let budget = timeout ?? request.timeoutInterval
    guard budget.isFinite, budget > 0 else { return nil }

    let delegate = FetchDelegate(cap: cap, onProgress: onProgress)
    let session = makeSession(delegate: delegate)
    let fetchTask = Task {
        await delegate.run(session: session, request: request)
    }
    let nanos = UInt64(max(0.01, budget) * 1_000_000_000)

    let result = await withTaskCancellationHandler {
        await withTaskGroup(of: FetchRace.self) { group in
            group.addTask { .response(await fetchTask.value) }
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return .timeout
                }
                return .timeout
            }

            let winner = await group.next() ?? .timeout
            group.cancelAll()
            switch winner {
            case .response(let response):
                if response == nil { delegate.cancel() }
                return response
            case .timeout:
                delegate.cancel()
                fetchTask.cancel()
                return nil
            }
        }
    } onCancel: {
        delegate.cancel()
        fetchTask.cancel()
    }

    session.finishTasksAndInvalidate()
    return result
}

// MARK: - Net

enum Net {
    static func headers(_ referer: String, forUrl: String? = nil,
                        desktopUa: Bool = false,
                        sessionCookies: Bool = false) -> [String: String] {
        netHeaders(referer, forUrl: forUrl, desktopUa: desktopUa,
                   sessionCookies: sessionCookies)
    }

    static func get(_ url: String, referer: String = "",
                    timeout: TimeInterval = 6,
                    queueTimeout: TimeInterval? = nil,
                    maxBytes: Int = kMaxBody,
                    cancelled: (() -> Bool)? = nil,
                    desktopUa: Bool = false,
                    extraHeaders: [String: String] = [:])
        async -> (status: Int, body: String, finalUrl: String)? {
        let startedAt = Date()
        guard await pageGate.acquire(timeout: queueTimeout ?? timeout) else { return nil }
        defer { pageGate.release() }
        if Task.isCancelled || cancelled?() == true { return nil }
        // Existing callers retain a single total budget. Search may provide a
        // separate bounded queue wait so a later source wave can still get a
        // request timeout after the current gate occupants finish.
        let remaining = queueTimeout == nil
            ? timeout - Date().timeIntervalSince(startedAt) : timeout
        guard remaining > 0.05, let u = URL(string: url) else { return nil }
        NetStats.beginPageGet()
        defer { NetStats.endPageGet() }
        var req = URLRequest(url: u)
        req.timeoutInterval = remaining
        var h = netHeaders(referer.isEmpty ? url : referer, forUrl: url,
                           desktopUa: desktopUa)
        for (k, v) in extraHeaders { h[k] = v }
        for (k, v) in h { req.setValue(v, forHTTPHeaderField: k) }
        guard let r = await rawFetch(req, cap: maxBytes, timeout: remaining) else {
            Diag.note("net.get", URLError(.unknown))
            return nil
        }
        captureCookies(url: url, respHeaders: r.headers)
        if r.status < 200 || r.status >= 400 { return nil }
        let body = String(decoding: r.data, as: UTF8.self) // allowMalformed
        return (r.status, body, r.finalUrl.isEmpty ? url : r.finalUrl)
    }

    /// POST a JSON body (per-site player APIs). Same gate, cookie jar
    /// and referer rules as get.
    static func postJson(_ url: String, _ body: [String: Any],
                         referer: String = "",
                         extraHeaders: [String: String] = [:],
                         timeout: TimeInterval = 10)
        async -> (status: Int, body: String, finalUrl: String)? {
        let startedAt = Date()
        guard await pageGate.acquire(timeout: timeout) else { return nil }
        defer { pageGate.release() }
        let remaining = timeout - Date().timeIntervalSince(startedAt)
        guard !Task.isCancelled, remaining > 0.05, let u = URL(string: url),
              let payload = try? JSONSerialization.data(withJSONObject: body)
        else { return nil }
        NetStats.beginPageGet()
        defer { NetStats.endPageGet() }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.httpBody = payload
        req.timeoutInterval = remaining
        var h = netHeaders(referer.isEmpty ? url : referer, forUrl: url)
        h["Content-Type"] = "application/json"
        for (k, v) in extraHeaders { h[k] = v }
        for (k, v) in h { req.setValue(v, forHTTPHeaderField: k) }
        guard let r = await rawFetch(req, cap: kMaxBody, timeout: remaining) else {
            Diag.note("net.get", URLError(.unknown))
            return nil
        }
        captureCookies(url: url, respHeaders: r.headers)
        if r.status < 200 || r.status >= 400 { return nil }
        return (r.status, String(decoding: r.data, as: UTF8.self),
                r.finalUrl.isEmpty ? url : r.finalUrl)
    }

    /// Raw-bytes GET for binary player APIs (AES key/manifest,
    /// encrypted segments). Nil on non-2xx/3xx, error, or oversize.
    /// Page gate: player traffic shares the search budget.
    static func getBytes(_ url: String, referer: String = "",
                         timeout: TimeInterval = 15,
                         extraHeaders: [String: String] = [:],
                         maxBytes: Int = kMaxSegmentBytes) async -> Data? {
        await getBytes(url, referer: referer, timeout: timeout,
                       extraHeaders: extraHeaders, maxBytes: maxBytes,
                       gate: pageGate)
    }

    /// Thumbnail GET on the separate image gate (see imageGate).
    /// Headers/cookies/referer identical to getBytes — Dart's
    /// CachedNetworkImage sends headers(referer, forUrl: thumb),
    /// which is exactly netHeaders below.
    static func getImageBytes(
        _ url: String, referer: String = "", timeout: TimeInterval = 5,
        maxBytes: Int = 8 * 1024 * 1024,
        onProgress: (@Sendable (Data) -> Void)? = nil
    ) async -> Data? {
        await getBytes(url, referer: referer, timeout: timeout,
                       maxBytes: maxBytes, gate: imageGate,
                       onProgress: onProgress)
    }

    private static func getBytes(_ url: String, referer: String,
                                 timeout: TimeInterval,
                                 extraHeaders: [String: String] = [:],
                                 maxBytes: Int,
                                 gate: AsyncGate,
                                 onProgress: (@Sendable (Data) -> Void)? = nil) async -> Data? {
        let startedAt = Date()
        guard await gate.acquire(timeout: timeout) else { return nil }
        defer { gate.release() }
        let remaining = timeout - Date().timeIntervalSince(startedAt)
        guard !Task.isCancelled, remaining > 0.05, let u = URL(string: url) else { return nil }
        NetStats.beginPageGet()
        defer { NetStats.endPageGet() }
        var req = URLRequest(url: u)
        req.timeoutInterval = remaining
        var h = netHeaders(referer.isEmpty ? url : referer, forUrl: url)
        for (k, v) in extraHeaders { h[k] = v }
        for (k, v) in h { req.setValue(v, forHTTPHeaderField: k) }
        // cap+1 so an exactly-maxBytes body is not flagged oversize
        // (Dart fails only when length > maxBytes).
        guard let r = await rawFetch(req, cap: maxBytes + 1, timeout: remaining, onProgress: onProgress) else {
            Diag.note("net.get", URLError(.unknown))
            return nil
        }
        captureCookies(url: url, respHeaders: r.headers)
        if r.status < 200 || r.status >= 400 { return nil }
        if r.data.count > maxBytes {
            Diag.note("net.getBytes.oversize",
                      NSError(domain: "net", code: 1), status: r.status)
            return nil
        }
        return r.data
    }

    // MARK: Probe

    typealias ProbeResult = (ok: Bool, type: String, bytes: Int, head: [UInt8])

    private static let probeLock = NSLock()
    private static var probeCache: [String: ProbeResult] = [:]
    private static var probeCacheOrder: [String] = []
    private static var probeFlight: [String: (gen: Int, task: Task<ProbeResult, Never>)] = [:]
    private static var probeGen = 0

    /// Invalidate cached AND in-flight probes: a Retry after expiry
    /// must not join a probe started before invalidation, and that
    /// probe's verdict must not repopulate the cache afterwards.
    static func clearProbeCache() {
        probeLock.lock()
        probeGen += 1
        probeCache = [:]
        probeCacheOrder = []
        probeFlight = [:]
        probeLock.unlock()
    }

    static func probe(url: String, referer: String) async -> ProbeResult {
        await probe(url, referer)
    }

    /// Validate a stream URL without downloading it: one 512-byte
    /// Range GET (enough for ftyp/#EXTM3U, image magics, TS sync at
    /// 0/188/376). Results cached, in-flight deduped: the same stream
    /// URL is never re-requested by probing.
    static func probe(_ url: String, _ referer: String) async -> ProbeResult {
        probeLock.lock()
        if let hit = probeCache[url] {
            probeLock.unlock()
            return hit
        }
        if let flight = probeFlight[url] {
            probeLock.unlock()
            return await flight.task.value
        }
        let gen = probeGen
        let task = Task<ProbeResult, Never> {
            let r = await probeOnce(url, referer)
            probeLock.lock()
            if gen == probeGen {
                if probeCache[url] == nil { probeCacheOrder.append(url) }
                probeCache[url] = r
                while probeCache.count > 200, let first = probeCacheOrder.first {
                    probeCacheOrder.removeFirst()
                    probeCache.removeValue(forKey: first)
                }
            }
            if probeFlight[url]?.gen == gen {
                probeFlight.removeValue(forKey: url)
            }
            probeLock.unlock()
            return r
        }
        probeFlight[url] = (gen, task)
        probeLock.unlock()
        return await task.value
    }

    private static func probeOnce(_ url: String, _ referer: String) async -> ProbeResult {
        NetStats.beginProbe()
        defer { NetStats.endProbe() }
        guard let u = URL(string: url) else { return (false, "", 0, []) }
        var req = URLRequest(url: u)
        req.timeoutInterval = 3
        var h = netHeaders(referer, forUrl: url, sessionCookies: true)
        h["Range"] = "bytes=0-511"
        for (k, v) in h { req.setValue(v, forHTTPHeaderField: k) }
        guard let r = await rawFetch(req, cap: 512, timeout: 3) else { return (false, "", 0, []) }
        captureCookies(url: url, respHeaders: r.headers)
        let type = (r.headers["content-type"] ?? "").lowercased()
        if r.status == 403 || r.status == 404 || r.status == 410 {
            return (false, type, 0, [])
        }
        var total = 0
        if let m = rxFirst(#"/(\d+)"#, r.headers["content-range"] ?? ""),
           let v = Int(m[1] ?? "") {
            total = v
        }
        if total == 0 { total = Int(r.headers["content-length"] ?? "") ?? 0 }
        let head = [UInt8](r.data.prefix(512))
        let ok = (r.status == 200 || r.status == 206)
            && !type.hasPrefix("image/")
            && !hasImageMagic(head)
            && (isVideoType(type, url) || hasVideoMagic(head))
        return (ok, type, total, head)
    }
}

/// Dart top-level names.
func clearProbeCache() { Net.clearProbeCache() }
func probe(_ url: String, _ referer: String) async -> Net.ProbeResult {
    await Net.probe(url, referer)
}

private func isVideoType(_ type: String, _ url: String) -> Bool {
    if type.contains("video/") || type.contains("mpegurl")
        || type.contains("octet-stream") {
        return true
    }
    // Some CDNs serve mp4 as text/plain; trust the extension then.
    if (type.isEmpty || type.contains("text/plain"))
        && rxHas(#"\.(mp4|m3u8|webm)(\?|$)"#, url.lowercased()) {
        return true
    }
    return false
}

/// Image magics (GIF/PNG/JPEG/WebP): placeholder/poster bodies that
/// must never probe as video. GIF starts 'GIF8' — its 'G' is 0x47,
/// the MPEG-TS sync byte, which false-accepted placeholders.
func hasImageMagic(_ head: [UInt8]) -> Bool {
    if head.count >= 4 && Array(head[0..<4]) == Array("GIF8".utf8) { return true }
    if head.count >= 4 && head[0] == 0x89 && head[1] == 0x50
        && head[2] == 0x4E && head[3] == 0x47 { return true } // PNG
    if head.count >= 3 && head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF {
        return true // JPEG
    }
    if head.count >= 12 && Array(head[0..<4]) == Array("RIFF".utf8)
        && Array(head[8..<12]) == Array("WEBP".utf8) { return true }
    return false
}

/// Magic bytes: mp4/mov 'ftyp' box at offset 4, HLS '#EXTM3U', or
/// MPEG-TS sync 0x47 at 0 AND 188 AND 376 (a lone first 0x47 also
/// matches 'G' of GIF/text bodies).
func hasVideoMagic(_ head: [UInt8]) -> Bool {
    if head.count >= 8 && Array(head[4..<8]) == Array("ftyp".utf8) { return true }
    if head.count >= 7 && Array(head[0..<7]) == Array("#EXTM3U".utf8) { return true }
    return head.count > 376 && head[0] == 0x47 && head[188] == 0x47
        && head[376] == 0x47
}
