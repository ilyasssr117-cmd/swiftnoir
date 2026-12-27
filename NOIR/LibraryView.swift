import SwiftUI

// Library tab — port of library.dart. Favorites / History / Downloads
// segmented; swipe or trash deletes one entry; active downloads show
// status, progress and pause/resume/cancel; completed downloads play
// from disk, save to Photos, share, or delete after confirmation.

struct LibraryView: View {
    @Binding var dockMinimized: Bool

    @State private var tab = 0 // 0 favorites, 1 history, 2 downloads
    @State private var deleting: Set<String> = []
    @State private var confirmDelete: VideoItem?
    @State private var scrollOffset: CGFloat = 0

    @ObservedObject private var store = Store.shared
    @ObservedObject private var downloads = Downloads.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.noirTabActive) private var tabActive

    var body: some View {
        let active = downloads.tasks.filter {
            $0.state == .downloading || $0.state == .paused || $0.state == .failed
        }
        let list = tab == 0 ? store.favorites : store.history
        let empty = tab == 2
            ? active.isEmpty && store.downloads.isEmpty
            : list.isEmpty

        ZStack(alignment: .top) {
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    Color.clear.frame(height: 0).id("libraryTop")
                    NoirSegmented(value: tab, options: [
                        (0, "Favorites"), (1, "History"), (2, "Downloads"),
                    ]) { tab = $0 }
                    .padding(.horizontal, Layout.margin)
                    .padding(.top, 8)
                    .padding(.bottom, 12)

                    if empty {
                        emptyState
                            .frame(minHeight: 320)
                    } else if tab == 2 {
                        ForEach(active, id: \.video.key) { task in
                            ActiveDownloadRow(task: task)
                        }
                        ForEach(store.downloads, id: \.key) { video in
                            completedRow(video)
                        }
                        Spacer().frame(height: Layout.dockInset)
                    } else {
                        ForEach(list.indices, id: \.self) { index in
                            let video = list[index]
                            libraryRow(video)
                                .task(id: "library-prefetch-\(video.key)-\(tabActive)") {
                                    guard tabActive, index % 8 == 0 else { return }
                                    await ImageCache.shared.prefetch(
                                        Array(list.dropFirst(index).prefix(8)),
                                        targetMaxPixel: 336)
                                }
                        }
                        Spacer().frame(height: Layout.dockInset)
                    }
                }
                .padding(.top, navBarRestingHeight)
                .scrollOffsetMarker()
            }
            .noirScrollTracking(offset: $scrollOffset, minimized: $dockMinimized)
            .onReceive(NotificationCenter.default.publisher(for: .noirScrollToTop)) { note in
                guard note.object as? Int == NoirTab.library.rawValue else { return }
                withAnimation(nil) { proxy.scrollTo("libraryTop", anchor: .top) }
            }
            }
            NavBar(title: "Library", shrink: scrollOffset / 10)
        }
        .background(N.bg.ignoresSafeArea())
        .ignoresSafeArea(edges: .top)
        .toolbar(.hidden, for: .navigationBar)
        .alert("Delete Download?",
               isPresented: Binding(get: { confirmDelete != nil },
                                    set: { if !$0 { confirmDelete = nil } }),
               presenting: confirmDelete) { video in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                deleting.insert(video.key)
                Task {
                    await Downloads.shared.deleteDownload(video)
                    deleting.remove(video.key)
                }
            }
        } message: { video in
            Text("“\(video.title)” will be removed from this device. "
                 + "You can download it again later.")
        }
    }

    // MARK: - Favorite / history row

    private func libraryRow(_ video: VideoItem) -> some View {
        SwipeToDelete {
            if tab == 0 { store.removeFavorite(video) }
            else { store.removeHistory(video) }
        } content: {
            HStack(spacing: 0) {
                NavigationLink(value: WatchRoute(video: video)) {
                    HStack(alignment: .top, spacing: 12) {
                        thumbWithBadge(video)
                        Text(video.title)
                            .font(N.card)
                            .lineSpacing(N.cardLineSpacing)
                            .foregroundColor(N.text)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(TapStyle(pressedOpacity: 0.7))
                Glyph(icon: "trash", size: 19, color: N.sub,
                      label: tab == 0 ? "Remove favorite" : "Remove from history") {
                    if tab == 0 { store.removeFavorite(video) }
                    else { store.removeHistory(video) }
                }
            }
            .padding(.horizontal, Layout.margin)
            .padding(.vertical, 6)
            .background(N.bg)
        }
    }

    private func thumbWithBadge(_ video: VideoItem) -> some View {
        ZStack(alignment: .bottomTrailing) {
            VideoThumb(video: video, targetMaxPixel: 336)
                .aspectRatio(16 / 9, contentMode: .fit)
            DurationBadge(text: video.durationText)
                .padding(5)
        }
        .frame(width: 112)
        .clipShape(RoundedRectangle(cornerRadius: N.rCard, style: .continuous))
    }

    // MARK: - Completed download row

    private func completedRow(_ video: VideoItem) -> some View {
        CompletedRow(video: video,
                     deleting: deleting.contains(video.key),
                     onDelete: { confirmDelete = video })
    }

    // MARK: - Empty states

    @ViewBuilder
    private var emptyState: some View {
        switch tab {
        case 0:
            Empty(icon: "heart", title: "No Favorites",
                  hint: "Use Favorite on a video page to save it here.")
        case 1:
            Empty(icon: "clock", title: "Nothing Watched Yet",
                  hint: "Videos you open will show up here.")
        default:
            Empty(icon: "arrow.down.circle", title: "No Downloads",
                  hint: "Use Download on a video page.")
        }
    }
}

/// Downloading / paused / failed: status, progress, and 44pt
/// pause-resume-retry + cancel controls. Tapping a paused or failed
/// row also resumes it.
private struct ActiveDownloadRow: View {
    @ObservedObject var task: DownloadTask
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let percent = Int(task.progress * 100)
        let size = task.totalBytes > 0
            ? "\(Downloads.formatBytes(task.downloadedBytes)) of \(Downloads.formatBytes(task.totalBytes))"
            : Downloads.formatBytes(task.downloadedBytes)
        let status: String = switch task.state {
        case .downloading:
            task.totalBytes > 0 ? "Downloading · \(percent)% · \(size)"
                                : "Downloading · \(size)"
        case .paused:
            task.totalBytes > 0 ? "Paused · \(percent)% · \(size)"
                                : "Paused · \(size)"
        case .failed:
            "Failed\(task.error.map { " · \($0)" } ?? "") · \(size) kept"
        default:
            size
        }
        let icon: String = switch task.state {
        case .failed: "exclamationmark.circle"
        case .paused: "pause.circle"
        default: "arrow.down.circle"
        }

        // Speed/ETA on their own line: one long status string was
        // ellipsized mid-speed and read as garbled overlap.
        let eta = task.etaSeconds.map {
            $0 >= 60 ? "\(Int(ceil(Double($0) / 60))) min left" : "\($0)s left"
        } ?? ""
        let subStatus = [
            task.state == .downloading && !task.speedLabel.isEmpty
                ? task.speedLabel : nil,
            eta.isEmpty ? nil : eta,
        ].compactMap { $0 }.joined(separator: " · ")

        HStack(spacing: 0) {
            Tap(pressedOpacity: 0.7,
                onTap: task.state == .downloading || task.stopping
                    ? nil
                    : { Downloads.shared.resume(task) }) {
                HStack(spacing: 12) {
                    ZStack {
                        VideoThumb(video: task.video, targetMaxPixel: 180)
                        Color.black.opacity(0.35)
                        Image(systemName: icon)
                            .font(.system(size: 18))
                            .foregroundColor(.white)
                    }
                    .frame(width: 72, height: 42)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(task.video.title)
                            .font(N.label)
                            .lineSpacing(N.labelLineSpacing)
                            .foregroundColor(N.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer().frame(height: 3)
                        Text(status)
                            .font(N.caption)
                            .lineSpacing(N.captionLineSpacing)
                            .monospacedDigit()
                            .foregroundColor(N.sub)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if !subStatus.isEmpty {
                            Text(subStatus)
                                .font(N.caption)
                                .lineSpacing(N.captionLineSpacing)
                                .monospacedDigit()
                                .foregroundColor(N.sub)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if let notice = task.notice {
                            Spacer().frame(height: 2)
                            Text(notice)
                                .font(N.caption)
                                .lineSpacing(N.captionLineSpacing)
                                .foregroundColor(N.sub)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer().frame(height: 6)
                        progressBar
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            if task.stopping {
                ProgressView()
                    .progressViewStyle(.circular)
                    .scaleEffect(0.9) // ~radius 9 spinner
                    .frame(width: 44, height: 44)
            } else {
            let glyphIcon: String = switch task.state {
                case .downloading: "pause.fill"
                case .failed: "arrow.clockwise"
                default: "play.fill"
            }
            let glyphLabel: String = switch task.state {
                case .downloading: "Pause download"
                case .failed: "Retry download"
                default: "Resume download"
            }
            Glyph(icon: glyphIcon,
                  size: 20, color: N.text,
                  label: glyphLabel) {
                if task.state == .downloading {
                    Downloads.shared.pause(task)
                } else {
                    Downloads.shared.resume(task)
                }
            }
            Glyph(icon: task.state == .failed ? "trash" : "xmark",
                  size: 18,
                  color: task.state == .failed ? N.red : N.sub,
                  label: task.state == .failed
                    ? "Delete failed download" : "Cancel download") {
                Downloads.shared.cancel(task)
            }
            }
        }
        .padding(.horizontal, Layout.margin)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var progressBar: some View {
        if task.totalBytes > 0 {
            bar(value: task.progress)
        } else if task.state == .downloading {
            ProgressView()
                .progressViewStyle(.linear)
                .tint(N.red)
                .frame(height: 3)
        } else {
            bar(value: 0)
        }
    }

    private func bar(value: Double) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                N.fill
                (task.state == .paused || task.state == .failed ? N.faint : N.red)
                    .frame(width: geo.size.width * min(max(value, 0), 1))
            }
        }
        .frame(height: 3)
        .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
    }
}

/// Completed download: tap plays it (from disk); size is the real file
/// length. Save to Photos / share / delete (with confirmation).
private struct CompletedRow: View {
    var video: VideoItem
    var deleting: Bool
    var onDelete: () -> Void

    @State private var fileSize: Int64?
    @State private var sizeLoaded = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            NavigationLink(value: WatchRoute(video: video)) {
                HStack(alignment: .top, spacing: 12) {
                    ZStack(alignment: .bottomTrailing) {
                        VideoThumb(video: video, targetMaxPixel: 336)
                            .aspectRatio(16 / 9, contentMode: .fit)
                        DurationBadge(text: video.durationText)
                            .padding(5)
                    }
                    .frame(width: 112)
                    .clipShape(RoundedRectangle(cornerRadius: N.rCard,
                                                style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(video.title)
                            .font(N.card)
                            .lineSpacing(N.cardLineSpacing)
                            .foregroundColor(N.text)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                        Text(sizeText)
                            .font(N.caption)
                            .lineSpacing(N.captionLineSpacing)
                            .foregroundColor(N.sub)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TapStyle(pressedOpacity: 0.7))
            .disabled(deleting)

            if deleting {
                ProgressView()
                    .progressViewStyle(.circular)
                    .scaleEffect(0.9) // ~radius 9 spinner
                    .frame(width: 44, height: 44)
            } else {
                Glyph(icon: "photo.on.rectangle", size: 20, color: N.text,
                      label: "Save to Photos") {
                    Task {
                        if let file = await Downloads.shared.localFile(video) {
                            let ok = await SaveToPhone.toPhotos(file: file)
                            toast(ok ? "Saved to Photos"
                                     : "Could not save to Photos",
                                  aboveDock: true)
                        } else {
                            toast("File missing", aboveDock: true)
                        }
                    }
                }
                Glyph(icon: "square.and.arrow.up", size: 20, color: N.text,
                      label: "Share or save to Files") {
                    Task {
                        if let file = await Downloads.shared.localFile(video) {
                            SaveToPhone.share(items: [file])
                        } else {
                            toast("File missing", aboveDock: true)
                        }
                    }
                }
                Glyph(icon: "trash", size: 20, color: N.sub,
                      label: "Delete download", onTap: onDelete)
            }
        }
        .padding(.horizontal, Layout.margin)
        .padding(.vertical, 6)
        .task(id: video.key) {
            fileSize = Downloads.shared.peekCompletedSize(video)
            fileSize = await Downloads.shared.completedSize(video)
            sizeLoaded = true
        }
    }

    private var sizeText: String {
        if let fileSize {
            return "\(Downloads.formatBytes(fileSize)) · \(video.durationText)"
        }
        return sizeLoaded ? "File missing · \(video.durationText)"
                          : video.durationText
    }
}

/// Swipe end-to-start to delete (Dart `Dismissible`): redDark
/// background, white trash at right pad 22, full swipe deletes.
private struct SwipeToDelete<Content: View>: View {
    var onDelete: () -> Void
    @ViewBuilder var content: Content

    @State private var offset: CGFloat = 0
    @State private var swiping = false

    var body: some View {
        ZStack(alignment: .trailing) {
            N.redDark
            Image(systemName: "trash")
                .font(.system(size: 20))
                .foregroundColor(.white)
                .padding(.trailing, 22)
            content
                .offset(x: offset)
        }
        .clipped()
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onChanged { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    if !swiping {
                        // Only claim clearly horizontal drags so the
                        // vertical scroll keeps working.
                        guard abs(dx) > abs(dy) * 1.5, dx < 0 else { return }
                        swiping = true
                    }
                    offset = min(dx, 0)
                }
                .onEnded { value in
                    let shouldDelete = swiping
                        && (value.translation.width < -120
                            || value.predictedEndTranslation.width < -220)
                    swiping = false
                    if shouldDelete {
                        withAnimation(.easeOut(duration: 0.2)) {
                            offset = -UIScreen.main.bounds.width
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            onDelete()
                        }
                    } else {
                        withAnimation(.easeOut(duration: 0.2)) { offset = 0 }
                    }
                }
        )
    }
}
