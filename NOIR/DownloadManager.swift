import Foundation
import Combine

/// Port of download.dart (DownloadEngine + Downloads merged into the
/// one app singleton; the Dart engine's injectable directory/resolver
/// were test seams).
///
/// Explicit download lifecycle:
///   downloading -> paused    (pause: stream stopped, .part kept)
///   paused      -> downloading (resume: fresh URL + Range request)
///   downloading -> failed    (network/HTTP error: .part kept for retry)
///   failed      -> downloading (retry resumes from the .part size)
///   downloading/paused/failed -> cancelled (.part deleted, task removed)
///   downloading -> done      (.part renamed to the final file)
enum DownloadState {
    case downloading, paused, failed, done, cancelled
}

final class DownloadTask: ObservableObject, Identifiable {
    let video: VideoItem
    var id: String { video.key }

    @Published var state: DownloadState = .downloading
    @Published var progress: Double = 0
    /// Bytes safely on disk in the .part file (or the final file when
    /// done). Published at Dart's notify points (whole-percent change
    /// or >=256KB growth sequential; 250ms parallel/HLS), not per chunk.
    @Published var downloadedBytes: Int64 = 0
    /// Full size when the server told us; 0 = unknown.
    @Published var totalBytes: Int64 = 0
    /// Honest note about the last attempt, e.g. the server ignored the
    /// Range request and the download restarted from the beginning.
    @Published var notice: String?
    /// Short failure reason when state is .failed.
    @Published var error: String?
    /// Smoothed download speed, bytes/sec (0 when not downloading).
    @Published var bytesPerSecond: Double = 0
    /// True between a pause/cancel tap and the stream actually stopping.
    /// Guards the buttons against double-tap races during cleanup.
    @Published var stopping = false

    init(video: VideoItem) { self.video = video }

    /// Dart name for downloadedBytes.
    var receivedBytes: Int64 {
        get { downloadedBytes }
        set { downloadedBytes = newValue; syncProgress() }
    }

    func syncProgress() {
        if state == .done { progress = 1 }
        else if totalBytes <= 0 { progress = 0 }
        else { progress = min(max(Double(downloadedBytes) / Double(totalBytes), 0), 1) }
    }

    var percent: Int { Int(progress * 100) } // floor for progress >= 0

    /// Estimated seconds left at the current speed, nil if unknown.
    var etaSeconds: Int? {
        guard state == .downloading, bytesPerSecond > 0,
              totalBytes > downloadedBytes else { return nil }
        return Int(ceil(Double(totalBytes - downloadedBytes) / bytesPerSecond))
    }

    var speedLabel: String {
        bytesPerSecond <= 0
            ? ""
            : "\(Downloads.formatBytes(Int64(bytesPerSecond.rounded())))/s"
    }

    var done: Bool { state == .done }
    var failed: Bool { state == .failed }
    var paused: Bool { state == .paused }
    var isActive: Bool {
        state == .downloading || state == .paused || state == .failed
    }
}

/// A resolved, directly downloadable URL plus the headers it needs
/// (Referer above all). Produced fresh on every resume: stream tokens
/// expire, so a paused download must never reuse a stale URL.
struct DownloadTarget {
    let url: String
    var headers: [String: String] = [:]
    /// True when url is an m3u8 playlist: segments are downloaded,
    /// decrypted when needed and concatenated instead of one GET.
    var hls = false
    /// Quality setting for HLS variant selection: auto | high | low.
    var quality = "auto"
}

private enum StopKind { case pause, cancel }

private enum DownloadFailure: Error {
    case message(String)
    case http(Int)
    case timeout
    case network
    case stopped
    /// Internal sentinel: the response validator recorded a decision
    /// (restart/finalize/fail) instead of streaming the body.
    case decision
}

/// Bookkeeping for one in-flight attempt. The attempt task owns the
/// fetchers and file handles; pause/cancel only signal it, so cleanup
/// happens in exactly one place.
private final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var _stopKind: StopKind?
    private var fetchers: [ObjectIdentifier: HTTPStream] = [:]
    var task: Task<Void, Never>?

    var stopKind: StopKind? { lock.lock(); defer { lock.unlock() }; return _stopKind }
    var stopRequested: Bool { stopKind != nil }

    func register(_ f: HTTPStream) {
        lock.lock(); fetchers[ObjectIdentifier(f)] = f; lock.unlock()
        if stopRequested { f.cancel() }
    }

    func unregister(_ f: HTTPStream) {
        lock.lock(); fetchers[ObjectIdentifier(f)] = nil; lock.unlock()
    }

    func requestStop(_ kind: StopKind) {
        lock.lock()
        // Cancel wins over an in-progress pause; a second pause is a no-op.
        if _stopKind == .cancel || _stopKind == kind { lock.unlock(); return }
        _stopKind = kind
        let live = Array(fetchers.values)
        lock.unlock()
        // Cancelling the tasks aborts pending requests and the sockets
        // under the response streams, so pause does not wait on network.
        for f in live { f.cancel() }
    }
}

