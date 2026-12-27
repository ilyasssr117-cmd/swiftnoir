import SwiftUI
import Network

/// Lets an empty result tell "offline" apart from "no matches".
private final class Reachability: ObservableObject {
    @Published var online = true
    private let monitor = NWPathMonitor()
    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.online = path.status == .satisfied }
        }
        monitor.start(queue: DispatchQueue(label: "noir.reachability"))
    }
    deinit { monitor.cancel() }
}

// Search tab. Live results, recent searches, numbered pagination.

struct SearchView: View {
    @Binding var dockMinimized: Bool
    private static let minLength = 3

    @State private var text = ""
    @FocusState private var focused: Bool
    @State private var videos: [VideoItem] = []
    @State private var loading = false
    @State private var searched = false
    @State private var page = 1
    @State private var maxPage = 1
    @State private var query = ""
    @State private var pageCache: [Int: [VideoItem]] = [:]
    @State private var pageCacheDates: [Int: Date] = [:]
    @State private var donePages: Set<Int> = []
    @State private var stillSearching = false
    @State private var scrollOffset: CGFloat = 0
    @State private var loadTask: Task<Void, Never>?
    @State private var debounceTask: Task<Void, Never>?

    /// Keep page 1, the current page, and the most recent neighbouring page.
    /// SearchEngine retains the committed ordering, so evicted UI pages can be
    /// reconstructed without holding every 60-item array in RAM.
    private func rememberPage(_ items: [VideoItem], number: Int) {
        // Keep every visited page exactly as shown. Evicting pages forced
        // refetches whose content could differ (a page "disappearing" and
        // its cards resurfacing later). 20 pages x 60 lightweight items
        // is a bounded, small footprint.
        pageCache[number] = items
        pageCacheDates[number] = Date()
        while pageCache.count > 20 {
            guard let removable = pageCache.keys
                .filter({ $0 != 1 && $0 != number }).sorted().first
            else { break }
            pageCache.removeValue(forKey: removable)
            pageCacheDates.removeValue(forKey: removable)
            donePages.remove(removable)
        }
    }

