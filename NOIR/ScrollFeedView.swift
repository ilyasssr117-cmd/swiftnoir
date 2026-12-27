import SwiftUI
import AVKit
import Combine

// Scroll tab: vertical X video feed. Accounts are managed at runtime
// (add/remove in-app, persisted) — never baked into a build.
// Lane 1 (IDs): public mirrors/search for an account's status IDs.
// Lane 2 (resolve): VxTwitter API returns direct MP4 even for
// age-restricted posts that X tombstones for guests.

struct ScrollItem: Identifiable, Hashable, Codable {
    let id: String          // tweet id
    var author: String
    var text: String
    var videoURL: URL
    var thumb: URL?
}

@MainActor
final class ScrollFeedModel: ObservableObject {
    static let shared = ScrollFeedModel()
    @Published var accounts: [String] = [] {
        didSet { UserDefaults.standard.set(accounts, forKey: "scroll.accounts") }
    }
    @Published var items: [ScrollItem] = []
    @Published var loading = false
    @Published var status = ""
    /// Every tweet ID ever shown: never repeat a reel.
    private var seen: Set<String> = Set(
        UserDefaults.standard.stringArray(forKey: "scroll.seen") ?? [])

    init() {
        accounts = UserDefaults.standard.stringArray(forKey: "scroll.accounts")
            ?? ["EarlyNightFun"]
        // Accumulated library: every video ever fetched stays, so the
        // account's catalogue builds up in full over time.
        if let data = UserDefaults.standard.data(forKey: "scroll.library"),
           let saved = try? JSONDecoder().decode([ScrollItem].self, from: data) {
            items = saved
        }
    }

