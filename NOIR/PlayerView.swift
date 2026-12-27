import SwiftUI
import AVFoundation
import UIKit
import WebKit

// Port of player.dart + player_controls.dart + the playback half of
// watch.dart. PlayerView is the inline surface (16:9 in WatchView);
// fullscreen is a cover over the SAME PlayerModel/AVPlayer — there is
// no second player to drift out of sync, exactly like Dart sharing one
// VideoPlayerController between the watch page and PlayerPage.
//
// Resolution is owned by the caller (WatchView): PlayerView receives
// already-resolved candidates + embed, or a downloaded localFile. It
// owns candidate fallback, the stuck-stream watchdog, quality
// switching within the same group, embed fallback and Retry
// (re-resolve at low quality).

/// Accumulating double-tap skip: repeated taps on the same side within
/// the indicator window add up (+10, +20, +30); switching side restarts.
func accumulateSkip(current: Int, currentForward: Bool?, forward: Bool) -> Int {
    currentForward == forward ? current + 10 : 10
}

/// Pending seek target for rapid double-taps. Player position updates
/// asynchronously, so calculating each tap from the current position
/// can send three seeks to nearly the same place while the indicator
/// claims +30s. Each tap instead advances from the last REQUESTED
/// target; the chain expires with the indicator window, and a
/// scrub/direction change rebases honestly.
final class SeekAccumulator {
    private var pending: Double?
    private var at: Date?
    private var forward: Bool?
    static let window: TimeInterval = 0.7

    func reset() {
        pending = nil
        at = nil
        forward = nil
    }

    /// Next seek destination for one tap, clamped to [0, duration].
    func next(position: Double, duration: Double, forward: Bool,
              now: Date = Date()) -> Double {
        let chained = pending != nil && at != nil && self.forward == forward
            && now.timeIntervalSince(at!) <= Self.window
        // A direction change starts a fresh ±10s operation from the
        // actual position. It must not undo the previous pending skip.
        let base = chained ? pending! : position
        var target = base + (forward ? 10 : -10)
        if target < 0 { target = 0 }
        if duration > 0 && target > duration { target = duration }
        pending = target
        at = now
        self.forward = forward
        return target
    }
}

@MainActor
final class PlayerModel: ObservableObject {
    let video: VideoItem
    private(set) var candidates: [StreamCandidate]
    private(set) var embed: String?
    private let localFile: URL?
    var onEnded: (() -> Void)?

    @Published private(set) var player: AVPlayer?
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var buffered: [BufferedRange] = []
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var ready = false
    @Published private(set) var failed = false
    @Published private(set) var useEmbed = false
    @Published private(set) var rate: Double = 1
    @Published private(set) var aspectRatio: Double = 16.0 / 9.0
    @Published private(set) var currentIndex = 0
    /// End-to-end tap-to-rendered-frame time (includes stream extraction).
    @Published private(set) var timeToFirstFrame: TimeInterval?

    private let startupBeganAt: Date
    private var adaptiveUpgradeTask: Task<Void, Never>?
    private var adaptiveUpgradeAttempted = false
    private var idx = 0
    private var busy = false
    private var started = false
    private var tornDown = false
    private var generation = 0
    private var intendedPlaying = false
    private var retryLow = false
    private var advanced = false
    private var lastProgressSave = 0

    // Stuck-stream watchdog (watch.dart): buffering > 20s, or playing
    // with a position that has not advanced for > 8s (paused/seeking/
    // ended excluded), moves to the next untried candidate at the same
    // position, then the embed, then the failed state. Every candidate
    // is tried at most once per resolve, so recovery terminates.
    private var watchdog: Task<Void, Never>?
    private var bufferingSince: Date?
    private var lastAdvanceAt = Date()
    private var lastSeekAt = Date.distantPast
    private var lastPos: Double = 0
    private var tried: Set<Int> = []
    private var embedTried = false
    private var recoveryAttempts = 0
    /// Recovery detected while fullscreen is only marked pending and
    /// acted on (if still stuck) when the cover returns — Dart never
    /// swaps the controller under the pushed fullscreen route.
    var fullscreenOpen = false
    private var pendingRecovery = false

    private var observations: [NSKeyValueObservation] = []
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?

    init(video: VideoItem, candidates: [StreamCandidate], embed: String?,
         localFile: URL?, startupBeganAt: Date = Date()) {
        self.video = video
        self.candidates = candidates
        self.embed = embed
        self.localFile = localFile
        self.startupBeganAt = startupBeganAt
    }

    /// Which candidate playback starts on for a quality preference.
    /// Candidates arrive best-group-first, quality descending within
    /// the group. Auto starts at the group's smallest viable variant;
    /// a buffered playback may step up once after the first frame.
    static func startIndexFor(_ candidates: [StreamCandidate], quality: String) -> Int {
        if candidates.isEmpty { return 0 }
        let group = candidates[0].group
        let same = candidates.filter { $0.group == group }
        switch quality {
        case "high":
            return 0
        case "low":
            return candidates.firstIndex(of: same[same.count - 1]) ?? 0
        default: // auto: lowest suitable variant for the first frame
            return candidates.firstIndex(of: same[same.count - 1]) ?? 0
        }
    }

    // MARK: Audio session

