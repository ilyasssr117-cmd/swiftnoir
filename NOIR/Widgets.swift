import SwiftUI

// Shared widgets — port of widgets.dart.

/// Navigation value for a watch page (video + its Up Next list).
/// Registered once per tab root; cards push it, the shell hides the
/// dock while any tab's path is non-empty (Flutter pushes WatchPage on
/// the root navigator, covering the dock).
struct WatchRoute: Hashable {
    var video: VideoItem
    var related: [VideoItem]
    init(video: VideoItem, related: [VideoItem] = []) {
        self.video = video
        self.related = related
    }
}

/// NOIR mark: a bold N cut by a play triangle, signal red on black.
/// Geometric, flat, no glow.
struct NoirMark: View {
    var size: CGFloat = 36
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { ctx, canvasSize in
            let w = canvasSize.width, h = canvasSize.height
            let red = GraphicsContext.Shading.color(N.red)
            let stem = w * 0.13
            let top = h * 0.24, bottom = h * 0.76
            let left = w * 0.24, right = w * 0.76
            ctx.fill(Path(CGRect(x: left, y: top, width: stem, height: bottom - top)),
                     with: red)
            ctx.fill(Path(CGRect(x: right - stem, y: top, width: stem,
                                 height: bottom - top)), with: red)
            var diag = Path()
            diag.move(to: CGPoint(x: left, y: top))
            diag.addLine(to: CGPoint(x: left + stem, y: top))
            diag.addLine(to: CGPoint(x: right, y: bottom))
            diag.addLine(to: CGPoint(x: right - stem, y: bottom))
            diag.closeSubpath()
            ctx.fill(diag, with: red)
            // Play triangle cut into the diagonal, in background black.
            let cx = w * 0.5, cy = h * 0.5, tw = w * 0.16, th = h * 0.20
            var tri = Path()
            tri.move(to: CGPoint(x: cx - tw * 0.4, y: cy - th / 2))
            tri.addLine(to: CGPoint(x: cx - tw * 0.4, y: cy + th / 2))
            tri.addLine(to: CGPoint(x: cx + tw * 0.75, y: cy))
            tri.closeSubpath()
            ctx.fill(tri, with: .color(Color(hex: 0x0A0A0B)))
        }
        .frame(width: size, height: size)
        .background(Color(hex: 0x0A0A0B))
        .overlay {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .strokeBorder(N.line, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
    }
}

struct Wordmark: View {
    var mark: CGFloat = 34
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            NoirMark(size: mark)
            (Text("NOIR")
                .font(N.scaled(mark * 0.62, weight: .heavy))
                .tracking(3)
                .foregroundColor(N.text)
             + Text(".")
                .font(N.scaled(mark * 0.62, weight: .heavy))
                .foregroundColor(N.red))
        }
    }
}

/// Thumbnail cell with a stable matte placeholder and a native crossfade.
struct VideoThumb: View {
    var video: VideoItem
    var targetMaxPixel: Int = 480
    /// Player surfaces are square-cornered; cards stay rounded.
    var square = false
    @State private var image: UIImage?
    @State private var finalImageOpacity = 0.0
    @State private var loadID = UUID()
    @State private var failed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.noirTabActive) private var tabActive

    var body: some View {
        // The container decides the size, never the image: a portrait
        // poster in a ZStack used to impose its own tall height on the
        // card (rows of mixed heights, content escaping the frame).
        // Color.clear takes the proposed size; gradient, poster and
        // icon are overlays, which cannot change that size, and the
        // poster is clipped to it whatever its own aspect ratio is.
        Color.clear
            .overlay {
                N.fill
            }
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .opacity(finalImageOpacity)
                }
            }
            .overlay {
                if image == nil {
                    Image(systemName: failed ? "photo" : "play.rectangle.fill")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundColor(N.red.opacity(failed ? 0.30 : 0.20))
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: square ? 0 : N.rCard, style: .continuous))
            .accessibilityHidden(true)
        .task(id: "\(video.thumb)|\(targetMaxPixel)|\(tabActive)") {
            guard tabActive else { return }
            // Same-frame paint when the decoded poster is already in
            // memory (scrolling back): no task restart, no crossfade.
            if let hit = ImageCache.shared.peek(
                url: video.thumb, targetMaxPixel: targetMaxPixel) {
                image = hit
                finalImageOpacity = 1
                failed = false
                return
            }
            let requestID = UUID()
            loadID = requestID
            image = nil
            finalImageOpacity = 0
            failed = false

            let referer = video.referer.isEmpty ? video.url : video.referer
            let loaded = await ImageCache.shared.image(
                url: video.thumb, referer: referer,
                targetMaxPixel: targetMaxPixel)

            guard !Task.isCancelled, loadID == requestID else { return }
            if let loaded {
                if reduceMotion {
                    image = loaded
                    finalImageOpacity = 1
                } else {
                    withAnimation(.easeOut(duration: 0.18)) {
                        image = loaded
                        finalImageOpacity = 1
                    }
                }
            } else {
                failed = true
            }
        }
    }
}