/// One streaming GET/HEAD over URLSession with Dart's timeouts:
/// headerTimeout to first response, idleTimeout of body inactivity.
/// The validator runs on the response before any body byte is handed
/// to onData; returning a failure cancels the body and throws it.
private final class HTTPStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var session: URLSession?
    private var dataTask: URLSessionDataTask?
    private var response: HTTPURLResponse?
    private var validate: ((HTTPURLResponse) -> DownloadFailure?)?
    private var onData: ((Data) -> Void)?
    private var finished = false
    private var cancelled = false
    private var forcedFailure: DownloadFailure?
    private var headerWork: DispatchWorkItem?
    private var idleWork: DispatchWorkItem?
    private let idleTimeout: TimeInterval

    init(idleTimeout: TimeInterval) { self.idleTimeout = idleTimeout }

    func perform(request: URLRequest, headerTimeout: TimeInterval,
                 validate: @escaping (HTTPURLResponse) -> DownloadFailure?,
                 onData: @escaping (Data) -> Void) async throws -> HTTPURLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let config = URLSessionConfiguration.ephemeral
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.timeoutIntervalForResource = 7 * 24 * 3600
                // Cookies travel only via Net.headers (scoped jar); the
                // session must not add or store its own.
                config.httpCookieStorage = nil
                config.httpShouldSetCookies = false
                let queue = OperationQueue()
                queue.maxConcurrentOperationCount = 1
                let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
                var req = request
                req.timeoutInterval = 3600 // our header/idle timers govern
                let task = session.dataTask(with: req)
                lock.lock()
                continuation = cont
                self.session = session
                dataTask = task
                self.validate = validate
                self.onData = onData
                let wasCancelled = cancelled
                lock.unlock()
                let work = DispatchWorkItem { [weak self] in
                    self?.forceFail(.timeout)
                }
                headerWork = work
                DispatchQueue.global().asyncAfter(deadline: .now() + headerTimeout, execute: work)
                task.resume()
                if wasCancelled { task.cancel() }
            }
        } onCancel: {
            cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = dataTask
        lock.unlock()
        task?.cancel()
    }

    private func forceFail(_ failure: DownloadFailure) {
        lock.lock()
        if forcedFailure == nil { forcedFailure = failure }
        let task = dataTask
        lock.unlock()
        task?.cancel()
    }

    private func armIdle() {
        idleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.forceFail(.timeout) }
        idleWork = work
        DispatchQueue.global().asyncAfter(deadline: .now() + idleTimeout, execute: work)
    }

    private func finish(_ result: Result<HTTPURLResponse, Error>) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        let cont = continuation
        continuation = nil
        let session = self.session
        self.session = nil
        lock.unlock()
        headerWork?.cancel()
        idleWork?.cancel()
        session?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        headerWork?.cancel()
        guard let http = response as? HTTPURLResponse else {
            finish(.failure(DownloadFailure.network))
            completionHandler(.cancel)
            return
        }
        lock.lock()
        self.response = http
        let validate = self.validate
        lock.unlock()
        if let failure = validate?(http) {
            finish(.failure(failure))
            completionHandler(.cancel)
            return
        }
        armIdle()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        armIdle()
        lock.lock()
        let onData = self.onData
        lock.unlock()
        onData?(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let forced = forcedFailure
        let wasCancelled = cancelled
        let response = self.response
        lock.unlock()
        if let forced {
            finish(.failure(forced))
        } else if let error {
            let urlError = error as? URLError
            if wasCancelled || urlError?.code == .cancelled {
                finish(.failure(DownloadFailure.stopped))
            } else if urlError?.code == .timedOut {
                finish(.failure(DownloadFailure.timeout))
            } else {
                finish(.failure(DownloadFailure.network))
            }
        } else if let response {
            finish(.success(response))
        } else {
            finish(.failure(DownloadFailure.network))
        }
    }
}

/// Smoothed speed meter (Dart: 500ms windows, 0.6/0.4 blend).
private struct SpeedMeter {
    var bytes: Int64 = 0
    var at = Date()
    var current: Double = 0

    mutating func add(_ delta: Int64, now: Date = Date()) {
        bytes += delta
        let dt = now.timeIntervalSince(at)
        if dt >= 0.5 {
            let instant = Double(bytes) / dt
            current = current == 0 ? instant : current * 0.6 + instant * 0.4
            bytes = 0
            at = now
        }
    }
}

/// The app-wide download manager: real documents directory, stream
/// resolution (fresh on resume so tokens are current), Store
/// bookkeeping. Main-thread confined like Dart's single isolate;
/// network/file callbacks hop back to the main actor for state.
///
/// TODO(live-activity): NOT ported this pass, deliberately. Flutter
/// had ios/DownloadActivity (widget extension) + AppDelegate
/// ActivityKit code behind the flow/native liveUpdate/liveEnd
/// channel; adding an extension target to the Xcode project is
/// unverifiable here, so no Live Activity is shown and the plist
/// declaration is being removed by the design pass. To restore:
/// add the extension target + DownloadAttributes, re-declare
/// NSSupportsLiveActivities, and drive Activity updates from
/// taskUpdated/notifyProgress below (the hook points).
final class Downloads: ObservableObject {
    static let shared = Downloads()
    /// Dart name.
    static var instance: Downloads { shared }

    @Published private(set) var tasks: [DownloadTask] = []

    /// Response-header and body-inactivity limits.
    var headerTimeout: TimeInterval = 20
    var idleTimeout: TimeInterval = 30
    /// Files at least this large download over parallel ranged
    /// connections: many CDNs throttle per connection, so one stream
    /// crawls at a few MB/s on a fast link while 6 ranges use it.
    var parallelThreshold: Int64 = 16 * 1024 * 1024
    var chunkSize: Int64 = 4 * 1024 * 1024
    var parallelWorkers = 6

    private var runs: [String: RunState] = [:]
    /// In-flight .part cleanup per video key. A new download for the
    /// same video waits for it, so an old cancel can never delete the
    /// partial file a newer attempt just started writing.
    private var cleanup: [String: Task<Void, Never>] = [:]
    private var cleanupTokens: [String: UUID] = [:]
    private var deleting: Set<String> = []
    private var sizeValues: [String: Int64?] = [:]

    private init() {}

    // MARK: File naming

    /// Stable file name across launches (FNV-1a over the key's UTF-16
    /// code units, exactly as Dart), so a downloaded video can be
    /// found and played offline.
    static func fileNameFor(_ video: VideoItem) -> String {
        var h: UInt32 = 0x811c9dc5
        for c in video.key.utf16 {
            h ^= UInt32(c)
            h = h &* 0x01000193
        }
        return "noir_\(String(h, radix: 16)).mp4"
    }

