import SwiftUI

// Settings tab.

struct SettingsView: View {
    @Binding var dockMinimized: Bool
    @State private var scrollOffset: CGFloat = 0
    @State private var cacheSize: Int?
    @State private var confirm: ConfirmKind?
    @State private var showDiagnostics = false
    @State private var showScrollAccounts = false
    @ObservedObject private var scrollModel = ScrollFeedModel.shared

    @ObservedObject private var store = Store.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.noirTabActive) private var tabActive

    private enum ConfirmKind { case cache, searches, history, favorites }

    var body: some View {
        ZStack(alignment: .top) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 0).id("settingsTop")
                    group("Appearance") {
                        menuRow(icon: "circle.lefthalf.filled",
                                title: "Appearance",
                                subtitle: "System, Dark or Light",
                                options: [("system", "System"), ("dark", "Dark"),
                                          ("light", "Light")],
                                selection: Binding(get: { store.themeMode },
                                                   set: { store.setThemeMode($0) }))
                    }
                    group("Playback") {
                        // One control for the two overlapping autoplay
                        // toggles: they were never independent choices.
                        menuRow(icon: "play.fill", title: "Autoplay",
                                subtitle: "When a video opens",
                                options: [("off", "Off"), ("on", "On open"),
                                          ("next", "Open + next")],
                                selection: Binding(
                                    get: { !store.autoplay ? "off"
                                        : (store.autoplayNext ? "next" : "on") },
                                    set: { v in
                                        store.setAutoplay(v != "off")
                                        store.setAutoplayNext(v == "next")
                                    }))
                        divider
                        menuRow(icon: "slider.horizontal.3", title: "Quality",
                                subtitle: "Preferred stream quality",
                                options: [("auto", "Auto"), ("high", "High"),
                                          ("low", "Low")],
                                selection: Binding(get: { store.quality },
                                                   set: { store.setQuality($0) }))
                        divider
                        menuRow(icon: "speedometer", title: "Speed",
                                subtitle: "Default playback speed",
                                options: [(0.5, "0.5x"), (0.75, "0.75x"), (1.0, "1x"),
                                          (1.25, "1.25x"), (1.5, "1.5x"), (2.0, "2x")],
                                selection: Binding(get: { store.speed },
                                                   set: { store.setSpeed($0) }))
                        divider
                        Toggle(isOn: Binding(
                            get: { store.haptics },
                            set: { v in
                                store.setHaptics(v)
                                if v { Haptics.play(.medium) }
                            })) {
                            HStack(spacing: 12) {
                                tile("waveform", destructive: false)
                                titles("Haptics", "Vibrate on taps")
                            }
                        }
                        .tint(N.red)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .frame(minHeight: 52)
                    }
                    group("Storage & Data") {
                        row(icon: "trash",
                            title: "Clear Cache",
                            subtitle: "Images and saved lists",
                            destructive: true,
                            onTap: { confirm = .cache }) {
                            Text(cacheSize.map(formatCacheSize) ?? "")
                                .font(N.scaled(15))
                                .foregroundColor(N.sub)
                        }
                        divider
                        row(icon: "magnifyingglass",
                            title: "Clear Search History",
                            subtitle: "Recent searches on this device",
                            value: "\(store.searches.count)",
                            destructive: true) {
                            confirm = .searches
                        }
                        divider
                        row(icon: "clock",
                            title: "Clear Watch History",
                            subtitle: "Videos you opened",
                            value: "\(store.history.count)",
                            destructive: true) {
                            confirm = .history
                        }
                        divider
                        row(icon: "heart",
                            title: "Clear Favorites",
                            subtitle: "Saved favorite videos",
                            value: "\(store.favorites.count)",
                            destructive: true) {
                            confirm = .favorites
                        }
                    }
                    group("Scroll") {
                        row(icon: "person.badge.plus",
                            title: "Add X username",
                            subtitle: scrollModel.accounts.isEmpty
                                ? "No accounts yet"
                                : scrollModel.accounts.map { "@\($0)" }
                                    .joined(separator: ", "),
                            onTap: { showScrollAccounts = true }) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(N.faint)
                        }
                    }
                    group("Diagnostics") {
                        row(icon: "waveform.path.ecg",
                            title: "Diagnostics",
                            subtitle: "Unexpected exits and performance",
                            onTap: { showDiagnostics = true }) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(N.faint)
                        }
                    }
                    Spacer().frame(height: 4)
                    Wordmark(mark: 28)
                    Spacer().frame(height: 6)
                    Text("Version 1.0.0")
                        .font(N.caption)
                        .lineSpacing(N.captionLineSpacing)
                        .foregroundColor(N.sub)
                    Spacer().frame(height: 40)
                }
                .padding(.horizontal, Layout.margin)
                .padding(.bottom, Layout.dockInset)
                .scrollOffsetMarker()
            }
            .noirScrollTracking(offset: $scrollOffset, minimized: $dockMinimized)
            .onReceive(NotificationCenter.default.publisher(for: .noirScrollToTop)) { note in
                guard note.object as? Int == NoirTab.settings.rawValue else { return }
                withAnimation(nil) { proxy.scrollTo("settingsTop", anchor: .top) }
            }
            }
        }
        .background(N.groupBg.ignoresSafeArea())
        .sheet(isPresented: $showScrollAccounts) {
            ScrollAccountsSheet(model: scrollModel)
        }
        .task {
            guard tabActive else { return }
            cacheSize = await cacheSizeBytes()
        }
        .onChange(of: tabActive) { active in
            if active && cacheSize == nil {
                Task { cacheSize = await cacheSizeBytes() }
            }
        }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView()
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
            titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                switch confirm {
                case .cache: clearCache()
                case .searches: store.clearSearches()
                case .history: store.clearHistory()
                case .favorites: store.clearFavorites()
                case nil: break
                }
                confirm = nil
            }
            Button("Cancel", role: .cancel) { confirm = nil }
        }
    }

    private var confirmTitle: String {
        switch confirm {
        case .cache: return "Clear cached images and lists?"
        case .searches: return "Clear search history?"
        case .history: return "Clear watch history and resume positions?"
        case .favorites: return "Clear favorites?"
        case nil: return ""
        }
    }

    private func clearCache() {
        Task {
            await SearchEngine.shared.clearCache()
            await clearAllCaches()
            cacheSize = await cacheSizeBytes()
            toast("Cache cleared", aboveDock: true)
        }
    }

    // MARK: - Group / row (settings.dart `_Group` / `_Row`)

    private var divider: some View {
        Rectangle()
            .fill(N.line)
            .frame(height: 0.5)
            .padding(.leading, 58)
    }

    private func group<Content: View>(_ title: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(N.scaled(13, weight: .regular))
                .foregroundColor(N.sub)
                .padding(.leading, 6)
                .padding(.bottom, 7)
            VStack(spacing: 0) { content() }
                .background(N.surface)
                .overlay {
                    RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
                        .strokeBorder(N.line, lineWidth: 0.5)
                }
                .clipShape(RoundedRectangle(cornerRadius: Radii.card,
                                            style: .continuous))
        }
        .padding(.bottom, 18)
    }

    private func row(icon: String, title: String, subtitle: String? = nil,
                     value: String? = nil, destructive: Bool = false,
                     onTap: @escaping () -> Void) -> some View {
        row(icon: icon, title: title, subtitle: subtitle, value: value,
            destructive: destructive, onTap: onTap) {
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(N.faint)
        }
    }

    /// Tinted glyph tile, title (+ subtitle), value, accessory.
    /// Red is reserved for destructive rows; everything else is
    /// black/white/grey. (In Dart the destructive flag only documents
    /// intent — tile/glyph stay red either way.)
    private func row<Trailing: View>(
        icon: String, title: String, subtitle: String? = nil,
        value: String? = nil, destructive: Bool = false,
        onTap: @escaping () -> Void,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        Pressable(pressedScale: 1, haptic: .selection,
                  semanticLabel: [title, value, subtitle]
                      .compactMap { $0 }.joined(separator: ", "),
                  onTap: onTap) {
            HStack(spacing: 12) {
                tile(icon, destructive: destructive)
                titles(title, subtitle)
                Spacer(minLength: 0)
                if let value {
                    Text(value)
                        .font(N.scaled(15))
                        .foregroundColor(N.sub)
                    Spacer().frame(width: 6)
                }
                trailing()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
    }

    private func tile(_ icon: String, destructive: Bool) -> some View {
        Image(systemName: icon)
            .font(.system(size: 15, weight: .medium))
            .foregroundColor(destructive ? N.red : .white)
            .frame(width: 29, height: 29)
            .background(destructive ? N.red.opacity(0.14) : Color(.systemGray))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
    }

    private func titles(_ title: String, _ subtitle: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(N.label)
                .lineSpacing(N.labelLineSpacing)
                .foregroundColor(N.text)
            if let subtitle {
                Text(subtitle)
                    .font(N.caption)
                    .lineSpacing(N.captionLineSpacing)
                    .foregroundColor(N.sub)
                    .lineLimit(2)
            }
        }
    }

    /// Row that opens a native pull-down menu with a system checkmark.
    private func menuRow<T: Hashable>(
        icon: String, title: String, subtitle: String,
        options: [(T, String)], selection: Binding<T>
    ) -> some View {
        let current = options.first { $0.0 == selection.wrappedValue }?.1 ?? ""
        return Menu {
            Picker(title, selection: selection) {
                ForEach(options.indices, id: \.self) { i in
                    Text(options[i].1).tag(options[i].0)
                }
            }
        } label: {
            HStack(spacing: 12) {
                tile(icon, destructive: false)
                titles(title, subtitle)
                Spacer(minLength: 0)
                Text(current)
                    .font(N.scaled(15))
                    .foregroundColor(N.sub)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(N.faint)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityValue(current)
    }
}