/// Tap target with the iOS press response: content dims while held.
struct Tap<Content: View>: View {
    var pressedOpacity: Double = 0.55
    var onTap: (() -> Void)?
    @ViewBuilder var content: Content

    var body: some View {
        Button { onTap?() } label: { content }
            .buttonStyle(TapStyle(pressedOpacity: pressedOpacity))
            .disabled(onTap == nil)
    }
}

struct TapStyle: ButtonStyle {
    var pressedOpacity: Double = 0.55
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? pressedOpacity : 1)
            .animation(.easeInOut(duration: 0.09), value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

/// Plain icon button (no circle, no ripple) with a 44pt hit area.
struct Glyph: View {
    var icon: String
    var size: CGFloat = 22
    var color: Color = .white
    var label: String?
    var onTap: () -> Void

    var body: some View {
        Tap(onTap: onTap) {
            Image(systemName: icon)
                .font(.system(size: size))
                .foregroundColor(color)
                .frame(width: max(size, 44), height: max(size, 44))
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label ?? "")
    }
}

/// iOS action-sheet picker (widgets.dart `showPicker`): title, options
/// with a checkmark on the current value, Cancel. Presented as a
/// confirmation dialog — the system action sheet, as in Dart.
struct NoirPicker<T: Hashable>: ViewModifier {
    @Binding var isPresented: Bool
    var title: String
    var options: [(T, String)]
    var selected: T?
    var onPick: (T) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: $isPresented,
                                   titleVisibility: .visible) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button(option.0 == selected ? "✓ \(option.1)" : option.1) {
                    onPick(option.0)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

extension View {
    func noirPicker<T: Hashable>(
        isPresented: Binding<Bool>, title: String,
        options: [(T, String)], selected: T?,
        onPick: @escaping (T) -> Void
    ) -> some View {
        modifier(NoirPicker(isPresented: isPresented, title: title,
                            options: options, selected: selected, onPick: onPick))
    }
}

struct DurationBadge: View {
    var text: String
    var body: some View {
        Text(text)
            .font(N.scaled(11, weight: .semibold))
            .monospacedDigit()
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(Color.black.opacity(0.72))
            .clipShape(Capsule())
    }
}

/// Section heading: red tick + 19pt bold, like Apple Music shelves.
/// Page title inside the scroll content: scrolls away with the page,
/// never pinned. Left-aligned large title, iOS style.
struct PageTitle: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.largeTitle.bold())
            .accessibilityAddTraits(.isHeader)
            .tracking(-0.5)
            .foregroundColor(N.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Layout.margin)
            .padding(.top, 8)
            .padding(.bottom, 12)
    }
}

struct SectionTitle: View {
    var text: String
    var top: CGFloat = 18
    var bottom: CGFloat = 10
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            Text(text)
                .font(N.head)
                .accessibilityAddTraits(.isHeader)
                .lineSpacing(N.headLineSpacing)
                .tracking(-0.3)
                .foregroundColor(N.text)
            Spacer()
        }
        .padding(.horizontal, Layout.margin)
        .padding(.top, top)
        .padding(.bottom, bottom)
    }
}