    /// "512 B" / "840 KB" / "12.4 MB" / "1.2 GB" (binary units).
    static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(bytes) / 1024
        var unit = 0
        while value >= 1024 && unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        var text = unit == 0
            ? String(format: "%.0f", value)
            : String(format: "%.1f", value)
        if text.hasSuffix(".0") { text = String(text.dropLast(2)) }
        return "\(text) \(units[unit])"
    }

    private var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private func baseName(_ video: VideoItem) -> String {
        String(Self.fileNameFor(video).dropLast(4)) // strip .mp4
    }

    private func finalFile(_ video: VideoItem) -> URL {
        directory.appendingPathComponent(Self.fileNameFor(video))
    }

    private func partFile(_ video: VideoItem) -> URL {
        directory.appendingPathComponent(Self.fileNameFor(video) + ".part")
    }

    private func dlMetaFile(_ video: VideoItem) -> URL {
        directory.appendingPathComponent(baseName(video) + ".dl.json")
    }

    private func metaFile(_ video: VideoItem) -> URL {
        directory.appendingPathComponent(baseName(video) + ".hls.json")
    }

    private func tsFile(_ video: VideoItem) -> URL {
        directory.appendingPathComponent(baseName(video) + ".ts")
    }

    // MARK: Queries

    func task(for video: VideoItem) -> DownloadTask? {
        tasks.first { $0.video.key == video.key }
    }

    /// Dart name.
    func taskFor(_ video: VideoItem) -> DownloadTask? { task(for: video) }

    private func localFileSync(_ video: VideoItem) -> URL? {
        for ext in ["mp4", "ts"] {
            let f = directory.appendingPathComponent("\(baseName(video)).\(ext)")
            if let size = fileSize(f), size > 0 { return f }
        }
        return nil
    }

    /// The completed file on disk, or nil. Used for offline playback.
    func localFile(_ video: VideoItem) async -> URL? { localFileSync(video) }

    func isDownloaded(_ video: VideoItem) -> Bool { localFileSync(video) != nil }

    /// Actual size of the completed (.mp4) file, read once and cached
    /// (the file only changes through this manager, which invalidates
    /// the cache). Nil when the file is missing.
    func completedSize(_ video: VideoItem) async -> Int64? {
        if let cached = sizeValues[video.key] { return cached }
        let size = fileSize(finalFile(video))
        sizeValues[video.key] = size
        return size
    }

    /// Synchronous peek at a previously read size, for first paint.
    func peekCompletedSize(_ video: VideoItem) -> Int64? {
        sizeValues[video.key] ?? nil
    }

    private func invalidateSize(_ video: VideoItem) {
        sizeValues[video.key] = nil
    }

    private func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
            .int64Value
    }

    private func deleteIfExists(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Hooks (Store bookkeeping; TODO(live-activity) hook point)

    @MainActor
    private func taskUpdated(_ task: DownloadTask) {
        if task.state == .done {
            Store.shared.addDownload(task.video)
        }
    }

    @MainActor
    private func completedDeleted(_ video: VideoItem) {
        Store.shared.removeDownload(video)
    }

    @MainActor
    private func transition(_ task: DownloadTask, _ state: DownloadState) {
        task.state = state
        task.stopping = false
        task.syncProgress()
        taskUpdated(task)
        objectWillChange.send()
    }

    @MainActor
    private func notifyProgress(_ task: DownloadTask) {
        taskUpdated(task)
        objectWillChange.send()
    }

    // MARK: Public lifecycle (fire-and-forget; *Async await the attempt)

    func download(_ v: VideoItem) {
        Task { @MainActor in await self.downloadAsync(v) }
    }

    func pause(_ t: DownloadTask) {
        Task { @MainActor in await self.pauseAsync(t) }
    }

    func resume(_ t: DownloadTask) {
        Task { @MainActor in await self.resumeAsync(t) }
    }

    func cancel(_ t: DownloadTask) {
        Task { @MainActor in await self.cancelAsync(t) }
    }

    /// Start a download, or resume/retry the existing task for this
    /// video. Double-taps while downloading join the in-flight attempt
    /// instead of starting a second one. Completes when the attempt
    /// ends (done, paused, failed or cancelled); never throws.
    @MainActor
    func downloadAsync(_ video: VideoItem) async {
        if let pending = cleanup[video.key] {
            await pending.value
            await downloadAsync(video)
            return
        }
        if let existing = task(for: video) {
            switch existing.state {
            case .downloading:
                await runs[video.key]?.task?.value
                return
            case .paused, .failed:
                await resumeAsync(existing)
                return
            case .done:
                // Marked done but the file vanished (deleted outside
                // the app): download it again instead of pretending.
                if localFileSync(video) != nil { return }
                tasks.removeAll { $0 === existing }
                invalidateSize(video)
                await downloadAsync(video)
                return
            case .cancelled:
                tasks.removeAll { $0 === existing }
            }
        }
        let task = DownloadTask(video: video)
        tasks.insert(task, at: 0)
        await launch(task, fresh: false).value
    }

    /// Resume a paused download or retry a failed one. The stream URL
    /// is re-resolved fresh and the request carries Range: bytes=<part>-.
    @MainActor
    func resumeAsync(_ task: DownloadTask) async {
        if task.state == .downloading {
            await runs[task.video.key]?.task?.value
            return
        }
        guard task.state == .paused || task.state == .failed else { return }
        await launch(task, fresh: true).value
    }

    /// Stop reading the stream, keep the .part file and the progress.
    /// Completes once the sink is flushed and the state is paused.
    @MainActor
    func pauseAsync(_ task: DownloadTask) async {
        guard task.state == .downloading, let run = runs[task.video.key] else { return }
        task.stopping = true
        objectWillChange.send()
        run.requestStop(.pause)
        await run.task?.value
    }

    /// Stop (if running), delete the .part file and remove the task.
    /// Works for downloading, paused and failed tasks; a completed
    /// download is removed through deleteDownload instead.
    @MainActor
    func cancelAsync(_ task: DownloadTask) async {
        switch task.state {
        case .done, .cancelled:
            return
        case .downloading:
            guard let run = runs[task.video.key] else { return }
            task.stopping = true
            objectWillChange.send()
            run.requestStop(.cancel)
            await run.task?.value
        case .paused, .failed:
            // Claim synchronously (racing resume/cancel sees
            // cancelled), but the task stays listed and cleanup gates
            // any restart until the .part deletion has finished.
            task.state = .cancelled
            task.syncProgress()
            let video = task.video
            let work = Task<Void, Never> { [weak self] in
                guard let self else { return }
                self.deleteIfExists(self.partFile(video))
                self.deleteIfExists(self.metaFile(video))
                self.deleteIfExists(self.dlMetaFile(video))
            }
            let token = UUID()
            cleanup[video.key] = work
            cleanupTokens[video.key] = token
            await work.value
            if cleanupTokens[video.key] == token {
                cleanup[video.key] = nil
                cleanupTokens[video.key] = nil
            }
            tasks.removeAll { $0 === task }
            task.receivedBytes = 0
            taskUpdated(task)
            objectWillChange.send()
        }
    }

    /// Delete a completed download: file from disk, task (if any) and
    /// the persisted Store entry. Returns false when an
    /// active/paused/failed task owns the video (cancel it first) or a
    /// delete is already in flight.
    @MainActor
    func deleteDownload(_ video: VideoItem) async -> Bool {
        guard deleting.insert(video.key).inserted else { return false }
        defer { deleting.remove(video.key) }
        if let task = task(for: video), task.isActive { return false }
        deleteIfExists(finalFile(video))
        deleteIfExists(partFile(video))
        deleteIfExists(metaFile(video))
        deleteIfExists(dlMetaFile(video))
        deleteIfExists(tsFile(video))
        tasks.removeAll { $0.video.key == video.key }
        invalidateSize(video)
        completedDeleted(video)
        objectWillChange.send()
        return true
    }

    @MainActor
    private func launch(_ task: DownloadTask, fresh: Bool) -> Task<Void, Never> {
        let run = RunState()
        runs[task.video.key] = run
        task.error = nil
        invalidateSize(task.video)
        transition(task, .downloading)
        let attempt = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.attempt(task, run: run, fresh: fresh)
            if self.runs[task.video.key] === run {
                self.runs[task.video.key] = nil
            }
        }
        run.task = attempt
        return attempt
    }

    // MARK: Resolution

    @MainActor
    private func resolveTarget(_ video: VideoItem, fresh: Bool) async throws -> DownloadTarget {
        if fresh { Streams.invalidate(video.url) }
        let res = await Streams.resolve(pageUrl: video.url, expectedSeconds: video.seconds)
        // Progressive mp4 first; otherwise the HLS playlist, whose
        // segments the engine downloads and concatenates.
        let cand = res.candidates.first {
            !$0.hls && ($0.progressive || $0.url.lowercased().contains(".mp4"))
        } ?? res.candidates.first { $0.hls }
        guard let cand else {
            throw DownloadFailure.message("No downloadable stream found")
        }
        return DownloadTarget(
            url: cand.url,
            headers: Net.headers(cand.referer.isEmpty ? video.url : cand.referer,
                                 forUrl: cand.url, sessionCookies: true),
            hls: cand.hls,
            quality: Store.shared.quality)
    }

    private func request(_ url: String, headers: [String: String],
                         method: String = "GET", range: String? = nil) -> URLRequest? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        return req
    }

    private func stream(run: RunState, request: URLRequest,
                        validate: @escaping (HTTPURLResponse) -> DownloadFailure?,
                        onData: @escaping (Data) -> Void) async throws -> HTTPURLResponse {
        let fetcher = HTTPStream(idleTimeout: idleTimeout)
        run.register(fetcher)
        defer { run.unregister(fetcher) }
        return try await fetcher.perform(request: request, headerTimeout: headerTimeout,
                                         validate: validate, onData: onData)
    }

    // MARK: Attempt (sequential + dispatch)

    /// Bytes safely on disk for a resume. Parallel .part files are
    /// preallocated to full size; the sidecar meta is the truth about
    /// completed bytes.
    private func partLength(_ video: VideoItem) -> Int64 {
        let dlMeta = dlMetaFile(video)
        if FileManager.default.fileExists(atPath: dlMeta.path) {
            guard let data = try? Data(contentsOf: dlMeta),
                  let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return 0 }
            let total = (saved["total"] as? NSNumber)?.int64Value ?? 0
            let chunk = (saved["chunk"] as? NSNumber)?.int64Value ?? chunkSize
            var bytes: Int64 = 0
            for i in (saved["done"] as? [NSNumber]) ?? [] {
                let start = i.int64Value * chunk
                if start < total {
                    bytes += (start + chunk <= total) ? chunk : total - start
                }
            }
            return bytes
        }
        return fileSize(partFile(video)) ?? 0
    }

    /// One attempt, including internal restarts when the server refuses
    /// to resume. Never throws: every outcome lands in the state machine.
    @MainActor
    private func attempt(_ task: DownloadTask, run: RunState, fresh: Bool) async {
        let video = task.video
        do {
            let file = finalFile(video)
            let part = partFile(video)
            var restarts = 0
            while true {
                var partSize = partLength(video)
                task.receivedBytes = partSize
                if task.totalBytes < partSize {
                    task.totalBytes = 0
                    task.syncProgress()
                }
                // Fresh URL whenever resuming: tokens in stream URLs expire.
                let target = try await resolveTarget(
                    video, fresh: fresh || partSize > 0 || restarts > 0)
                if target.url.isEmpty {
                    throw DownloadFailure.message("No downloadable stream found")
                }
                if run.stopRequested { throw DownloadFailure.stopped }
                if target.hls {
                    try await attemptHls(task, run: run, target: target, part: part)
                    return
                }
                // Large progressive file: parallel ranged connections.
                // False when the server does not support ranges or the
                // file is small; the sequential path below then runs.
                if try await attemptParallel(task, run: run, target: target,
                                             part: part, file: file) {
                    return
                }
                if run.stopRequested { throw DownloadFailure.stopped }

                partSize = partLength(video)
                guard let req = request(target.url, headers: target.headers,
                                        range: partSize > 0 ? "bytes=\(partSize)-" : nil)
                else { throw DownloadFailure.message("No downloadable stream found") }

                let box = SeqBox(partSize: partSize)
                do {
                    _ = try await stream(run: run, request: req, validate: { [weak self] resp in
                        guard let self else { return .network }
                        return self.validateSequential(resp, box: box, part: part)
                    }, onData: { [weak self] data in
                        box.write(data) { received, total, speed in
                            Task { @MainActor in
                                guard let self else { return }
                                task.downloadedBytes = received
                                task.totalBytes = total
                                task.bytesPerSecond = speed
                                task.syncProgress()
                                self.notifyProgress(task)
                            }
                        }
                    })
                } catch DownloadFailure.decision {
                    // Validator recorded restart/finalize/fail; handled below.
                }
                box.closeHandle()
                if box.noticeRestart { task.notice = "Server ignored resume — restarted" }
                if let writeError = box.writeError { throw writeError }

                switch box.decision {
                case .finalize416(let total):
                    task.receivedBytes = partSize
                    task.totalBytes = total
                    task.syncProgress()
                    try finalize(task, part: part, file: file)
                    return
                case .restart(let notice, let failure):
                    restarts += 1
                    if restarts > 2 { throw failure }
                    task.notice = notice
                    truncate(part)
                    continue
                case .fail(let failure):
                    throw failure
                case .proceed, .none:
                    break
                }
                if run.stopRequested { throw DownloadFailure.stopped }
                task.bytesPerSecond = 0
                task.downloadedBytes = box.received
                task.totalBytes = box.total
                task.syncProgress()
                if task.totalBytes > 0 && task.downloadedBytes < task.totalBytes {
                    // Clean EOF short of the promised size: keep the
                    // .part so a retry resumes instead of starting over.
                    throw DownloadFailure.message("Connection ended early")
                }
                if task.downloadedBytes == 0 {
                    throw DownloadFailure.message("Empty download")
                }
                try finalize(task, part: part, file: file)
                return
            }
        } catch {
            if run.stopRequested {
                // The stop aborted the request/stream; not a failure.
                if run.stopKind == .cancel {
                    task.state = .cancelled
                    task.syncProgress()
                    let work = Task<Void, Never> { [weak self] in
                        guard let self else { return }
                        self.deleteIfExists(self.partFile(video))
                        self.deleteIfExists(self.metaFile(video))
                        self.deleteIfExists(self.dlMetaFile(video))
                    }
                    let token = UUID()
                    cleanup[video.key] = work
                    cleanupTokens[video.key] = token
                    await work.value
                    if cleanupTokens[video.key] == token {
                        cleanup[video.key] = nil
                        cleanupTokens[video.key] = nil
                    }
                    tasks.removeAll { $0 === task }
                    task.receivedBytes = 0
                    task.bytesPerSecond = 0
                    task.stopping = false
                    taskUpdated(task)
                    objectWillChange.send()
                } else {
                    task.bytesPerSecond = 0
                    task.receivedBytes = partLength(video)
                    transition(task, .paused)
                }
            } else {
                task.bytesPerSecond = 0
                task.receivedBytes = partLength(video)
                task.error = describe(error)
                transition(task, .failed)
            }
        }
    }

    /// Response decision for the sequential path, run on the fetcher's
    /// delegate queue before any body byte arrives. Opens the .part
    /// handle (append on a true 206 resume, truncate otherwise).
    private func validateSequential(_ resp: HTTPURLResponse, box: SeqBox,
                                    part: URL) -> DownloadFailure? {
        let partSize = box.partSize
        if resp.statusCode == 416 && partSize > 0 {
            // Range not satisfiable: the .part is at/past the end.
            let total = rangeTotal(resp.value(forHTTPHeaderField: "Content-Range"))
            if let total, partSize == total {
                box.decision = .finalize416(total: total) // only rename missing
            } else {
                box.decision = .restart(notice: "Server could not resume — restarted",
                                        failure: .http(416))
            }
            return .decision
        }
        guard resp.statusCode == 200 || resp.statusCode == 206 else {
            box.decision = .fail(.http(resp.statusCode))
            return .decision
        }
        var append = false
        if resp.statusCode == 206 {
            let range = parseContentRange(resp.value(forHTTPHeaderField: "Content-Range"))
            let declaredLength = contentLength(resp)
            guard let range, range.start == partSize else {
                // Appending at the wrong offset would corrupt the file.
                box.decision = .restart(
                    notice: "Server sent an unexpected range — restarted",
                    failure: .message("Server sent an unexpected range"))
                return .decision
            }
            append = partSize > 0
            box.total = range.total ?? (declaredLength > 0 ? partSize + declaredLength : 0)
            box.received = partSize
        } else {
            // 200: full body. With a .part on disk the server ignored
            // the Range request — restart honestly from zero.
            if partSize > 0 { box.noticeRestart = true }
            box.total = contentLength(resp)
            box.received = 0
        }
        box.decision = .proceed
        if !box.openHandle(part: part, append: append) {
            box.decision = .fail(.message("Download failed"))
            return .decision
        }
        return nil
    }

    private func truncate(_ part: URL) {
        try? Data().write(to: part)
    }

    @MainActor
    private func finalize(_ task: DownloadTask, part: URL, file: URL) throws {
        deleteIfExists(file)
        try FileManager.default.moveItem(at: part, to: file)
        if task.totalBytes <= 0 { task.totalBytes = task.downloadedBytes }
        task.error = nil
        sizeValues[task.video.key] = task.downloadedBytes
        transition(task, .done)
    }

    /// `bytes 100-199/500` -> (start: 100, total: 500); total is nil
    /// for the `bytes 100-199/*` form. Nil when unparseable.
    private func parseContentRange(_ header: String?) -> (start: Int64, total: Int64?)? {
        guard let header,
              let m = rxFirst(#"bytes\s+(\d+)-(\d+)/(\d+|\*)"#, header),
              let start = Int64(m[1] ?? "") else { return nil }
        let totalRaw = m[3] ?? "*"
        return (start: start, total: totalRaw == "*" ? nil : Int64(totalRaw))
    }

    /// `bytes */500` (416) -> 500.
    private func rangeTotal(_ header: String?) -> Int64? {
        guard let header,
              let m = rxFirst(#"bytes\s+\*/(\d+)"#, header) else { return nil }
        return Int64(m[1] ?? "")
    }

    private func contentLength(_ resp: HTTPURLResponse) -> Int64 {
        if let raw = resp.value(forHTTPHeaderField: "Content-Length"),
           let v = Int64(raw) { return v }
        return resp.expectedContentLength > 0 ? resp.expectedContentLength : 0
    }

    private func describe(_ error: Error) -> String {
        switch error {
        case DownloadFailure.message(let m): return m
        case DownloadFailure.http(let code): return "HTTP \(code)"
        case DownloadFailure.network: return "Network error"
        case DownloadFailure.timeout: return "Timed out"
        case let e as HlsError: return e.description
        default: return "Download failed"
        }
    }
}

/// Sequential-attempt state touched on the fetcher's serial delegate
/// queue (validate + write) and read back on the main actor after the
/// stream completes.
private final class SeqBox: @unchecked Sendable {
    enum Decision {
        case proceed
        case restart(notice: String, failure: DownloadFailure)
        case finalize416(total: Int64)
        case fail(DownloadFailure)
    }

    let partSize: Int64
    var decision: Decision?
    var received: Int64 = 0
    var total: Int64 = 0
    var noticeRestart = false
    var writeError: DownloadFailure?
    private var handle: FileHandle?
    private var meter = SpeedMeter()
    private var lastPercent = -1
    private var lastNotifyBytes: Int64

    init(partSize: Int64) {
        self.partSize = partSize
        self.lastNotifyBytes = partSize
    }

    func openHandle(part: URL, append: Bool) -> Bool {
        let fm = FileManager.default
        if !append || !fm.fileExists(atPath: part.path) {
            guard fm.createFile(atPath: part.path, contents: nil) else { return false }
        }
        guard let h = try? FileHandle(forWritingTo: part) else { return false }
        if append { h.seekToEndOfFile() }
        handle = h
        lastNotifyBytes = received
        return true
    }

    func write(_ data: Data, publish: (Int64, Int64, Double) -> Void) {
        guard let handle, writeError == nil else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            writeError = .message("Download failed")
            return
        }
        received += Int64(data.count)
        meter.add(Int64(data.count))
        let percent = total > 0 ? Int(Double(received) / Double(total) * 100) : 0
        if percent != lastPercent || received - lastNotifyBytes >= 256 * 1024 {
            lastPercent = percent
            lastNotifyBytes = received
            publish(received, total, meter.current)
        }
    }

    func closeHandle() {
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
    }
}