    /// .playback/.moviePlayback so audio plays with the silent switch
    /// on and continues in the background (Info.plist declares the
    /// audio background mode) — same category/mode the Flutter
    /// AppDelegate set for its PiP player. Without this AVPlayer
    /// inherits the default solo-ambient session and the silent
    /// switch mutes the video.
    private static func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [])
        try? session.setActive(true)
    }

    /// Release the session so other apps' audio can resume. Only on
    /// user pause / teardown / terminal failure — never on
    /// end-of-playback, where autoplay-next immediately starts the
    /// next video and a deactivate/activate cycle would briefly hand
    /// audio back to other apps. There is no PiP/remote-command
    /// surface in this port yet; if one is added, pause must keep the
    /// session active while PiP is running.
    private static func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(
            false, options: .notifyOthersOnDeactivation)
    }

    func start() {
        if started { return }
        started = true
        tornDown = false
        // Deferred like Dart: addHistory notifies listeners.
        Task { @MainActor in Store.shared.addHistory(self.video) }
        AppDiagnostics.shared.record("Playback opened")
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !self.tornDown else { return }
                self.watchdogTick()
            }
        }
        resolve()
    }

    private func resolve() {
        tried = []
        timeToFirstFrame = nil
        embedTried = false
        pendingRecovery = false
        recoveryAttempts = 0
        adaptiveUpgradeTask?.cancel()
        adaptiveUpgradeAttempted = false
        resetWatchdogBaselines()
        // A downloaded copy plays from disk — that is what Download is for.
        if let localFile {
            // Downloaded HLS (non-fMP4) concatenates to a raw .ts,
            // which AVPlayer will not open as a file URL (Dart handed
            // it to VideoPlayerController.file and had the same
            // limitation). Serve it through the loopback proxy as a
            // one-segment HLS playlist instead; fall back to the file
            // URL if the proxy cannot start. Unverified on device —
            // worst case it fails exactly like the file URL did.
            if localFile.pathExtension.lowercased() == "ts",
               let proxied = FeetProxy.registerLocalFile(
                   localFile, duration: Double(video.seconds)) {
                candidates = [StreamCandidate(proxied, "local", "Downloaded", 0,
                                              hls: true)]
            } else {
                candidates = [StreamCandidate(localFile.absoluteString, "local", "Downloaded", 0)]
            }
            embed = nil
            Task { @MainActor in await self.play(0) }
            return
        }
        if candidates.isEmpty && embed == nil {
            // Caller handed us nothing resolved; resolve here so the
            // surface never sits dead (poster shows meanwhile).
            Task { @MainActor in await self.resolveFresh() }
            return
        }
        if candidates.isEmpty {
            playEmbed()
            return
        }
        let start = Self.startIndexFor(candidates,
                                       quality: retryLow ? "low" : Store.shared.quality)
        Task { @MainActor in await self.play(start) }
    }

    private func resolveFresh() async {
        let gen = generation
        AppDiagnostics.shared.record("Stream resolution started")
        let res = await Streams.resolve(pageUrl: video.url, expectedSeconds: video.seconds)
        if tornDown || gen != generation { return }
        AppDiagnostics.shared.record("Stream resolution completed", details: [
            "candidates": "\(res.candidates.count)",
            "hasEmbed": res.embed == nil ? "no" : "yes"
        ])
        candidates = res.candidates
        embed = res.embed
        if candidates.isEmpty {
            if embed != nil { playEmbed() } else { fail() }
            return
        }
        await play(Self.startIndexFor(candidates,
                                      quality: retryLow ? "low" : Store.shared.quality))
    }

    /// Retry from the failed state: fresh extraction + lowest quality —
    /// repeating the exact candidate/quality that just timed out only
    /// repeats the failure; a smaller file initializes far faster.
    func retry() {
        retryLow = true
        Streams.invalidate(video.url)
        failed = false
        ready = false
        useEmbed = false
        candidates = []
        embed = nil
        resolve()
    }

    private func durationOk(_ actual: Double) -> Bool {
        let expected = video.seconds
        if expected <= 0 || actual == 0 { return true }
        if expected >= 180 && actual < 90 { return false } // ad / preview
        return actual >= Double(expected) * 0.5 && actual <= Double(expected) * 1.6 + 60
    }

    /// Loads candidate i. playAfter nil means "follow the autoplay
    /// setting" (first load); recovery and quality switches pass the
    /// actual playing state so a paused video stays paused and a
    /// playing one resumes even with autoplay off.
    func play(_ i: Int, resumeAt: Double? = nil, playAfter: Bool? = nil) async {
        if busy || i < 0 || i >= candidates.count { return }
        AppDiagnostics.shared.record("Playback candidate started", details: [
            "candidateIndex": "\(i)"
        ])
        // Exactly one player per candidate: re-entering for the
        // candidate already loaded must not re-request the stream.
        if player != nil && idx == i && ready { return }
        busy = true
        tried.insert(i)
        let gen = generation
        let candidate = candidates[i]
        let isFile = candidate.url.hasPrefix("file:")
        guard let url = URL(string: candidate.url) else {
            busy = false
            fallback(from: i, resumeAt: resumeAt, playAfter: playAfter)
            return
        }
        let asset: AVURLAsset
        if isFile {
            asset = AVURLAsset(url: url)
        } else {
            // Per-site Referer when the candidate demands one, plus
            // scoped session cookies. (Dart's formatHint has no
            // AVPlayer equivalent; HLS/progressive is sniffed.)
            let headers = Net.headers(
                candidate.referer.isEmpty ? video.url : candidate.referer,
                forUrl: candidate.url, sessionCookies: true)
            asset = AVURLAsset(url: url,
                               options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }
        let item = AVPlayerItem(asset: asset)
        // Only ask AVPlayer to retain a short startup buffer. The item is
        // still adaptive after first frame; large forward buffers delay paint.
        item.preferredForwardBufferDuration = 10
        let newPlayer = AVPlayer(playerItem: item)
        newPlayer.automaticallyWaitsToMinimizeStalling = true
        // Install the player and start requesting media immediately. Do not
        // wait for AVPlayerItem.status before attaching the layer: status
        // readiness can take several seconds and was the old startup gate.
        let old = player
        detachObservers()
        idx = i
        currentIndex = i
        player = newPlayer
        duration = 0
        position = 0
        buffered = []
        attachObservers(player: newPlayer, item: item)
        ready = true
        useEmbed = false
        failed = false
        let shouldPlay = playAfter ?? Store.shared.autoplay
        intendedPlaying = shouldPlay
        if shouldPlay {
            Self.activateAudioSession()
            newPlayer.playImmediately(atRate: Float(Store.shared.speed))
        }
        isPlaying = shouldPlay
        busy = false
        pendingRecovery = false
        resetWatchdogBaselines(position: 0)
        if let old, old !== newPlayer {
            old.pause()
            old.replaceCurrentItem(with: nil)
        }

        // Validate duration and restore progress off the presentation path.
        // The poster/spinner remains over the layer until isReadyForDisplay.
        Task { @MainActor [weak self] in
            guard let self else { return }
            let readyOk = await self.waitReady(
                item: item, timeout: isFile ? 8 : 12, gen: gen)
            guard !self.tornDown, gen == self.generation,
                  self.player === newPlayer else { return }
            guard readyOk else {
                newPlayer.pause()
                newPlayer.replaceCurrentItem(with: nil)
                self.detachObservers()
                self.player = nil
                self.ready = false
                self.isPlaying = false
                self.busy = false
                self.fallback(from: i, resumeAt: resumeAt, playAfter: playAfter)
                return
            }
            let itemDuration = item.duration.seconds
            guard self.durationOk(itemDuration.isFinite ? itemDuration : 0) else {
                // Wrong video / ad: stop it and try the next same-video source.
                newPlayer.pause()
                newPlayer.replaceCurrentItem(with: nil)
                self.detachObservers()
                self.player = nil
                self.ready = false
                self.isPlaying = false
                self.busy = false
                self.fallback(from: i, resumeAt: resumeAt, playAfter: playAfter)
                return
            }
            self.duration = itemDuration.isFinite ? itemDuration : 0
            let size = item.presentationSize
            if size.width > 0 && size.height > 0 {
                self.aspectRatio = Double(size.width / size.height)
            }
            self.refreshAspect(item: item)
            let speed = Store.shared.speed
            if self.intendedPlaying {
                newPlayer.rate = Float(speed)
                self.rate = speed
            }
            let resume = resumeAt
                ?? Store.shared.progressOf(self.video) * self.duration
            let seekWanted = resumeAt != nil
                ? resume > 0 && resume < self.duration - 2
                : resume > 5 && resume < self.duration - 10
            if seekWanted { await self.seek(to: resume) }
        }
    }

    /// Called by AVPlayerLayer.isReadyForDisplay, not item.status. This
    /// records the actual first rendered frame, including the resolver time.
    func markFirstFrame() {
        guard timeToFirstFrame == nil else { return }
        timeToFirstFrame = max(0, Date().timeIntervalSince(startupBeganAt))
        AppDiagnostics.shared.record("Playback first frame", details: [
            "startupMilliseconds": "\(Int((timeToFirstFrame ?? 0) * 1000))"
        ])
        scheduleAdaptiveUpgrade()
    }

    private func scheduleAdaptiveUpgrade() {
        guard Store.shared.quality == "auto", !retryLow,
              !adaptiveUpgradeAttempted else { return }
        adaptiveUpgradeTask?.cancel()
        adaptiveUpgradeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for _ in 0..<3 {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled, !self.tornDown,
                      self.player != nil, self.isPlaying, !self.isBuffering else {
                    if Task.isCancelled || self.tornDown { return }
                    continue
                }
                let ahead = self.buffered.map { max(0, $0.end - self.position) }.max() ?? 0
                guard ahead >= 8 else { continue }
                let group = self.candidates[self.idx].group
                let next = (0..<self.idx).reversed().first {
                    self.candidates[$0].group == group && !self.tried.contains($0)
                }
                guard let next else { return }
                self.adaptiveUpgradeAttempted = true
                let position = self.position
                let playing = self.intendedPlaying
                await self.play(next, resumeAt: position, playAfter: playing)
                return
            }
            self.adaptiveUpgradeAttempted = true
        }
    }

    private func waitReady(item: AVPlayerItem, timeout: TimeInterval, gen: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if tornDown || gen != generation { return false }
            switch item.status {
            case .readyToPlay: return true
            case .failed: return false
            default:
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        return item.status == .readyToPlay
    }

    /// Next candidate never attempted this resolve: forward from `from`
    /// first, then wrap — the start index is often mid-list (auto
    /// quality), and the higher qualities before it deserve a try too.
    private func nextUntried(from: Int) -> Int? {
        for i in (from + 1)..<candidates.count where !tried.contains(i) { return i }
        for i in 0..<from where !tried.contains(i) { return i }
        return nil
    }

    private func fallback(from: Int, resumeAt: Double?, playAfter: Bool?) {
        if let next = nextUntried(from: from) {
            Task { @MainActor in await self.play(next, resumeAt: resumeAt, playAfter: playAfter) }
        } else if embed != nil && !embedTried {
            playEmbed()
        } else {
            fail()
        }
    }

    /// Terminal failure: forget the resolved links (they may be
    /// expired or dead) so Retry re-resolves from scratch, and stop
    /// the player instead of leaving it buffering behind the error.
    private func fail() {
        AppDiagnostics.shared.record("Playback failed")
        Streams.invalidate(video.url)
        disposePlayer()
        ready = false
        useEmbed = false
        failed = true
    }

    private func playEmbed() {
        embedTried = true
        // Stop the native player: leaving it alive under the embed
        // kept its audio/buffering going.
        disposePlayer()
        // The embed's web media needs the same playback session
        // (disposePlayer just deactivated it).
        Self.activateAudioSession()
        ready = false
        failed = false
        useEmbed = true
    }

    private func disposePlayer() {
        detachObservers()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        isPlaying = false
        isBuffering = false
        intendedPlaying = false
        Self.deactivateAudioSession()
    }

    /// Quality options: same group only, position preserved.
    var qualities: [(index: Int, candidate: StreamCandidate)] {
        if candidates.isEmpty || idx >= candidates.count { return [] }
        let group = candidates[idx].group
        return candidates.enumerated()
            .filter { $0.element.group == group }
            .map { (index: $0.offset, candidate: $0.element) }
    }

    func switchQuality(_ i: Int) {
        guard player != nil, i != idx, i >= 0, i < candidates.count else { return }
        if candidates[i].group != candidates[idx].group { return } // never another video
        // A manual quality choice is always allowed, even if that
        // candidate already failed once this resolve.
        tried.remove(i)
        let pos = position
        let wasPlaying = intendedPlaying
        Task { @MainActor in await self.play(i, resumeAt: pos, playAfter: wasPlaying) }
    }

    // MARK: Watchdog / recovery

    private func resetWatchdogBaselines(position: Double = 0) {
        bufferingSince = nil
        lastAdvanceAt = Date()
        lastPos = position
    }

    /// A user seek restarts both stuck clocks: buffering right after a
    /// seek is normal, and the position jump must not read as frozen.
    func noteSeek() {
        lastSeekAt = Date()
        bufferingSince = nil
        lastAdvanceAt = Date()
        lastPos = position
    }

    private func watchdogTick() {
        guard !busy, ready, !failed, !useEmbed, player != nil else { return }
        let now = Date()
        let ended = duration > 0 && position >= duration - 0.4
        if !isPlaying || ended {
            resetWatchdogBaselines(position: position)
            return
        }
        if player?.currentItem?.status == .failed {
            recover()
            return
        }
        if isBuffering {
            if position > lastPos + 0.25 {
                // Advancing despite the buffering flag: not stuck.
                resetWatchdogBaselines(position: position)
                return
            }
            if bufferingSince == nil { bufferingSince = now }
            if now.timeIntervalSince(bufferingSince!) > 20 {
                recover()
            }
            return
        }
        bufferingSince = nil
        if position > lastPos + 0.25 || position < lastPos - 1 {
            // Advanced, or jumped (seek / ±10s): healthy.
            lastPos = position
            lastAdvanceAt = now
            return
        }
        if now.timeIntervalSince(lastAdvanceAt) > 8
            && now.timeIntervalSince(lastSeekAt) > 4 {
            recover()
        }
    }

    /// The current candidate is stuck or errored: move on at the same
    /// position. Bounded by the tried-set — candidates, then embed,
    /// then fail; never a loop.
    private func recover() {
        guard !busy, !failed, !useEmbed else { return }
        if fullscreenOpen {
            pendingRecovery = true
            return
        }
        let pos = position
        let wasPlaying = intendedPlaying
        pendingRecovery = false
        // Belt and braces on top of the tried-set: recovery can never
        // outnumber the candidates plus the embed.
        recoveryAttempts += 1
        if recoveryAttempts > candidates.count + 1 {
            fail()
            return
        }
        // Stop the stuck stream competing for bandwidth; its last frame
        // stays on screen until the next candidate is ready.
        player?.pause()
        fallback(from: idx, resumeAt: pos > 0 ? pos : nil, playAfter: wasPlaying)
    }

    /// Fullscreen cover returned: act on a pending recovery only if
    /// the stream is still stuck; otherwise fresh watchdog clocks.
    func fullscreenClosed() {
        fullscreenOpen = false
        guard pendingRecovery else { return }
        pendingRecovery = false
        let stillStuck = player?.currentItem?.status == .failed
            || isBuffering
            || (isPlaying && position <= lastPos + 0.25)
        if stillStuck {
            recover()
        } else {
            resetWatchdogBaselines(position: position)
        }
    }

    /// Effective display aspect from the video track itself:
    /// naturalSize with preferredTransform applied. presentationSize
    /// alone can report the stored (rotated) dimensions, which made
    /// fullscreen lock landscape for portrait video and show it
    /// sideways with vertical controls (2026-12-23 phone review).
    func refreshAspect(item: AVPlayerItem) {
        Task { @MainActor [weak self] in
            guard let track = try? await item.asset
                .loadTracks(withMediaType: .video).first,
                  let natural = try? await track.load(.naturalSize),
                  let transform = try? await track.load(.preferredTransform)
            else { return }
            let effective = natural.applying(transform)
            let w = abs(effective.width), h = abs(effective.height)
            guard w > 0, h > 0 else { return }
            self?.aspectRatio = Double(w / h)
        }
    }

    // MARK: Observers

    private func attachObservers(player: AVPlayer, item: AVPlayerItem) {
        observations = [
            item.observe(\.status, options: [.new]) { [weak self] item, _ in
                let failed = item.status == .failed
                Task { @MainActor in
                    guard let self, failed, !self.busy, self.ready else { return }
                    // Mid-playback error: same recovery path as frozen.
                    self.recover()
                }
            },
            item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
                let ranges = item.loadedTimeRanges.map {
                    BufferedRange(start: $0.timeRangeValue.start.seconds,
                                  end: $0.timeRangeValue.end.seconds)
                }
                Task { @MainActor in self?.buffered = ranges }
            },
            item.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
                let size = item.presentationSize
                guard size.width > 0, size.height > 0 else { return }
                let ar = Double(size.width / size.height)
                Task { @MainActor in self?.aspectRatio = ar }
            },
            item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshBuffering() }
            },
            item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshBuffering() }
            },
            player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
                let status = player.timeControlStatus
                Task { @MainActor in
                    guard let self else { return }
                    self.isPlaying = status == .playing
                    self.refreshBuffering()
                }
            },
            player.observe(\.rate, options: [.new]) { [weak self] player, _ in
                let r = Double(player.rate)
                Task { @MainActor in
                    guard let self, r > 0 else { return }
                    self.rate = r
                }
            },
        ]
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main) { [weak self] time in
            // Queue is main; hop through the actor for isolation.
            let seconds = time.seconds
            Task { @MainActor in self?.tick(position: seconds) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.playbackEnded() }
        }
    }

    private func detachObservers() {
        observations.forEach { $0.invalidate() }
        observations = []
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
    }

    private func refreshBuffering() {
        guard let player, let item = player.currentItem else {
            isBuffering = false
            return
        }
        isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            || (intendedPlaying && item.isPlaybackBufferEmpty
                && !item.isPlaybackLikelyToKeepUp)
    }

    private func tick(position seconds: Double) {
        guard ready, seconds.isFinite else { return }
        position = seconds
        if duration > 0 {
            let sec = Int(seconds)
            if abs(sec - lastProgressSave) >= 5 {
                lastProgressSave = sec
                Store.shared.setProgress(video, seconds / duration)
            }
            if seconds >= duration - 0.4 && !isPlaying {
                playbackEnded()
            }
        }
    }

    private func playbackEnded() {
        guard ready else { return }
        Store.shared.setProgress(video, 1)
        if Store.shared.autoplayNext && !advanced {
            advanced = true
            onEnded?()
        }
    }

    // MARK: Transport

    func togglePlayPause() {
        guard let player else { return }
        if intendedPlaying {
            intendedPlaying = false
            player.pause()
            isPlaying = false
            Self.deactivateAudioSession()
        } else {
            intendedPlaying = true
            Self.activateAudioSession()
            player.play()
            player.rate = Float(rate)
            isPlaying = true
        }
        refreshBuffering()
    }

    func seek(to seconds: Double) async {
        guard let player else { return }
        noteSeek()
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        await player.seek(to: target,
                          toleranceBefore: .zero,
                          toleranceAfter: .zero)
    }

    /// Double-tap seek shared by inline and fullscreen: left half
    /// -10s, right half +10s, clamped, with haptic.
    func doubleTapSeek(forward: Bool, accumulator: SeekAccumulator) {
        let target = accumulator.next(position: position, duration: duration,
                                      forward: forward)
        noteSeek()
        Task { @MainActor in await self.seek(to: target) }
        Haptics.play(.selection)
    }

    /// Set playback speed; persisted when `store` is true (picker),
    /// not for the long-press 2x boost.
    func setSpeed(_ speed: Double, store: Bool) {
        rate = speed
        if intendedPlaying { player?.rate = Float(speed) }
        if store { Store.shared.setSpeed(speed) }
    }

    var currentSpeed: Double { rate }

    /// Teardown on disappear: stop watchdog, observers and playback;
    /// nothing keeps buffering or sounding off-screen.
    func teardown() {
        AppDiagnostics.shared.record("Playback closed", details: [
            "wasReady": ready ? "yes" : "no",
            "wasPlaying": intendedPlaying ? "yes" : "no"
        ])
        tornDown = true
        started = false
        generation += 1
        adaptiveUpgradeTask?.cancel()
        adaptiveUpgradeTask = nil
        watchdog?.cancel()
        watchdog = nil
        disposePlayer()
        ready = false
    }
}