    @StateObject private var network = Reachability()
    @ObservedObject private var store = Store.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.noirTabActive) private var tabActive

    var body: some View {
        ZStack(alignment: .top) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 0).id("searchTop")
                        field
                            .padding(.horizontal, Layout.margin)
                            .padding(.bottom, 14)
                        content(proxy: proxy)
                    }
                    .scrollOffsetMarker()
                }
                .noirScrollTracking(offset: $scrollOffset, minimized: $dockMinimized)
                .scrollDismissesKeyboard(.immediately)
                .onReceive(NotificationCenter.default.publisher(for: .noirScrollToTop)) { note in
                    guard note.object as? Int == NoirTab.search.rawValue else { return }
                    withAnimation(nil) { proxy.scrollTo("searchTop", anchor: .top) }
                }
            }
        }
        .background(N.bg.ignoresSafeArea())
        // Remember a query once its results were actually used (a video
        // was opened or the tab left), not on every typing pause.
        .onDisappear {
            if !videos.isEmpty { store.addSearch(query) }
        }
        .onChange(of: tabActive) { active in
            if !active {
                loadTask?.cancel()
                loadTask = nil
                debounceTask?.cancel()
                debounceTask = nil
                loading = false
                stillSearching = false
            } else {
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                if trimmed.count >= Self.minLength && trimmed != query {
                    search(trimmed, page: 1)
                } else if searched && !query.isEmpty && !donePages.contains(page) {
                    search(query, page: page)
                }
            }
        }
    }

    @ViewBuilder
    private func content(proxy: ScrollViewProxy) -> some View {
        if !searched {
            recents
        } else if loading && videos.isEmpty {
            SkeletonGrid()
        } else if videos.isEmpty && stillSearching {
            Empty(icon: "magnifyingglass",
                  title: "Still searching",
                  hint: "Results can still arrive.")
                .frame(minHeight: 320)
        } else if videos.isEmpty {
            Empty(icon: network.online ? "magnifyingglass" : "wifi.slash",
                  title: network.online ? "No Results" : "You're Offline",
                  hint: network.online
                      ? "Try another spelling, or search again."
                      : "Reconnect, then try again.",
                  action: "Try Again") {
                retry()
            }
            .frame(minHeight: 320)
        } else {
            VideoGrid(videos: videos, top: 8,
                      bottom: maxPage > 1 || stillSearching ? 4 : nil)
            if stillSearching {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(N.sub)
                    Text("Still searching")
                        .font(N.caption)
                        .foregroundColor(N.sub)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Layout.margin)
                .padding(.top, 4)
                .padding(.bottom, 8)
                .accessibilityElement(children: .combine)
            }
            PageBar(page: page, maxPage: maxPage) { target in
                goPage(target, proxy: proxy)
            }
        }
    }

    // MARK: - Field (search_page.dart `_field`)

    private var field: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 18))
                    .foregroundColor(N.faint)
                    .padding(.horizontal, 11)
                TextField("Search", text: $text)
                    .font(N.scaled(16))
                    .foregroundColor(N.text)
                    .tint(N.red)
                    .submitLabel(.search)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .focused($focused)
                    .onSubmit { submitSearch() }
                    .onChange(of: text) { onChanged($0) }
                if text.isEmpty {
                    Spacer().frame(width: 11)
                } else {
                    Pressable(haptic: .selection, semanticLabel: "Clear text",
                              onTap: clearField) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(N.faint)
                            .padding(.horizontal, 11)
                            .frame(height: 44)
                            .contentShape(Rectangle())
                    }
                    .transition(.opacity)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
            .background(N.fill)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .animation(Motion.normalAnim, value: focused)
            .animation(Motion.quickAnim, value: text.isEmpty)

            if focused || !text.isEmpty {
                NoirButton(label: "Cancel", style: .tertiary, onPressed: cancel)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(Motion.normalAnim, value: focused || !text.isEmpty)
    }

    // MARK: - Recents / suggestions

    @ViewBuilder
    private var recents: some View {
        let typed = text.trimmingCharacters(in: .whitespaces).lowercased()
        let items = typed.isEmpty
            ? store.searches
            : Array(store.searches.filter {
                $0.lowercased().hasPrefix(typed) && $0.lowercased() != typed
            }.prefix(5))
        if typed.isEmpty && items.isEmpty {
            Empty(icon: "magnifyingglass",
                  title: "Search NOIR",
                  hint: "Results appear as you type.")
                .frame(minHeight: 320)
        } else {
            VStack(spacing: 0) {
                if typed.isEmpty {
                    HStack {
                        Text("Recent")
                            .font(N.head)
                            .lineSpacing(N.headLineSpacing)
                            .tracking(-0.3)
                            .foregroundColor(N.text)
                        Spacer()
                        NoirButton(label: "Clear", style: .tertiary,
                                   onPressed: store.clearSearches)
                    }
                    .padding(.leading, Layout.margin)
                    .padding(.trailing, Layout.margin - 12)
                    .padding(.top, 8)
                }
                ForEach(items, id: \.self) { term in
                    row(term)
                }
                if !typed.isEmpty && typed.count < Self.minLength {
                    HStack {
                        Text("Type at least three letters to search.")
                            .font(N.caption)
                            .lineSpacing(N.captionLineSpacing)
                            .foregroundColor(N.sub)
                        Spacer()
                    }
                    .padding(.horizontal, Layout.margin)
                    .padding(.top, 16)
                }
            }
            .padding(.bottom, Layout.dockInset)
        }
    }

    private func row(_ term: String) -> some View {
        HStack(spacing: 0) {
            Pressable(pressedScale: 0.98, haptic: .selection,
                      semanticLabel: term, onTap: { use(term) }) {
                HStack(spacing: 12) {
                    Image(systemName: "clock")
                        .font(.system(size: 18))
                        .foregroundColor(N.faint)
                    Text(term)
                        .font(N.label)
                        .lineSpacing(N.labelLineSpacing)
                        .foregroundColor(N.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            Pressable(pressedScale: 0.85,
                      semanticLabel: "Remove \(term)",
                      onTap: { store.removeSearch(term) }) {
                Image(systemName: "xmark")
                    .font(.system(size: 16))
                    .foregroundColor(N.faint)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .padding(.leading, Layout.margin)
        .padding(.trailing, Layout.margin - 10)
    }

    // MARK: - Search logic (search_page.dart)

    private func submitSearch() {
        debounceTask?.cancel()
        debounceTask = nil
        let typed = text.trimmingCharacters(in: .whitespaces)
        if typed.count >= Self.minLength { store.addSearch(typed) }
        search(text)
    }

    private func retry() {
        let q = query, p = page
        Task { @MainActor in
            await SearchEngine.shared.clearCache()
            guard query == q else { return }
            pageCache = [:]
            pageCacheDates = [:]
            donePages = []
            search(q, page: p)
        }
    }

    private func search(_ raw: String, page targetPage: Int = 1) {
        let q = raw.trimmingCharacters(in: .whitespaces)
        if q.count < Self.minLength { return }
        debounceTask?.cancel()
        debounceTask = nil
        // Ignore a second submit for the same page while its request is active.
        if q == query && targetPage == page && loading { return }
        AppDiagnostics.shared.record("Search started", details: [
            "page": "\(targetPage)"
        ])
        if q != query {
            pageCache = [:]
            pageCacheDates = [:]
            donePages = []
            maxPage = 1
        }
        if let cachedAt = pageCacheDates[targetPage],
           !SearchEngine.isFresh(cachedAt) {
            pageCache.removeValue(forKey: targetPage)
            pageCacheDates.removeValue(forKey: targetPage)
            donePages.remove(targetPage)
        }
        query = q
        loadTask?.cancel()
        loading = true
        stillSearching = true
        searched = true
        page = targetPage
        videos = pageCache[targetPage] ?? []
        let stream = SearchEngine.shared.stream(
            query: q, page: targetPage,
            onSignal: { signal in
                Task { @MainActor in
                    // Ignore signals from a superseded search/page: they
                    // must not shrink maxPage or flip stillSearching for
                    // the query now on screen.
                    guard query == q, page == targetPage else { return }
                    stillSearching = signal.stillSearching
                    if signal.hasAnotherPage {
                        maxPage = max(maxPage, targetPage + 1)
                    } else if pageCache[targetPage + 1] == nil,
                              maxPage == targetPage + 1 {
                        maxPage = targetPage
                    }
                }
            })
        loadTask = Task { @MainActor in
            var finalResultCount = 0
            for await list in stream {
                if Task.isCancelled {
                    AppDiagnostics.shared.record("Search cancelled", details: [
                        "page": "\(targetPage)"
                    ])
                    return
                }
                finalResultCount = list.count
                if list != videos {
                    withAnimation(.easeOut(duration: 0.18)) {
                        videos = list
                    }
                }
                loading = false
                rememberPage(list, number: targetPage)
            }
            if !Task.isCancelled {
                donePages.insert(targetPage)
                loading = false
                stillSearching = false
                AppDiagnostics.shared.record("Search completed", details: [
                    "page": "\(targetPage)",
                    "results": "\(finalResultCount)"
                ])
            }
        }
    }

    private func goPage(_ target: Int, proxy: ScrollViewProxy) {
        if target == page || target < 1 || query.isEmpty { return }
        search(query, page: target)
        // Dart restores the exact per-page scroll offset; iOS 16
        // SwiftUI cannot set one, so return to the top.
        withAnimation(nil) { proxy.scrollTo("searchTop", anchor: .top) }
    }

    private func onChanged(_ v: String) {
        debounceTask?.cancel()
        let trimmed = v.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            loadTask?.cancel()
            SearchEngine.shared.cancel(channel: "search")
            query = ""
            searched = false
            loading = false
            stillSearching = false
            videos = []
            return
        }
        // Programmatic recent-search selection sets query before SwiftUI
        // delivers this binding change; do not schedule a duplicate search.
        if trimmed == query { return }
        if trimmed.count >= Self.minLength {
            // Old results belong to the old query: clear them NOW, not
            // after the debounce, so a stale card can never be tapped
            // under the new query text.
            if searched && trimmed != query {
                loadTask?.cancel()
                loading = true
                videos = []
            }
            debounceTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                if !Task.isCancelled { search(v) }
            }
        } else if searched {
            // Back under the minimum: old results must not linger.
            loadTask?.cancel()
            SearchEngine.shared.cancel(channel: "search")
            query = ""
            searched = false
            loading = false
            stillSearching = false
            videos = []
        }
    }

    private func clearField() {
        debounceTask?.cancel()
        loadTask?.cancel()
        SearchEngine.shared.cancel(channel: "search")
        query = ""
        pageCache = [:]
        pageCacheDates = [:]
        donePages = []
        text = ""
        searched = false
        loading = false
        stillSearching = false
        videos = []
    }

    private func cancel() {
        clearField()
        focused = false
    }

    private func use(_ term: String) {
        debounceTask?.cancel()
        debounceTask = nil
        text = term
        focused = false
        store.addSearch(term)
        search(term)
    }
}