extension Downloads {
    // MARK: Parallel ranged download

    /// Parallel ranged download for large progressive files.
    ///
    /// Probes HEAD, then `Range: bytes=0-0`; only a known total at
    /// least parallelThreshold with range support engages parallel
    /// mode (false = use the sequential path). The file is split into
    /// chunkSize chunks fetched by parallelWorkers connections, each
    /// writing at its offset. A sidecar meta records completed chunks,
    /// so pause/resume (fresh URL, same total) refetches only missing
    /// chunks. A pre-existing sequential .part prefix counts as its
    /// whole chunks. Returns true when the download finished here.
    @MainActor
    fileprivate func attemptParallel(_ task: DownloadTask, run: RunState,
                                     target: DownloadTarget,
                                     part: URL, file: URL) async throws -> Bool {
        var total: Int64?
        do {
            // HEAD first (no body); Range 0-0 only when HEAD is
            // inconclusive, since some CDNs reject HEAD but range fine.
            guard let headReq = request(target.url, headers: target.headers, method: "HEAD")
            else { return false }
            var headStatus = 0
            var headLen: Int64 = 0
            var headRanges = false
            _ = try await stream(run: run, request: headReq, validate: { resp in
                headStatus = resp.statusCode
                headLen = self.contentLength(resp)
                headRanges = (resp.value(forHTTPHeaderField: "Accept-Ranges") ?? "")
                    .contains("bytes")
                return nil
            }, onData: { _ in })
            if headStatus == 200 && headLen > 0 && headRanges {
                total = headLen
            } else {
                guard let req = request(target.url, headers: target.headers, range: "bytes=0-0")
                else { return false }
                var status = 0
                var rangeTotal: Int64?
                do {
                    _ = try await stream(run: run, request: req, validate: { resp in
                        status = resp.statusCode
                        rangeTotal = self.parseContentRange(
                            resp.value(forHTTPHeaderField: "Content-Range"))?.total
                        return .decision // one byte is enough; discard body
                    }, onData: { _ in })
                } catch DownloadFailure.decision {
                    // Body discarded on purpose; status/total already read.
                }
                guard status == 206, let rangeTotal else { return false }
                total = rangeTotal
            }
        } catch {
            if run.stopRequested { throw DownloadFailure.stopped }
            return false // sequential path reports the real error
        }
        guard let total, total >= parallelThreshold else { return false }
        if run.stopRequested { throw DownloadFailure.stopped }

        let video = task.video
        let meta = dlMetaFile(video)
        let chunkCount = Int((total + chunkSize - 1) / chunkSize)
        func chunkLen(_ i: Int) -> Int64 {
            i == chunkCount - 1 ? total - Int64(i) * chunkSize : chunkSize
        }

        // Completed chunks: sidecar meta when it matches this total,
        // else whole chunks of an existing sequential .part prefix.
        var done: Set<Int> = []
        var partSize = fileSize(part) ?? 0
        if partSize > 0, let data = try? Data(contentsOf: meta),
           let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           (saved["total"] as? NSNumber)?.int64Value == total,
           (saved["chunk"] as? NSNumber)?.int64Value == chunkSize {
            for i in (saved["done"] as? [NSNumber]) ?? [] {
                let idx = i.intValue
                if idx >= 0 && idx < chunkCount { done.insert(idx) }
            }
        }
        if done.isEmpty && partSize > 0 && partSize < total {
            for i in 0..<Int(partSize / chunkSize) { done.insert(i) }
        }
        if partSize != total {
            // Preallocate so workers can write at offsets; existing
            // prefix bytes are preserved when growing.
            if !FileManager.default.fileExists(atPath: part.path) {
                FileManager.default.createFile(atPath: part.path, contents: nil)
            }
            if let h = try? FileHandle(forWritingTo: part) {
                try? h.truncate(atOffset: UInt64(total))
                try? h.close()
            }
            partSize = total
        }

        let box = ParallelBox(doneBytes: done.reduce(0) { $0 + chunkLen($1) })
        task.totalBytes = total
        task.downloadedBytes = box.doneBytes
        task.bytesPerSecond = 0
        task.syncProgress()

        func saveMeta() {
            let obj: [String: Any] = ["total": total, "chunk": chunkSize,
                                      "done": done.sorted()]
            if let data = try? JSONSerialization.data(withJSONObject: obj) {
                try? data.write(to: meta)
            }
        }

        var queue = (0..<chunkCount).filter { !done.contains($0) }
        var failure: Error?
        var metaDirty = 0

        func publish() {
            let snap = box.snapshot()
            task.downloadedBytes = snap.received
            task.bytesPerSecond = snap.speed
            task.syncProgress()
            notifyProgress(task)
        }

        func worker() async {
            while !queue.isEmpty && failure == nil {
                if run.stopRequested { return }
                let i = queue.removeFirst()
                let start = Int64(i) * chunkSize
                let end = start + chunkLen(i) - 1
                var attempt = 0
                while true {
                    do {
                        guard let req = request(target.url, headers: target.headers,
                                                range: "bytes=\(start)-\(end)")
                        else { throw DownloadFailure.message("No downloadable stream found") }
                        if !FileManager.default.fileExists(atPath: part.path) {
                            FileManager.default.createFile(atPath: part.path, contents: nil)
                        }
                        let handle = try FileHandle(forWritingTo: part)
                        try handle.seek(toOffset: UInt64(start))
                        let chunkBox = ChunkBox(handle: handle)
                        box.setInFlight(i, 0)
                        do {
                            _ = try await stream(run: run, request: req, validate: { resp in
                                let range = self.parseContentRange(
                                    resp.value(forHTTPHeaderField: "Content-Range"))
                                guard resp.statusCode == 206, range?.start == start else {
                                    return .http(resp.statusCode)
                                }
                                return nil
                            }, onData: { data in
                                let written = chunkBox.write(data)
                                if box.account(i, written: written, delta: Int64(data.count)) {
                                    Task { @MainActor in publish() }
                                }
                            })
                        } catch {
                            chunkBox.close()
                            throw error
                        }
                        chunkBox.close()
                        if let writeError = chunkBox.writeError { throw writeError }
                        if chunkBox.written != chunkLen(i) {
                            throw DownloadFailure.message("Connection ended early")
                        }
                        break
                    } catch {
                        box.removeInFlight(i)
                        publish()
                        if run.stopRequested { return }
                        attempt += 1
                        if attempt >= 3 {
                            if failure == nil { failure = error }
                            return
                        }
                        try? await Task.sleep(nanoseconds: UInt64(400 * attempt) * 1_000_000)
                    }
                }
                box.removeInFlight(i)
                done.insert(i)
                box.addDone(chunkLen(i))
                publish()
                metaDirty += 1
                if metaDirty >= 4 {
                    metaDirty = 0
                    saveMeta()
                }
            }
        }

        let workerCount = min(parallelWorkers, queue.count)
        let workers = (0..<workerCount).map { _ in
            Task<Void, Never> { @MainActor in await worker() }
        }
        for w in workers { await w.value }
        saveMeta()
        task.bytesPerSecond = 0
        task.downloadedBytes = box.doneBytes
        task.syncProgress()
        if run.stopRequested { throw DownloadFailure.stopped }
        if let failure { throw failure }
        if done.count != chunkCount {
            throw DownloadFailure.message("Connection ended early")
        }
        task.downloadedBytes = total
        try finalize(task, part: part, file: file)
        deleteIfExists(meta)
        return true
    }