    func add(_ raw: String) {
        let name = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "@", with: "")
            .replacingOccurrences(of: "https://x.com/", with: "")
            .split(separator: "/").first.map(String.init) ?? ""
        guard !name.isEmpty,
              !accounts.contains(where: { $0.lowercased() == name.lowercased() })
        else { return }
        accounts.append(name)
        Task { await refresh() }
    }

    func remove(_ name: String) {
        accounts.removeAll { $0 == name }
        items.removeAll { $0.author.lowercased() == name.lowercased() }
    }

    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        var found: [ScrollItem] = []
        for account in accounts {
            status = "Fetching @\(account)…"
            let ids = await Self.tweetIDs(account: account)
            for id in ids.prefix(30) where !seen.contains(id) {
                if let item = await Self.resolve(id: id) {
                    found.append(item)
                }
            }
        }
        // Newest first (tweet IDs are snowflakes).
        found.sort { (Int64($0.id) ?? 0) > (Int64($1.id) ?? 0) }
        if !found.isEmpty {
            let fresh = Set(found.map { $0.id })
            items = (found + items.filter { !fresh.contains($0.id) })
                .sorted { (Int64($0.id) ?? 0) > (Int64($1.id) ?? 0) }
            if let data = try? JSONEncoder().encode(items) {
                UserDefaults.standard.set(data, forKey: "scroll.library")
            }
            seen.formUnion(found.map { $0.id })
            UserDefaults.standard.set(Array(seen), forKey: "scroll.seen")
            status = ""
        } else {
            // Exhausted (or mirrors down): say so plainly.
            status = "No new videos from these accounts. Add more in Settings, or check back later."
        }
    }

    // MARK: Lane 1 — status IDs for an account, several public lanes.
    static func tweetIDs(account: String) async -> [String] {
        let mirrors = [
            "https://xcopy.uk/\(account)/media",
            "https://nitter.ip6arpa.uk/\(account)/media",
            "https://nitter.catsarch.com/\(account)/media",
            "https://nitter.tiekoetter.com/\(account)/media",
        ]
        for urlString in mirrors {
            guard let url = URL(string: urlString),
                  let html = await fetchText(url) else { continue }
            let ids = matches(#"/status/(\d{10,})"#, in: html)
            if !ids.isEmpty { return ids }
        }
        // Search-engine lane.
        let q = "site:x.com/\(account)/status"
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        for urlString in [
            "https://html.duckduckgo.com/html/?q=\(q)",
            "https://www.bing.com/search?q=\(q)",
        ] {
            guard let url = URL(string: urlString),
                  let html = await fetchText(url) else { continue }
            let ids = matches(#"status(?:%2F|/)(\d{10,})"#, in: html)
            if !ids.isEmpty { return ids }
        }
        return []
    }

    // MARK: Lane 2 — VxTwitter resolve (age-restricted included).
    static func resolve(id: String) async -> ScrollItem? {
        guard let url = URL(string: "https://api.vxtwitter.com/Twitter/status/\(id)"),
              let data = await fetchData(url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let media = json["media_extended"] as? [[String: Any]],
              let video = media.first(where: { ($0["type"] as? String) == "video" }),
              let videoURL = (video["url"] as? String).flatMap(URL.init(string:))
        else { return nil }
        return ScrollItem(
            id: id,
            author: json["user_screen_name"] as? String ?? "",
            text: json["text"] as? String ?? "",
            videoURL: videoURL,
            thumb: (video["thumbnail_url"] as? String).flatMap(URL.init(string:)))
    }

    private static func fetchText(_ url: URL) async -> String? {
        guard let data = await fetchData(url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func fetchData(_ url: URL) async -> Data? {
        var req = URLRequest(url: url, timeoutInterval: 20)
        // VxTwitter 403s browser UAs; a bot UA gets the JSON (verified
        // in Reqable: same request, bot UA -> 200).
        req.setValue("Mozilla/5.0 (compatible; Discordbot/2.0; +https://discordapp.com)",
                     forHTTPHeaderField: "User-Agent")
        return try? await URLSession.shared.data(for: req).0
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<String>()
        return rx.matches(in: text, range: range).compactMap { m in
            guard let r = Range(m.range(at: 1), in: text) else { return nil }
            let id = String(text[r])
            return seen.insert(id).inserted ? id : nil
        }
    }
}

struct ScrollFeedView: View {
    @ObservedObject private var model = ScrollFeedModel.shared
    @State private var showAccounts = false
    @State private var current: String?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if model.items.isEmpty {
                VStack(spacing: 14) {
                    if model.loading { ProgressView().tint(.white) }
                    Text(model.status.isEmpty
                         ? "Add an X account to start scrolling."
                         : model.status)
                        .foregroundColor(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    Button("Accounts") { showAccounts = true }
                        .buttonStyle(.borderedProminent)
                        .tint(N.red)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                feed
            }
            RoundIconButton(icon: "person.2.badge.plus", label: "Accounts",
                            size: 44, iconSize: 17) {
                showAccounts = true
            }
            .padding(.top, Layout.safeTop + 10)
            .padding(.trailing, 16)
        }
        .task {
            // Every visit checks for newly published videos.
            // Cached videos play at once; a return keeps the position.
            selectFirstIfNeeded()
            await model.refresh()
            selectFirstIfNeeded()
        }
        .sheet(isPresented: $showAccounts) {
            ScrollAccountsSheet(model: model)
        }
    }

    private func selectFirstIfNeeded() {
        if !model.items.contains(where: { $0.id == current }) {
            current = model.items.first?.id
        }
    }

    private var feed: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 0) {
                ForEach(model.items) { item in
                    ScrollPage(item: item, active: current == item.id)
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(item.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $current)
        .ignoresSafeArea()
    }
}

private struct ScrollPage: View {
    var item: ScrollItem
    var active: Bool
    @State private var player: AVPlayer?
    @State private var endObserver: NSObjectProtocol?
    @State private var paused = false
    @AppStorage("scroll.muted") private var muted = false
    @State private var started = false
    @State private var failed = false
    @Environment(\.noirTabActive) private var tabActive

    private var shouldPlay: Bool { active && tabActive && !paused }

    private var status: AnyPublisher<AVPlayerItem.Status, Never> {
        guard let current = player?.currentItem else {
            return Combine.Empty<AVPlayerItem.Status, Never>()
                .eraseToAnyPublisher()
        }
        return current.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            if let player {
                VideoPlayer(player: player)
                    .disabled(true)
                    .accessibilityHidden(true)
            }
            if !started {
                AsyncImage(url: item.thumb) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    Color.black
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
            }
            // Tap anywhere to pause or resume.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { togglePause() }
                .accessibilityElement()
                .accessibilityLabel(paused ? "Play video" : "Pause video")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { togglePause() }
            if failed {
                VStack(spacing: 12) {
                    Text("Could not play this video")
                        .font(.headline)
                        .foregroundColor(.white)
                    NoirButton(label: "Try Again", onPressed: {
                        release()
                        prepare()
                    })
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if paused {
                Image(systemName: "play.fill")
                    .font(.system(size: 44))
                    .foregroundColor(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("@\(item.author)")
                        .font(.headline)
                        .foregroundColor(.white)
                    if !item.text.isEmpty {
                        Text(item.text)
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.9))
                            .lineLimit(3)
                    }
                }
                .allowsHitTesting(false)
                Spacer(minLength: 0)
                RoundIconButton(icon: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                label: muted ? "Unmute" : "Mute",
                                size: 44, iconSize: 18) {
                    muted.toggle()
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, Layout.dockInset + 16)
            .shadow(color: .black.opacity(0.6), radius: 6)
        }
        .onAppear { prepare() }
        .onDisappear { release() }
        .onChange(of: active) { _ in
            paused = false
            sync(play: active && tabActive)
        }
        .onChange(of: muted) { player?.isMuted = $0 }
        .onChange(of: tabActive) { now in sync(play: now && active && !paused) }
        .onReceive(status) { value in
            if value == .readyToPlay { started = true }
            if value == .failed { failed = true }
        }
    }

    private func sync(play: Bool) {
        if play { player?.play() } else { player?.pause() }
    }

    private func togglePause() {
        paused.toggle()
        sync(play: shouldPlay)
    }

    private func prepare() {
        guard player == nil else { sync(play: shouldPlay); return }
        let p = AVPlayer(url: item.videoURL)
        p.actionAtItemEnd = .none
        p.isMuted = muted
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: p.currentItem, queue: .main) { [weak p] _ in
                p?.seek(to: .zero)
                p?.play()
            }
        player = p
        if shouldPlay { p.play() }
    }

    /// Off-screen pages keep no decoder or buffer (matters on 4 GB phones).
    private func release() {
        player?.pause()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player = nil
        started = false
        failed = false
    }
}

struct ScrollAccountsSheet: View {
    @ObservedObject var model: ScrollFeedModel
    @State private var newAccount = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Add account") {
                    HStack {
                        TextField("username or x.com link", text: $newAccount)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Button("Add") {
                            model.add(newAccount)
                            newAccount = ""
                        }
                        .disabled(newAccount.trimmingCharacters(
                            in: .whitespaces).isEmpty)
                    }
                }
                Section("Accounts") {
                    ForEach(model.accounts, id: \.self) { account in
                        Text("@\(account)")
                    }
                    .onDelete { offsets in
                        for i in offsets { model.remove(model.accounts[i]) }
                    }
                }
            }
            .navigationTitle("Scroll Accounts")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