/// AVPlayerLayer surface. The coordinator observes isReadyForDisplay so
/// poster/spinner removal follows the first rendered frame, not item-ready.
private struct PlayerLayerView: UIViewRepresentable {
    var player: AVPlayer?
    var cover: Bool
    var onFirstFrame: () -> Void

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    final class Coordinator {
        var onFirstFrame: () -> Void
        var didFire = false
        var observation: NSKeyValueObservation?

        init(onFirstFrame: @escaping () -> Void) {
            self.onFirstFrame = onFirstFrame
        }

        func observe(_ layer: AVPlayerLayer) {
            observation = layer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.didFire else { return }
                    self.didFire = true
                    self.onFirstFrame()
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onFirstFrame: onFirstFrame) }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.backgroundColor = .black
        view.playerLayer.backgroundColor = UIColor.black.cgColor
        context.coordinator.observe(view.playerLayer)
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        context.coordinator.onFirstFrame = onFirstFrame
        if view.playerLayer.player !== player {
            context.coordinator.didFire = false
            view.playerLayer.player = player
        }
        view.playerLayer.videoGravity = cover ? .resizeAspectFill : .resizeAspect
    }

    static func dismantleUIView(_ view: LayerView, coordinator: Coordinator) {
        coordinator.observation?.invalidate()
        coordinator.observation = nil
    }
}