    // MARK: HLS download

    /// HLS attempt: fetch playlist (master -> variant by quality),
    /// download segments in order with retry, AES-128 decrypt when
    /// EXT-X-KEY is present, append to the .part file. A sidecar meta
    /// records completed segments so pause/resume (even across
    /// launches, with a freshly resolved playlist) continues instead
    /// of restarting. fMP4 (EXT-X-MAP) concatenates to a real .mp4;
    /// MPEG-TS concatenates to .ts.
    @MainActor
    fileprivate func attemptHls(_ task: DownloadTask, run: RunState,
                                target: DownloadTarget, part: URL) async throws {
        let video = task.video
        let meta = metaFile(video)

        func fetch(_ uri: URL, retry: Bool = true,
                   range: (offset: Int, length: Int)? = nil) async throws -> Data {
            var lastError: Error?
            for attempt in 0..<(retry ? 3 : 1) {
                if run.stopRequested { throw DownloadFailure.stopped }
                do {
                    let rangeHeader = range.map { "bytes=\($0.offset)-\($0.offset + $0.length - 1)" }
                    guard let req = request(uri.absoluteString, headers: target.headers,
                                            range: rangeHeader)
                    else { throw DownloadFailure.message("Download failed") }
                    let collect = CollectBox()
                    _ = try await stream(run: run, request: req, validate: { resp in
                        (resp.statusCode == 200 || resp.statusCode == 206)
                            ? nil : .http(resp.statusCode)
                    }, onData: { collect.append($0) })
                    return collect.data
                } catch DownloadFailure.stopped {
                    throw DownloadFailure.stopped
                } catch {
                    lastError = error
                    if attempt < 2 {
                        try? await Task.sleep(
                            nanoseconds: UInt64(400 * (attempt + 1)) * 1_000_000)
                    }
                }
            }
            throw lastError ?? DownloadFailure.message("Download failed")
        }

        guard var playlistUri = URL(string: target.url) else {
            throw DownloadFailure.message("No downloadable stream found")
        }
        var text = String(decoding: try await fetch(playlistUri), as: UTF8.self)
        if HLS.isMasterPlaylist(text) {
            let variants = HLS.parseMaster(text, base: playlistUri)
            if variants.isEmpty {
                throw DownloadFailure.message("No HLS variants found")
            }
            playlistUri = HLS.pickVariant(variants, quality: target.quality).uri
            text = String(decoding: try await fetch(playlistUri), as: UTF8.self)
        }
        let media = try HLS.parseMedia(text, base: playlistUri)
        if media.segments.isEmpty {
            throw DownloadFailure.message("No HLS segments found")
        }

        // Resume state: completed segment count from the sidecar, only
        // trusted when the .part size matches what was recorded.
        var done = 0
        var partSize = fileSize(part) ?? 0
        if partSize > 0, let data = try? Data(contentsOf: meta),
           let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           (saved["bytes"] as? NSNumber)?.int64Value == partSize,
           (saved["total"] as? NSNumber)?.intValue == media.segments.count {
            done = (saved["done"] as? NSNumber)?.intValue ?? 0
        }
        if done == 0 {
            partSize = 0
            if task.downloadedBytes > 0 {
                task.notice = "HLS resume state lost — restarted"
            }
        }
        task.downloadedBytes = partSize
        task.totalBytes = 0
        task.syncProgress()

        if done == 0 || !FileManager.default.fileExists(atPath: part.path) {
            FileManager.default.createFile(atPath: part.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: part)
        if done > 0 { handle.seekToEndOfFile() }
        // Segment writes + fsync run off the main actor (attemptHls
        // is @MainActor for task state/progress); ordering is kept
        // by awaiting each write before the next.
        let writer = HlsWriter(handle: handle)
        defer { writer.close() }

        func saveMeta() async {
            await writer.synchronize()
            let obj: [String: Any] = ["done": done,
                                      "total": media.segments.count,
                                      "bytes": task.downloadedBytes]
            if let data = try? JSONSerialization.data(withJSONObject: obj) {
                // Meta write off-main too; awaited so a later resume
                // in this attempt never reads a torn sidecar.
                await Task.detached(priority: .utility) {
                    try? data.write(to: meta)
                }.value
            }
        }

        if done == 0, let mapUri = media.mapUri {
            let initData = try await fetch(mapUri)
            try await writer.write(initData)
            task.downloadedBytes += Int64(initData.count)
        }

        var keyCache: [String: Data] = [:]
        var meter = SpeedMeter()
        var lastNotifyAt = Date()
        task.bytesPerSecond = 0

        func fetchSegment(_ i: Int) async throws -> Data {
            let segment = media.segments[i]
            var data = try await fetch(segment.uri, range: segment.byteRange)
            if let range = segment.byteRange, data.count > range.length {
                // Server ignored Range: slice the requested window.
                if data.count >= range.offset + range.length {
                    data = data.subdata(in: range.offset..<(range.offset + range.length))
                }
            }
            if let key = segment.key {
                let keyUri = key.uri.absoluteString
                if keyCache[keyUri] == nil {
                    keyCache[keyUri] = try await fetch(key.uri)
                }
                // AES decrypt off the main actor: segments are MBs
                // and fetchSegment tasks are main-actor spawned, so
                // inline decrypt serialized on (and stalled) the UI.
                let keyData = keyCache[keyUri]!
                let iv = segment.key?.iv
                let sequence = segment.sequence
                let cipher = data
                data = try await Task.detached(priority: .userInitiated) {
                    try HLS.decryptSegment(cipher, key: keyData, iv: iv,
                                           sequence: sequence)
                }.value
            }
            return data
        }

        // Bounded-parallel segment fetch (4-wide), written in order:
        // sequential fetch left the link idle between segments.
        let width = 4
        var writeAt = done
        var inFlight: [Int: Task<Data, Error>] = [:]
        defer { for t in inFlight.values { t.cancel() } }
        while writeAt < media.segments.count {
            if run.stopRequested { throw DownloadFailure.stopped }
            var i = writeAt
            while i < media.segments.count && inFlight.count < width {
                if inFlight[i] == nil {
                    let idx = i
                    inFlight[idx] = Task { @MainActor in try await fetchSegment(idx) }
                }
                i += 1
            }
            guard let pending = inFlight.removeValue(forKey: writeAt) else { break }
            let data = try await pending.value
            try await writer.write(data)
            task.downloadedBytes += Int64(data.count)
            writeAt += 1
            done = writeAt
            task.totalBytes = Int64(
                (Double(task.downloadedBytes) / Double(done)
                    * Double(media.segments.count)).rounded())
            meter.add(Int64(data.count))
            task.bytesPerSecond = meter.current
            task.syncProgress()
            // Meta flush+write every segment throttled the loop; every
            // 8 segments (and at the end) is enough for resume.
            if done % 8 == 0 || done == media.segments.count {
                await saveMeta()
            }
            let now = Date()
            if now.timeIntervalSince(lastNotifyAt) >= 0.25
                || done == media.segments.count {
                lastNotifyAt = now
                notifyProgress(task)
            }
        }
        task.bytesPerSecond = 0
        await writer.synchronize()
        writer.close()
        if run.stopRequested { throw DownloadFailure.stopped }
        if task.downloadedBytes == 0 {
            throw DownloadFailure.message("Empty download")
        }
        task.totalBytes = task.downloadedBytes
        let ext = media.isFmp4 ? "mp4" : "ts"
        let file = directory.appendingPathComponent("\(baseName(video)).\(ext)")
        try finalize(task, part: part, file: file)
        deleteIfExists(meta)
    }
}

/// Parallel accounting touched from fetcher delegate queues.
private final class ParallelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _doneBytes: Int64
    private var inFlight: [Int: Int64] = [:]
    private var meter = SpeedMeter()
    private var lastNotifyAt = Date.distantPast

