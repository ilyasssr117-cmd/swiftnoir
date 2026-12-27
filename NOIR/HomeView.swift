import SwiftUI

// Home tab — port of home.dart. Category chips, Continue Watching,
// "Latest <Category>" grid, numbered pagination with visited pages
// cached exactly as left (no refetch, no reorder).

struct HomeView: View {
    @Binding var dockMinimized: Bool

    @State private var category = kCategories[0]
    @State private var videos: [VideoItem] = []
    @State private var loading = true
    @State private var page = 1
    @State private var maxPage = 1
    @State private var pageCache: [Int: [VideoItem]] = [:]
    @State private var donePages: Set<Int> = []
    @State private var scrollOffset: CGFloat = 0
    @State private var loadTask: Task<Void, Never>?

    /// Bound retained Home pages on low-memory phones; the source pager can
    /// reconstruct an evicted page while preserving its committed prefix.
    private func rememberPage(_ items: [VideoItem], number: Int) {
        pageCache[number] = items
        while pageCache.count > 3 {
            let removable = pageCache.keys.filter { $0 != 1 && $0 != number }
                .sorted().first ?? pageCache.keys.filter { $0 != number }.sorted().first
            guard let removable else { break }
            pageCache.removeValue(forKey: removable)
            donePages.remove(removable)
        }
    }

    @ObservedObject private var store = Store.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.noirTabActive) private var tabActive

    var body: some View {
        ZStack(alignment: .top) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 0).id("homeTop")
                        chipsRow
                        continueWatching
                        if videos.isEmpty {
                            SectionTitle(text: "Latest \(category)",
                                         top: 16, bottom: 10)
                        }
                        if loading && videos.isEmpty {
                            SkeletonGrid()
                        } else if videos.isEmpty {
                            Empty(icon: "exclamationmark.triangle",
                                  title: "No Videos",
                                  hint: "Check your connection, then try again.",
                                  action: "Try Again") {
                                load(category)
                            }
                            .frame(minHeight: 320)
                        } else {
                            SectionTitle(text: "Latest \(category)",
                                         top: 16, bottom: 10)
                            VideoGrid(videos: videos, related: videos,
                                      bottom: maxPage > 1 ? 4 : nil)
                            PageBar(page: page, maxPage: maxPage) { target in
                                goPage(target, proxy: proxy)
                            }
                        }
                    }
                    .padding(.top, navBarRestingHeight)
                    .scrollOffsetMarker()
                }
                .noirScrollTracking(offset: $scrollOffset,
                                    minimized: $dockMinimized)
                .onReceive(NotificationCenter.default.publisher(for: .noirScrollToTop)) { note in
                    guard note.object as? Int == NoirTab.home.rawValue else { return }
                    withAnimation(nil) { proxy.scrollTo("homeTop", anchor: .top) }
                }
                .refreshable {
                    await SearchEngine.shared.clearCache()
                    pageCache = [:]
                    donePages = []
                    load(category)
                }
            }
            NavBar(title: "Home", shrink: scrollOffset / 10)
        }
        .background(N.bg.ignoresSafeArea())
        .ignoresSafeArea(edges: .top)
        .toolbar(.hidden, for: .navigationBar)
        .task {
            guard tabActive else { return }
            if !donePages.contains(page) { load(category, page: page) }
        }
        .onChange(of: tabActive) { active in
            if active {
                if !donePages.contains(page) { load(category, page: page) }
            } else {
                loadTask?.cancel()
                loadTask = nil
            }
        }
    }

    private var chipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(kCategories, id: \.self) { c in
                    NoirChip(label: c, selected: c == category) {
                        load(c)
                    }
                }
            }
            .padding(.horizontal, Layout.margin)
            .padding(.vertical, 4)
        }
        // Edge fades: a cut-off chip must read as "more this way",
        // not as a clipped label.
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.04),
                    .init(color: .black, location: 0.92),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .leading, endPoint: .trailing)
        }
        // 52 container minus 4 vertical padding each side = 44 touch target.
        .frame(height: 52)
    }

    @ViewBuilder
    private var continueWatching: some View {
        let history = store.history.filter {
            !$0.thumb.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if !history.isEmpty {
            let w: CGFloat = Layout.shortestSide < 600 ? 220 : 260
            VStack(alignment: .leading, spacing: 0) {
                SectionTitle(text: "Continue Watching", top: 12, bottom: 10)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Array(history.prefix(10)), id: \.key) { video in
                            VideoCard(video: video, related: history,
                                      targetMaxPixel: Int(w * UIScreen.main.scale))
                                .frame(width: w)
                        }
                    }
                    .padding(.horizontal, Layout.margin)
                }
                .task {
                    guard tabActive else { return }
                    let upcoming = Array(history.prefix(8))
                    await ImageCache.shared.prefetch(
                        upcoming,
                        targetMaxPixel: Int(w * UIScreen.main.scale)
                    )
                }
            }
        }
    }

    // MARK: - Loading (home.dart `_load`)

    private func load(_ cat: String, page targetPage: Int = 1) {
        loadTask?.cancel()
        if cat != category {
            pageCache = [:]
            donePages = []
            maxPage = 1
        }
        // Visited page: return exactly as left, no refetch, no reorder.
        if let hit = pageCache[targetPage], donePages.contains(targetPage) {
            category = cat
            page = targetPage
            loading = false
            videos = hit
            return
        }
        category = cat
        page = targetPage
        loading = true
        videos = pageCache[targetPage] ?? []
        let stream = SearchEngine.shared.stream(
            query: cat.lowercased(), channel: "home", page: targetPage,
            onSignal: { signal in
                Task { @MainActor in
                    guard category == cat, page == targetPage else { return }
                    if signal.hasAnotherPage {
                        maxPage = max(maxPage, targetPage + 1)
                    } else if pageCache[targetPage + 1] == nil,
                              maxPage == targetPage + 1 {
                        maxPage = targetPage
                    }
                }
            })
        loadTask = Task { @MainActor in
            for await list in stream {
                if Task.isCancelled { return }
                videos = list
                loading = false
                rememberPage(list, number: targetPage)
            }
            if !Task.isCancelled {
                donePages.insert(targetPage)
                loading = false
            }
        }
    }

    private func goPage(_ target: Int, proxy: ScrollViewProxy) {
        if target == page || target < 1 { return }
        load(category, page: target)
        // Dart restores the exact per-page scroll offset; SwiftUI on
        // iOS 16 cannot set a scroll offset, so return to the top.
        withAnimation(nil) { proxy.scrollTo("homeTop", anchor: .top) }
    }
}
