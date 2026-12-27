import SwiftUI

// Library tab. Favorites / History / Downloads.

struct LibraryView: View {
    @Binding var dockMinimized: Bool
    @State private var tab = 0 // 0 favorites, 1 history, 2 downloads
    @State private var deleting: Set<String> = []
    @State private var confirmDelete: VideoItem?
    @State private var scrollOffset: CGFloat = 0
    @State private var undo: Removed?

    private struct Removed: Equatable {
        let id = UUID()
        var video: VideoItem
        var index: Int
        var favorite: Bool
    }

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
                        ForEach(Array(list.enumerated()), id: \.element.key) { index, video in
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
                .scrollOffsetMarker()
            }
            .noirScrollTracking(offset: $scrollOffset, minimized: $dockMinimized)
            .onReceive(NotificationCenter.default.publisher(for: .noirScrollToTop)) { note in
                guard note.object as? Int == NoirTab.library.rawValue else { return }
                withAnimation(nil) { proxy.scrollTo("libraryTop", anchor: .top) }
            }
            }
        }
        .background(N.bg.ignoresSafeArea())
        .overlay(alignment: .bottom) { undoBar }
        .task(id: undo?.id) {
            guard undo != nil, !UIAccessibility.isVoiceOverRunning else { return }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled { undo = nil }
        }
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

    private func remove(_ video: VideoItem) {
        let favorite = tab == 0
        let list = favorite ? store.favorites : store.history
        guard let index = list.firstIndex(where: { $0.key == video.key }) else { return }
        if favorite { store.removeFavorite(video) }
        else { store.removeHistory(video) }
        Haptics.play(.light)
        undo = Removed(video: video, index: index, favorite: favorite)
        UIAccessibility.post(notification: .announcement,
                             argument: "Removed. Undo available.")
    }

    @ViewBuilder
    private var undoBar: some View {
        if let item = undo {
            GlassSurface(borderRadius: 999) {
                HStack {
                    Text("Removed")
                        .font(N.body)
                        .foregroundColor(N.text)
                    Spacer()
                    NoirButton(label: "Undo", style: .tertiary, onPressed: {
                        store.restore(item.video, at: item.index,
                                      favorite: item.favorite)
                        undo = nil
                    })
                }
                .padding(.leading, 18)
                .padding(.trailing, 6)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, Layout.dockBottomGap + N.dockBar + 12)
            .ignoresSafeArea(.container, edges: .bottom)
        }
    }

    private func libraryRow(_ video: VideoItem) -> some View {
        SwipeToDelete {
            remove(video)
        } content: {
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
            .padding(.horizontal, Layout.margin)
            .padding(.vertical, 6)
            .background(N.bg)
            .contextMenu {
                Button(role: .destructive) { remove(video) } label: {
                    Label(tab == 0 ? "Remove Favorite" : "Remove from History",
                          systemImage: "trash")
                }
            }
            .accessibilityAction(named: "Remove") { remove(video) }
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
    @State private var confirmCancel = false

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
                confirmCancel = true
            }
            }
        }
        .confirmationDialog("Remove this download?", isPresented: $confirmCancel,
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Downloads.shared.cancel(task) }
            Button("Keep", role: .cancel) {}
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
                Menu {
                    Button {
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
                    } label: { Label("Save to Photos", systemImage: "photo.on.rectangle") }
                    Button {
                        Task {
                            if let file = await Downloads.shared.localFile(video) {
                                SaveToPhone.share(items: [file])
                            } else {
                                toast("File missing", aboveDock: true)
                            }
                        }
                    } label: { Label("Share or Save to Files", systemImage: "square.and.arrow.up") }
                    Button(role: .destructive, action: onDelete) {
                        Label("Delete Download", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 20))
                        .foregroundColor(N.text)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Download options")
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
    @GestureState private var touching = false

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
                .updating($touching) { _, state, _ in state = true }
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
                    // A quick flick alone never deletes.
                    let shouldDelete = swiping
                        && value.translation.width < -UIScreen.main.bounds.width * 0.45
                    swiping = false
                    if shouldDelete {
                        withAnimation(.easeOut(duration: 0.2)) {
                            offset = -UIScreen.main.bounds.width
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            onDelete()
                            // Same id comes back on Undo: don't keep it off screen.
                            offset = 0
                        }
                    } else {
                        withAnimation(.easeOut(duration: 0.2)) { offset = 0 }
                    }
                }
        )
        .onChange(of: touching) { down in
            guard !down else { return }
            DispatchQueue.main.async {
                if swiping {
                    swiping = false
                    withAnimation(.easeOut(duration: 0.2)) { offset = 0 }
                }
            }
        }
    }
}