/// Embed fallback (watch.dart `_playEmbed`): unrestricted JS, page
/// headers (Referer = watch page).
private struct EmbedWebView: UIViewRepresentable {
    var url: String
    var referer: String

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .black
        load(web)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        if web.url?.absoluteString != url { load(web) }
    }

    private func load(_ web: WKWebView) {
        guard let u = URL(string: url) else { return }
        var req = URLRequest(url: u)
        for (k, v) in Net.headers(referer) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        web.load(req)
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: ()) {
        web.stopLoading()
        web.loadHTMLString("", baseURL: nil)
    }
}

/// Gesture layer under the controls (player.dart / watch.dart):
/// tap toggles controls, double-tap a half seeks ∓10s, long-press
/// boosts to 2x (fullscreen), fast vertical swipe down closes
/// (fullscreen). UIKit recognizers keep the tap/double-tap arena
/// behavior Flutter had.
private struct PlayerGestureOverlay: UIViewRepresentable {
    var enableLongPress: Bool
    var enableSwipeDown: Bool
    var onTap: () -> Void
    var onDoubleTap: (Bool) -> Void // forward = right half
    var onLongPressBegan: () -> Void
    var onLongPressEnded: () -> Void
    var onSwipeDown: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let c = context.coordinator
        let doubleTap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tapped(_:)))
        tap.require(toFail: doubleTap)
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(tap)
        if enableLongPress {
            let long = UILongPressGestureRecognizer(target: c, action: #selector(Coordinator.longPressed(_:)))
            view.addGestureRecognizer(long)
        }
        if enableSwipeDown {
            let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.panned(_:)))
            view.addGestureRecognizer(pan)
        }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject {
        var parent: PlayerGestureOverlay
        init(parent: PlayerGestureOverlay) { self.parent = parent }

        @objc func tapped(_ g: UITapGestureRecognizer) { parent.onTap() }

        @objc func doubleTapped(_ g: UITapGestureRecognizer) {
            guard let view = g.view else { return }
            let x = g.location(in: view).x
            parent.onDoubleTap(x >= view.bounds.width / 2)
        }

        @objc func longPressed(_ g: UILongPressGestureRecognizer) {
            switch g.state {
            case .began: parent.onLongPressBegan()
            case .ended, .cancelled, .failed: parent.onLongPressEnded()
            default: break
            }
        }

        @objc func panned(_ g: UIPanGestureRecognizer) {
            guard g.state == .ended, let view = g.view else { return }
            if g.velocity(in: view).y > 900 {
                parent.onSwipeDown()
            }
        }
    }
}