    init(doneBytes: Int64) { _doneBytes = doneBytes }

    var doneBytes: Int64 { lock.lock(); defer { lock.unlock() }; return _doneBytes }

    func addDone(_ bytes: Int64) {
        lock.lock(); _doneBytes += bytes; lock.unlock()
    }

    func setInFlight(_ i: Int, _ written: Int64) {
        lock.lock(); inFlight[i] = written; lock.unlock()
    }

    func removeInFlight(_ i: Int) {
        lock.lock(); inFlight[i] = nil; lock.unlock()
    }

    /// Returns true when a (250ms-throttled) publish is due.
    func account(_ i: Int, written: Int64, delta: Int64) -> Bool {
        lock.lock()
        inFlight[i] = written
        meter.add(delta)
        let now = Date()
        let due = now.timeIntervalSince(lastNotifyAt) >= 0.25
        if due { lastNotifyAt = now }
        lock.unlock()
        return due
    }

    func snapshot() -> (received: Int64, speed: Double) {
        lock.lock(); defer { lock.unlock() }
        return (_doneBytes + inFlight.values.reduce(0, +), meter.current)
    }
}

/// One parallel chunk's file handle, written on its fetcher queue.
private final class ChunkBox: @unchecked Sendable {
    private let handle: FileHandle
    private(set) var written: Int64 = 0
    private(set) var writeError: DownloadFailure?