/// Grid columns from inner width (widgets.dart `videoGridDelegate`):
/// ≥900 → 4, ≥560 → 3, else 2. Cross spacing 12, main spacing 18.
func videoGridColumns(innerWidth: CGFloat) -> [GridItem] {
    let cols = innerWidth >= 900 ? 4 : (innerWidth >= 560 ? 3 : 2)
    return Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                 count: cols)
}

struct VideoCard: View {
    var video: VideoItem
    var related: [VideoItem] = []
    var targetMaxPixel: Int = 600
    @Environment(\.colorScheme) private var colorScheme
    private var progress: Double { Store.shared.progressOf(video) }

    var body: some View {
        NavigationLink(value: WatchRoute(video: video, related: related)) {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .bottomTrailing) {
                    VideoThumb(video: video, targetMaxPixel: targetMaxPixel)
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    DurationBadge(text: video.durationText)
                        .padding(6)
                    if progress > 0 {
                        VStack {
                            Spacer()
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Color.black.opacity(0.38)
                                    N.red.frame(width: geo.size.width * progress)
                                }
                            }
                            .frame(height: 3)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: N.rCard, style: .continuous))
                .overlay {
                    // Hairline edge, as on system artwork.
                    RoundedRectangle(cornerRadius: N.rCard, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5)
                }
                Spacer().frame(height: 8)
                Text(video.title)
                    .font(N.card)
                    .lineSpacing(N.cardLineSpacing)
                    .foregroundColor(N.text)
                    // Two lines, with the space for both always
                    // reserved: every card is the same height and
                    // rows align. (A hand-computed frame height
                    // clipped line two into a one-line ellipsis.)
                    .lineLimit(2, reservesSpace: true)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .buttonStyle(TapStyle(pressedOpacity: 0.7))
        .accessibilityLabel("\(video.title), \(video.durationText)")
        .accessibilityValue(progress > 0 ? "\(Int(progress * 100)) percent watched" : "")
    }
}

/// Two/three/four-column video grid. `bottom` nil keeps full dock
/// clearance; pass a small value when a PageBar follows.
struct VideoGrid: View {
    var videos: [VideoItem]
    var related: [VideoItem]?
    var top: CGFloat = 0
    var bottom: CGFloat?

    @Environment(\.noirTabActive) private var tabActive

    var body: some View {
        // Duplicates stay (R5): identity is per-occurrence, not per-URL.
        let shown = videos.filter {
            !$0.thumb.trimmingCharacters(in: .whitespaces).isEmpty
        }
        let columns = videoGridColumns(
            innerWidth: UIScreen.main.bounds.width - Layout.margin * 2)
        let cellWidth = (UIScreen.main.bounds.width - Layout.margin * 2
                         - CGFloat(max(0, columns.count - 1)) * 12)
            / CGFloat(max(1, columns.count))
        let targetPixels = min(NOIRResourceBudget.current.thumbnailMaxPixel,
                               Int(cellWidth * UIScreen.main.scale))
        LazyVGrid(columns: columns, spacing: 24) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, _ in
                let video = shown[index]
                VideoCard(video: video, related: related ?? shown,
                          targetMaxPixel: targetPixels)
                    .task(id: "prefetch-\(video.id)-\(tabActive)") {
                        // One prefetch task per grid. Visible cells load
                        // themselves; speculative posters run at utility
                        // priority behind the visible cards.
                        guard tabActive, index == 0 else { return }
                        let upcoming = Array(shown.dropFirst(1).prefix(
                            NOIRResourceBudget.current.thumbnailPrefetchCount))
                        await ImageCache.shared.prefetch(
                            upcoming, targetMaxPixel: targetPixels)
                        if let first = shown.first {
                            // On iPhone XS, let visible posters claim the image
                            // gate and finish their first paint before warming a
                            // stream resolver. This keeps scroll/render work ahead
                            // of speculative network and parsing work.
                            if NOIRResourceBudget.current.isLowMemory {
                                try? await Task.sleep(nanoseconds: 700_000_000)
                                guard !Task.isCancelled, tabActive else { return }
                            }
                            await Streams.prefetch([first])
                        }
                    }
            }
        }
        .padding(.horizontal, Layout.margin)
        .padding(.top, top)
        .padding(.bottom, bottom ?? Layout.dockInset)
    }
}

