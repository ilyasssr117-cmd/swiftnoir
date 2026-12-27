import SwiftUI
import UIKit

// Watch page.

struct WatchView: View {
    @State private var video: VideoItem
    @State private var related: [VideoItem]

    @State private var candidates: [StreamCandidate] = []
    @State private var embed: String?
    @State private var localFile: URL?
    @State private var loading = true
    @State private var failed = false
    @State private var resolveTask: Task<Void, Never>?
    @State private var startupBeganAt = Date()
    /// Pull-down expansion 0...1 (YouTube style): the video grows
    /// gradually with the finger; release past the threshold opens
    /// landscape 16:9 fullscreen, otherwise it springs back.
    @State private var expand: CGFloat = 0
    @State private var fullscreenRequest = false

    @ObservedObject private var store = Store.shared
    @ObservedObject private var downloads = Downloads.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    init(video: VideoItem, related: [VideoItem] = []) {
        _video = State(initialValue: video)
        _related = State(initialValue: related)
    }

    var body: some View {
        let upNext = related.filter {
            $0.key != video.key
                && !$0.thumb.trimmingCharacters(in: .whitespaces).isEmpty
        }
        VStack(spacing: 0) {
            // Player is pinned above the scroll view.
            Color.black.frame(height: Layout.safeTop)
            surface
                .overlay(alignment: .topLeading) {
                    PageBackButton()
                        .padding(.leading, 12)
                        .padding(.top, 12)
                }
                .frame(height: surfaceHeight)
                .background(Color.black)
                .clipShape(Rectangle())
                .simultaneousGesture(pullGesture)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 0).id("watchTop")
                        Text(video.title)
                            .font(N.scaled(16, weight: .semibold))
                            .tracking(-0.3)
                            .foregroundColor(N.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Layout.margin)
                            .padding(.top, 14)
                            .padding(.bottom, 2)
                        actions
                            .padding(.horizontal, Layout.margin)
                            .padding(.top, 12)
                        if !upNext.isEmpty {
                            SectionTitle(text: "Up Next", top: 20, bottom: 12)
                            ForEach(Array(upNext.prefix(30)), id: \.key) { next in
                                VideoRow(video: next, related: related) {
                                    // pushReplacement: swap in place, back
                                    // still returns to the list.
                                    replace(with: next)
                                    proxy.scrollTo("watchTop", anchor: .top)
                                }
                                .padding(.horizontal, Layout.margin)
                                .padding(.bottom, 14)
                            }
                        }
                    }
                    .padding(.bottom, 32 + Layout.safeBottom)
                }
            }
        }
        .background(N.bg.ignoresSafeArea())
        .ignoresSafeArea(edges: .top)
        .toolbar(.hidden, for: .navigationBar)

        .onAppear {
            // Deferred in Dart so addHistory's notify cannot land
            // during the push; onAppear is already after it.
            store.addHistory(video)
            if loading && candidates.isEmpty && localFile == nil && embed == nil {
                resolve()
            }
        }
        .onDisappear { resolveTask?.cancel() }
    }

    private var surfaceHeight: CGFloat {
        let w = UIScreen.main.bounds.width
        let base = w * 9 / 16
        let full = UIScreen.main.bounds.height * 0.72
        return base + expand * max(0, full - base)
    }

    private var pullGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onChanged { v in
                guard v.translation.height > 0,
                      abs(v.translation.height) > abs(v.translation.width)
                else { return }
                expand = min(1, v.translation.height / 320)
            }
            .onEnded { _ in
                if expand > 0.35 {
                    fullscreenRequest = true
                }
                withAnimation(UIAccessibility.isReduceMotionEnabled ? nil
                              : .spring(response: 0.35, dampingFraction: 0.85)) {
                    expand = 0
                }
            }
    }

    // MARK: - Video surface (watch.dart `_surface`)

    @ViewBuilder
    private var surface: some View {
        if loading {
            ZStack {
                VideoThumb(video: video, targetMaxPixel: 1024, square: true)
                Color.black.opacity(0.45)
                Loading()
            }
        } else if failed {
            Empty(icon: "exclamationmark.triangle",
                  title: "Could not play",
                  action: "Retry", onAction: retry, inDock: false)
                .background(N.bg)
        } else {
            PlayerView(video: video, candidates: candidates, embed: embed,
                       localFile: localFile, startupBeganAt: startupBeganAt,
                       onClose: { dismiss() },
                       onEnded: {
                           // watch.dart `_tick`: autoplayNext advances
                           // to the first related video that isn't the
                           // current one, pushReplacement (here: swap
                           // in place, `related` unchanged, back still
                           // returns to the list). Empty rest = stay.
                           // PlayerModel already gates on the
                           // autoplayNext setting and fires once.
                           let rest = related.filter { $0.key != video.key }
                           if let next = rest.first {
                               replace(with: next)
                           }
                       },
                       fullscreenRequest: $fullscreenRequest)
        }
    }

    // MARK: - Resolution (watch.dart `_resolve`)

    private func resolve() {
        resolveTask?.cancel()
        startupBeganAt = Date()
        loading = true
        failed = false
        let current = video
        resolveTask = Task { @MainActor in
            // A downloaded copy plays from disk — that is what
            // Download is for.
            if let local = await Downloads.shared.localFile(current) {
                if Task.isCancelled || current.key != video.key { return }
                localFile = local
                candidates = []
                embed = nil
                loading = false
                return
            }
            let res = await Streams.resolve(pageUrl: current.url,
                                            expectedSeconds: current.seconds)
            if Task.isCancelled || current.key != video.key { return }
            candidates = res.candidates
            embed = res.embed
            localFile = nil
            if candidates.isEmpty && embed == nil {
                Streams.invalidate(current.url)
                loading = false
                failed = true
            } else {
                loading = false
            }
        }
    }

    private func retry() {
        // Fresh extraction: forget the resolved links so Retry
        // re-resolves from scratch (Dart also retries at low quality,
        // which PlayerView owns in this port).
        Streams.invalidate(video.url)
        candidates = []
        embed = nil
        localFile = nil
        resolve()
    }

    private func replace(with next: VideoItem) {
        video = next
        candidates = []
        embed = nil
        localFile = nil
        store.addHistory(next)
        resolve()
    }

    // MARK: - Action row (watch.dart `_action` / `_downloadAction`)

    private var actions: some View {
        let fav = store.isFav(video)
        let task = downloads.task(for: video)
        let downloaded = store.downloads.contains { $0.key == video.key }
            || downloads.isDownloaded(video)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                action(icon: fav ? "heart.fill" : "heart",
                       label: fav ? "Favorited" : "Favorite",
                       tint: fav ? N.red : nil) {
                    Haptics.play(.light)
                    store.toggleFav(video)
                }
                downloadAction(task: task, downloaded: downloaded)
                if downloaded && (task == nil || task?.state == .done) {
                    action(icon: "photo.on.rectangle", label: "Save") {
                        Task {
                            if let file = await downloads.localFile(video) {
                                let ok = await SaveToPhone.toPhotos(file: file)
                                toast(ok ? "Saved to Photos"
                                         : "Could not save to Photos")
                            }
                        }
                    }
                    action(icon: "square.and.arrow.up", label: "Share") {
                        Task {
                            if let file = await downloads.localFile(video) {
                                SaveToPhone.share(items: [file])
                            }
                        }
                    }
                }
            }
            if let task, isActive(task) {
                Spacer().frame(height: 10)
                DownloadProgressCard(task: task)
            }
        }
    }

    private func isActive(_ task: DownloadTask) -> Bool {
        task.state == .downloading || task.state == .paused
            || task.state == .failed
    }

    /// One compact action chip: icon over short label, single row.
    /// Label scales down instead of truncating (Downloaded always fits).
    private func action(icon: String, label: String, tint: Color? = nil,
                        onTap: @escaping () -> Void) -> some View {
        Pressable(semanticLabel: label, onTap: onTap) {
            chip(icon: icon, label: label,
                 iconColor: tint ?? N.text, labelColor: N.text)
        }
        .frame(maxWidth: .infinity)
    }

    /// Non-interactive state chip. Unavailable/stream-only states are
    /// not rendered as buttons, so users cannot tap a dead action.
    private func downloadStatus(icon: String, label: String) -> some View {
        chip(icon: icon, label: label, iconColor: N.sub, labelColor: N.sub)
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }

    private func chip(icon: String, label: String,
                      iconColor: Color, labelColor: Color) -> some View {
        VStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 19))
                .foregroundColor(iconColor)
            Text(label)
                .font(N.scaled(11.5, weight: .semibold))
                .foregroundColor(labelColor)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 54)
        .padding(.horizontal, 4)
        .background(N.fill)
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(N.line, lineWidth: 0.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private func downloadAction(task: DownloadTask?, downloaded: Bool) -> some View {
        if downloaded && (task == nil || task?.state == .done) {
            action(icon: "checkmark.circle.fill", label: "Downloaded",
                   tint: N.red) {
                toast("Already in Library.")
            }
        } else if let task {
            switch task.state {
            case .downloading:
                action(icon: "pause.circle", label: "Pause") {
                    downloads.pause(task)
                }
            case .paused:
                action(icon: "play.circle", label: "Resume") {
                    downloads.resume(task)
                }
            case .failed:
                if (task.error ?? "").contains("No downloadable stream found") {
                    downloadStatus(icon: "exclamationmark.circle",
                                   label: "Unavailable")
                } else {
                    action(icon: "arrow.clockwise", label: "Retry") {
                        downloads.resume(task)
                    }
                }
            default:
                action(icon: "arrow.down.circle", label: "Download") {
                    downloads.download(video)
                    toast("Downloading. Find it in Library.")
                }
            }
        } else if loading {
            downloadStatus(icon: "hourglass", label: "Checking")
        } else if !candidates.isEmpty || localFile != nil {
            // HLS downloads too, so any resolved candidate is downloadable.
            action(icon: "arrow.down.circle", label: "Download") {
                downloads.download(video)
                toast("Downloading. Find it in Library.")
            }
        } else if embed != nil {
            downloadStatus(icon: "lock.circle", label: "Stream only")
        } else {
            downloadStatus(icon: "exclamationmark.circle", label: "Unavailable")
        }
    }
}