/// YouTube-style skip indicator: +Ns on the RIGHT half, -Ns on the
/// LEFT half, never center. Fades out on its own.
private struct SeekFlash: View {
    var text: String
    /// true = right half (+), false = left half (-), nil = center
    /// (speed/fit feedback only).
    var forward: Bool?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var opacity = 1.0

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 6) {
                if let forward {
                    Image(systemName: forward ? "forward.fill" : "backward.fill")
                        .font(.system(size: 15))
                        .foregroundColor(.white)
                }
                Text(text)
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.55))
            .clipShape(Capsule())
            .opacity(opacity)
            .position(x: geo.size.width / 2 + offsetX(width: geo.size.width),
                      y: geo.size.height / 2)
        }
        .allowsHitTesting(false)
        .onAppear {
            // Dart: 700ms tween, fade in the 0.55...1 interval.
            if !reduceMotion {
                withAnimation(.easeOut(duration: 0.315).delay(0.385)) {
                    opacity = 0
                }
            }
        }
    }

    private func offsetX(width: CGFloat) -> CGFloat {
        switch forward {
        case .some(true): return width / 4   // Alignment(0.5, 0)
        case .some(false): return -width / 4 // Alignment(-0.5, 0)
        case .none: return 0
        }
    }
}

/// One controls surface (inline or fullscreen) over the shared model.
/// Seek has exactly one mechanism: scrub the progress bar, or
/// double-tap the left/right half for ∓10s. No redundant skip buttons.
private struct PlayerSurfaceView: View {
    @ObservedObject var model: PlayerModel
    var video: VideoItem
    var fullscreen: Bool
    /// Portrait 9:16 fill (pull-down): video covers the whole screen.
    var portraitFull = false
    /// Safe-area insets captured before ignoresSafeArea (fullscreen).
    var safeInsets: EdgeInsets?
    var onClose: () -> Void
    var onFullscreen: () -> Void