struct VideoRow: View {
    var video: VideoItem
    var related: [VideoItem] = []
    /// When set (Up Next), tapping replaces the current watch page
    /// instead of pushing — Dart `pushReplacement`.
    var onTap: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if let onTap {
                Button(action: onTap) { row }
                    .buttonStyle(TapStyle(pressedOpacity: 0.7))
            } else {
                NavigationLink(value: WatchRoute(video: video, related: related)) { row }
                    .buttonStyle(TapStyle(pressedOpacity: 0.7))
            }
        }
    }

    private var row: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                VideoThumb(video: video, targetMaxPixel: 384)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                DurationBadge(text: video.durationText)
                    .padding(5)
            }
            .frame(width: 128)
            .clipShape(RoundedRectangle(cornerRadius: N.rCard, style: .continuous))
            Text(video.title)
                .font(N.card)
                .lineSpacing(N.cardLineSpacing)
                .foregroundColor(N.text)
                .lineLimit(2)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .padding(.top, 1)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

/// Empty state in the system style: quiet icon, bold title, plain text.
struct Empty: View {
    var icon: String
    var title: String
    var hint: String?
    var action: String?
    var onAction: (() -> Void)?
    /// True on the main tabs (reserves room for the tab bar); false
    /// inside a small box such as the video surface.
    var inDock = true

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: icon)
                .font(.system(size: inDock ? 44 : 28))
                .foregroundColor(N.faint)
                .accessibilityHidden(true)
            Spacer().frame(height: inDock ? 14 : 6)
            Text(title)
                .font(N.scaled(inDock ? 20 : 16, weight: .bold))
                .lineSpacing(N.lineSpacing(size: inDock ? 20 : 16,
                                            height: 1.2))
                .tracking(-0.3)
                .foregroundColor(N.text)
                .multilineTextAlignment(.center)
            if let hint, inDock {
                Spacer().frame(height: 6)
                Text(hint)
                    .font(N.body)
                    .lineSpacing(N.bodyLineSpacing)
                    .foregroundColor(N.sub)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
            }
            if let action, let onAction {
                Spacer().frame(height: 14)
                NoirButton(label: action, style: .secondary, onPressed: onAction)
            }
        }
        .padding(.horizontal, 32)
        .padding(.top, inDock ? 24 : 8)
        .padding(.bottom, inDock ? Layout.dockInset : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct Loading: View {
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        ProgressView()
            .progressViewStyle(.circular)
            .tint(N.sub)
            .scaleEffect(1.3) // ~radius 13 spinner
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Placeholder grid shown while the first results load: the layout is
/// already in place, so nothing jumps when real cards arrive.
struct SkeletonGrid: View {
    @State private var shimmer = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        LazyVGrid(columns: videoGridColumns(
                    innerWidth: UIScreen.main.bounds.width - Layout.margin * 2),
                  spacing: 18) {
            ForEach(0..<8, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 0) {
                    RoundedRectangle(cornerRadius: N.rCard, style: .continuous)
                        .fill(placeholderGradient)
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    // Same total height as a real card's title block
                    // (8 + two reserved lines), so nothing jumps
                    // when results replace the skeleton.
                    VStack(alignment: .leading, spacing: 9) {
                        bar(0.92)
                        bar(0.55)
                    }
                    .padding(.top, 10)
                    .frame(height: 8 + 34, alignment: .top)
                }
            }
        }
        .padding(.horizontal, Layout.margin)
        .padding(.bottom, Layout.dockInset)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                shimmer = true
            }
        }
    }

    private var placeholderGradient: LinearGradient {
        LinearGradient(
            colors: [N.fill, N.fill.opacity(shimmer ? 1 : 0.6), N.fill],
            startPoint: shimmer ? .topLeading : .bottomTrailing,
            endPoint: shimmer ? .bottomTrailing : .topLeading)
    }

    private func bar(_ fraction: CGFloat) -> some View {
        GeometryReader { geo in
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(N.red.opacity(shimmer ? 0.13 : 0.07))
                .frame(width: geo.size.width * fraction, height: 8)
        }
        .frame(height: 8)
    }
}