/// Live download state on the video page: %, size, bar, and delete
/// without leaving the page (watch.dart `_downloadProgress`).
private struct DownloadProgressCard: View {
    @ObservedObject var task: DownloadTask
    @Environment(\.colorScheme) private var colorScheme
    @State private var confirmCancel = false

    var body: some View {
        let percent = Int(task.progress * 100)
        let size = task.totalBytes > 0
            ? "\(Downloads.formatBytes(task.downloadedBytes)) of \(Downloads.formatBytes(task.totalBytes))"
            : Downloads.formatBytes(task.downloadedBytes)
        let label: String = switch task.state {
        case .downloading: "Downloading \(percent)% · \(size)"
        case .paused: "Paused · \(percent)% · \(size)"
        case .failed: "Failed\(task.error.map { " · \($0)" } ?? "") · \(size) kept"
        default: size
        }
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .top, spacing: 8) {
                    // Two lines allowed: the full size must show
                    // ("10.1 MB of 1..." truncation on the phone).
                    Text(label)
                        .font(N.caption)
                        .lineSpacing(N.captionLineSpacing)
                        .monospacedDigit()
                        .foregroundColor(N.text)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if task.state == .downloading && !task.speedLabel.isEmpty {
                        Text(task.speedLabel)
                            .font(N.caption)
                            .lineSpacing(N.captionLineSpacing)
                            .monospacedDigit()
                            .foregroundColor(N.text)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        N.surface2
                        (task.state == .downloading ? N.red : N.faint)
                            .frame(width: geo.size.width
                                   * min(max(task.progress, 0), 1))
                    }
                }
                .frame(height: 4)
                .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
            }
            if task.stopping {
                ProgressView()
                    .progressViewStyle(.circular)
                    .scaleEffect(0.9) // ~radius 9 spinner
                    .frame(width: 44, height: 44)
            } else {
                Glyph(icon: "trash", size: 19, color: N.red,
                      label: "Delete download") {
                    confirmCancel = true
                }
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 10)
        .background(N.fill)
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(N.line, lineWidth: 0.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .confirmationDialog("Remove this download?", isPresented: $confirmCancel,
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Downloads.shared.cancel(task) }
            Button("Keep", role: .cancel) {}
        }
    }
}