    init(handle: FileHandle) { self.handle = handle }

    func write(_ data: Data) -> Int64 {
        if writeError == nil {
            do {
                try handle.write(contentsOf: data)
                written += Int64(data.count)
            } catch {
                writeError = .message("Download failed")
            }
        }
        return written
    }

    func close() {
        try? handle.synchronize()
        try? handle.close()
    }
}

/// Collects a whole response body (HLS playlist/segment/key).
private final class CollectBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _data = Data()

    func append(_ chunk: Data) {
        lock.lock(); _data.append(chunk); lock.unlock()
    }

    var data: Data { lock.lock(); defer { lock.unlock() }; return _data }
}

/// HLS .part writer: file writes and fsync off the main actor.
/// Callers await each operation, so write order is unchanged.
/// close() is idempotent and safe to call from a defer.
private final class HlsWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var closed = false

    init(handle: FileHandle) { self.handle = handle }

    func write(_ data: Data) async throws {
        let handle = self.handle
        try await Task.detached(priority: .userInitiated) {
            try handle.write(contentsOf: data)
        }.value
    }

    func synchronize() async {
        let handle = self.handle
        await Task.detached(priority: .utility) {
            try? handle.synchronize()
        }.value
    }

    func close() {
        lock.lock()
        let already = closed
        closed = true
        lock.unlock()
        if !already { try? handle.close() }
    }
}