/// Numbered pager: 1 2 3 … with prev/next. Only pages known to exist
/// are shown; the current page is highlighted in signal red.
struct PageBar: View {
    var page: Int
    var maxPage: Int
    var onPage: (Int) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if maxPage <= 1 {
            EmptyView()
        } else {
            let pages = Array(Set([1,
                                   page > 2 ? page - 1 : page,
                                   page,
                                   page < maxPage ? page + 1 : page,
                                   maxPage])).sorted()
            HStack(spacing: 0) {
                button("‹", target: page - 1, enabled: page > 1,
                       spoken: "Previous page")
                ForEach(Array(pages.enumerated()), id: \.offset) { i, p in
                    if i > 0 && p > pages[i - 1] + 1 {
                        Text("…")
                            .foregroundColor(N.text)
                            .padding(.horizontal, 2)
                    }
                    button("\(p)", target: p, selected: p == page)
                }
                button("›", target: page + 1, enabled: page < maxPage,
                       spoken: "Next page")
            }
            .frame(maxWidth: .infinity)
            // Bottom padding is the full dock clearance so the pager
            // always sits above the floating dock and stays tappable.
            .padding(.horizontal, Layout.margin)
            .padding(.top, 18)
            .padding(.bottom, Layout.dockInset)
        }
    }

    private func button(_ label: String, target: Int,
                        selected: Bool = false, enabled: Bool = true,
                        spoken: String? = nil) -> some View {
        Button {
            if enabled { onPage(target) }
        } label: {
            Text(label)
                .font(N.scaled(15, weight: .semibold))
                .foregroundColor(selected ? .white : (enabled ? N.text : N.sub))
                .frame(width: 40, height: 40)
                .background(selected ? N.redDark : N.surface)
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(N.line, lineWidth: 0.5)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(spoken ?? "Page \(label)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Scroll tracking (dock minimize + nav-bar shrink)

private struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

extension View {
    /// Mark the scroll content whose top edge defines offset 0.
    func scrollOffsetMarker() -> some View {
        background {
            GeometryReader { geo in
                Color.clear.preference(
                    key: ScrollOffsetKey.self,
                    value: geo.frame(in: .named("noirScroll")).minY)
            }
        }
    }

    /// Apply to a ScrollView: reports offset (0 at top, positive when
    /// scrolled down) and drives dock minimization with the Dart rule —
    /// scrolling down past 60 shrinks, scrolling up or reaching the
    /// top restores (main.dart `_onScroll`).
    func noirScrollTracking(offset: Binding<CGFloat>,
                            minimized: Binding<Bool>) -> some View {
        modifier(NoirScrollTracking(offset: offset, minimized: minimized))
    }
}

private struct NoirScrollTracking: ViewModifier {
    @Binding var offset: CGFloat
    @Binding var minimized: Bool
    @State private var last: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .coordinateSpace(name: "noirScroll")
            .onPreferenceChange(ScrollOffsetKey.self) { minY in
                let current = -minY
                let delta = current - last
                last = current
                offset = current
                // UserScrollNotification direction: reverse = toward
                // the end (down), forward = toward the start (up).
                if delta > 0.5, current > 60, !minimized {
                    minimized = true
                } else if (delta < -0.5 || current <= 0), minimized {
                    minimized = false
                }
            }
    }
}