    @State private var controls = true
    @State private var cover: Bool
    init(model: PlayerModel, video: VideoItem, fullscreen: Bool,
         portraitFull: Bool = false, safeInsets: EdgeInsets? = nil,
         onClose: @escaping () -> Void,
         onFullscreen: @escaping () -> Void) {
        self.model = model; self.video = video
        self.fullscreen = fullscreen; self.portraitFull = portraitFull
        self.safeInsets = safeInsets; self.onClose = onClose
        self.onFullscreen = onFullscreen
        _cover = State(initialValue: portraitFull)
    }
    @State private var flash: String?
    @State private var flashForward: Bool?
    @State private var skipTotal = 0
    @State private var accumulator = SeekAccumulator()
    @State private var hideTask: Task<Void, Never>?
    @State private var flashTask: Task<Void, Never>?
    @State private var speedBefore = 1.0
    @State private var boosting = false
    @State private var showQuality = false
    @State private var showSpeed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var centerSize: CGFloat { fullscreen ? 40 : 30 }
    private var progressLabelSize: Double { fullscreen ? 12 : 11 }
    private var horizontalInset: CGFloat { fullscreen ? 16 : 14 }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                surface
                if model.ready && model.timeToFirstFrame == nil
                    && !model.useEmbed && !model.failed {
                    ZStack {
                        VideoThumb(video: video, targetMaxPixel: 1024)
                        Color.black.opacity(0.22)
                        if model.isPlaying || model.isBuffering {
                            ProgressView().progressViewStyle(.circular).tint(.white)
                        }
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
                if model.ready && !model.useEmbed && !model.failed {
                    PlayerGestureOverlay(
                        enableLongPress: fullscreen,
                        enableSwipeDown: fullscreen,
                        onTap: {
                            controls.toggle()
                            if controls { scheduleHide() }
                        },
                        onDoubleTap: { forward in skip(forward: forward) },
                        onLongPressBegan: {
                            speedBefore = model.currentSpeed
                            boosting = true
                            model.setSpeed(2, store: false)
                            showFlash("2x", forward: nil)
                        },
                        onLongPressEnded: {
                            boosting = false
                            model.setSpeed(speedBefore, store: false)
                        },
                        onSwipeDown: { onClose() })
                    if let flash {
                        SeekFlash(text: flash, forward: flashForward)
                            .id("\(flash)-\(String(describing: flashForward))")
                    }
                    controlsOverlay(safe: safeInsets ?? geo.safeAreaInsets)
                        .opacity(controls ? 1 : 0)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2),
                                   value: controls)
                        .allowsHitTesting(controls)
                }
                if model.failed {
                    failedOverlay
                }
            }
        }
        .background(Color.black)
        .onAppear { scheduleHide() }
        .onDisappear {
            hideTask?.cancel()
            flashTask?.cancel()
            if boosting { model.setSpeed(speedBefore, store: false) }
        }
        .confirmationDialog("Quality", isPresented: $showQuality, titleVisibility: .visible) {
            ForEach(Array(model.qualities.enumerated()), id: \.offset) { entry in
                let q = entry.element
                Button(q.index == model.currentIndex
                       ? "✓ \(q.candidate.label)" : q.candidate.label) {
                    model.switchQuality(q.index)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Playback speed", isPresented: $showSpeed, titleVisibility: .visible) {
            ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { x in
                Button(model.currentSpeed == x ? "✓ \(x)x" : "\(x)x") {
                    model.setSpeed(x, store: true)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var surface: some View {
        if model.useEmbed, let embed = model.embed {
            EmbedWebView(url: embed, referer: video.url)
        } else if model.ready {
            // Correct aspect always; cover = Fill, else Fit.
            PlayerLayerView(player: model.player, cover: fullscreen && cover,
                            onFirstFrame: { model.markFirstFrame() })
        } else if !model.failed {
            // Poster first: thumbnail under a dark veil + spinner
            // until the first frame is ready.
            ZStack {
                VideoThumb(video: video, targetMaxPixel: 1024)
                Color.black.opacity(0.45)
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
                    .scaleEffect(1.15) // ~radius 14 spinner
            }
            .clipped()
        }
    }

    private var failedOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 34))
                .foregroundColor(N.sub)
            Text("Could not play")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(N.text)
            Pressable(semanticLabel: "Retry", onTap: { model.retry() }) {
                Text("Retry")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(N.redDark)
                    .clipShape(Capsule())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(N.bg)
    }

    /// The one video-controls overlay (player_controls.dart), shared
    /// by inline and fullscreen with Dart's per-mode metrics.
    private func controlsOverlay(safe: EdgeInsets) -> some View {
        ZStack {
            // Scrim keeps white controls legible over any frame.
            GlassScrim.gradient()
            VStack(spacing: 0) {
                topRow(safe: safe)
                Spacer()
                ProgressBar(
                    position: model.position,
                    duration: model.duration,
                    buffered: model.buffered,
                    isPlaying: model.isPlaying,
                    isBuffering: model.isBuffering,
                    playbackSpeed: model.currentSpeed,
                    onSeek: { target in
                        accumulator.reset()
                        skipTotal = 0
                        flash = nil
                        flashForward = nil
                        Task { @MainActor in await model.seek(to: target) }
                        scheduleHide()
                    },
                    labelFontSize: progressLabelSize)
                    .padding(.horizontal,
                             horizontalInset + (fullscreen ? max(safe.leading, safe.trailing) : 0))
                    .padding(.bottom, fullscreen ? safe.bottom + 10 : 4)
            }
            // Center: hidden while a skip indicator shows; spinner
            // while buffering; else the play/pause glyph.
            if flashForward != nil {
                EmptyView()
            } else if model.isBuffering {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
                    .scaleEffect(1.15)
            } else {
                Glyph(icon: model.isPlaying ? "pause.fill" : "play.fill",
                      size: centerSize,
                      label: model.isPlaying ? "Pause" : "Play") {
                    model.togglePlayPause()
                    scheduleHide()
                }
            }
        }
    }

    private func topRow(safe: EdgeInsets) -> some View {
        HStack(spacing: 8) {
            if fullscreen {
                RoundIconButton(icon: "chevron.down", label: "Close",
                                size: 36, iconSize: 18, onTap: onClose)
                Text(video.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                RoundIconButton(
                    icon: cover ? "rectangle.compress.vertical"
                                : "rectangle.expand.vertical",
                    label: "Fit or fill", size: 36, iconSize: 18) {
                    cover.toggle()
                    showFlash(cover ? "Fill" : "Fit", forward: nil)
                }
                RoundIconButton(icon: "gauge", label: "Speed",
                                size: 36, iconSize: 18) {
                    showSpeed = true
                }
            } else {
                Spacer()
                if model.qualities.count > 1 {
                    RoundIconButton(icon: "slider.horizontal.3", label: "Quality",
                                    size: 34, iconSize: 17) {
                        showQuality = true
                    }
                }
                RoundIconButton(icon: "arrow.up.left.and.arrow.down.right",
                                label: "Fullscreen", size: 34, iconSize: 17,
                                onTap: onFullscreen)
            }
        }
        .padding(.horizontal, horizontalInset - 12
                 + (fullscreen ? max(safe.leading, safe.trailing) : 0))
        .padding(.top, fullscreen ? max(safe.top, 2) : 2)
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled && model.isPlaying {
                controls = false
            }
        }
    }

    private func showFlash(_ text: String, forward: Bool?) {
        flash = text
        flashForward = forward
        if forward == nil { skipTotal = 0 }
        flashTask?.cancel()
        flashTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            if Task.isCancelled { return }
            accumulator.reset()
            flash = nil
            flashForward = nil
            skipTotal = 0
        }
    }

    private func skip(forward: Bool) {
        model.doubleTapSeek(forward: forward, accumulator: accumulator)
        skipTotal = accumulateSkip(current: skipTotal,
                                   currentForward: flashForward, forward: forward)
        showFlash("\(forward ? "+" : "-")\(skipTotal)s", forward: forward)
    }
}

/// Inline player surface. Fullscreen (player.dart PlayerPage) is a
/// cover over the same model: landscape for wide video, portrait for
/// tall, immersive chrome, swipe-down / chevron to return.
struct PlayerView: View {
    var video: VideoItem
    var candidates: [StreamCandidate]
    var embed: String?
    var localFile: URL?
    var startupBeganAt: Date = Date()
    var onClose: () -> Void
    /// Called once at end-of-playback when autoplayNext is on (the
    /// caller owns Up Next navigation, as watch.dart did).
    var onEnded: (() -> Void)?

    @StateObject private var model: PlayerModel
    @State private var showFullscreen = false
    @State private var showPortrait = false

    init(video: VideoItem, candidates: [StreamCandidate], embed: String?,
         localFile: URL?, startupBeganAt: Date = Date(),
         onClose: @escaping () -> Void,
         onEnded: (() -> Void)? = nil) {
        self.video = video
        self.candidates = candidates
        self.embed = embed
        self.localFile = localFile
        self.startupBeganAt = startupBeganAt
        self.onClose = onClose
        self.onEnded = onEnded
        _model = StateObject(wrappedValue: PlayerModel(
            video: video, candidates: candidates, embed: embed, localFile: localFile,
            startupBeganAt: startupBeganAt))
    }

    var body: some View {
        PlayerSurfaceView(model: model, video: video, fullscreen: false,
                          onClose: onClose,
                          onFullscreen: {
                              // While a candidate is loading/recovering
                              // the player is about to be swapped —
                              // never hand it to fullscreen then.
                              guard model.ready else { return }
                              model.fullscreenOpen = true
                              showFullscreen = true
                          })
            .simultaneousGesture(
                DragGesture(minimumDistance: 30)
                    .onEnded { v in
                        // Pull down on the video: portrait 9:16 fullscreen.
                        guard model.ready,
                              v.translation.height > 70,
                              abs(v.translation.height) > abs(v.translation.width) * 1.5
                        else { return }
                        model.fullscreenOpen = true
                        showPortrait = true
                    })
            .onAppear {
                model.onEnded = onEnded
                model.start()
            }
            .onDisappear {
                // Teardown on disappear — but not when the fullscreen
                // cover is what covered us.
                if !showFullscreen && !showPortrait { model.teardown() }
            }
            .fullScreenCover(isPresented: $showPortrait,
                             onDismiss: { model.fullscreenClosed() }) {
                FullscreenPlayerView(model: model, video: video,
                                     portrait: true) {
                    showPortrait = false
                }
            }
            .fullScreenCover(isPresented: $showFullscreen,
                             onDismiss: { model.fullscreenClosed() }) {
                FullscreenPlayerView(model: model, video: video) {
                    showFullscreen = false
                }
            }
    }
}

private struct FullscreenPlayerView: View {
    @ObservedObject var model: PlayerModel
    var video: VideoItem
    var portrait = false
    var onClose: () -> Void

    var body: some View {
        GeometryReader { geo in
            PlayerSurfaceView(model: model, video: video, fullscreen: true,
                              portraitFull: portrait,
                              safeInsets: geo.safeAreaInsets,
                              onClose: onClose, onFullscreen: {})
                .ignoresSafeArea()
        }
            .background(Color.black)
            .statusBarHidden(true)
            .persistentSystemOverlays(.hidden)
            .onAppear {
                // playerOrientation: landscape, or portrait when the
                // video itself is tall. Immersive sticky chrome.
                if let item = model.player?.currentItem {
                    model.refreshAspect(item: item)
                }
                OrientationLock.player(
                    portrait: portrait
                        || (model.aspectRatio > 0 && model.aspectRatio < 1))
            }
            .onChange(of: model.aspectRatio) { ar in
                // Aspect can land after the cover appears (track
                // metadata); re-lock so portrait video never stays
                // sideways in a landscape mask.
                OrientationLock.player(portrait: portrait || (ar > 0 && ar < 1))
            }
            .onDisappear {
                // browseOrientation: back to portrait, edge-to-edge.
                OrientationLock.browse()
            }
    }

}
