import SwiftUI
import UIKit

// App entry, age gate and shell — port of main.dart.

/// Orientation lock — port of player.dart `browseOrientation` /
/// `playerOrientation`. Browsing is portrait-only; the fullscreen
/// player allows landscape (portrait for tall video) and restores
/// portrait on exit. Info.plist keeps the landscape entries (the
/// player needs them); the app-level mask below is what actually
/// restricts browsing, starting at portrait.
///
/// Call sites (PlayerView): on fullscreen appear
/// `OrientationLock.player(portrait: aspectRatio > 0 && aspectRatio < 1)`,
/// on disappear `OrientationLock.browse()`.
enum OrientationLock {
    @MainActor
    static func set(_ mask: UIInterfaceOrientationMask) {
        AppDelegate.orientationMask = mask
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            scene.keyWindow?.rootViewController?
                .setNeedsUpdateOfSupportedInterfaceOrientations()
            scene.requestGeometryUpdate(
                .iOS(interfaceOrientations: mask), errorHandler: nil)
        }
        if scenes.isEmpty {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    /// player.dart `browseOrientation`: portraitUp, edge-to-edge.
    @MainActor
    static func browse() { set(.portrait) }

    /// player.dart `playerOrientation`: landscape both ways, or
    /// portrait for tall video. Immersive chrome is the player's own
    /// `.statusBarHidden` / `.persistentSystemOverlays(.hidden)`.
    @MainActor
    static func player(portrait: Bool) {
        set(portrait ? .portrait : .landscape)
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Current allowed orientations. Defaults to portrait (browse);
    /// `OrientationLock` is the only writer. iPad follows the same
    /// rule as Dart (plist allows all, runtime restricts to portrait
    /// outside the player).
    static var orientationMask: UIInterfaceOrientationMask = .portrait

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        AppDiagnostics.shared.start()
        AppDiagnostics.shared.recordAppState("active")
        return true
    }

    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        SearchEngine.shared.handleMemoryWarning()
    }

    func applicationWillResignActive(_ application: UIApplication) {
        AppDiagnostics.shared.recordAppState("inactive")
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        AppDiagnostics.shared.recordAppState("active")
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        AppDiagnostics.shared.recordAppState("background")
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        AppDiagnostics.shared.recordAppState("foreground")
    }

    func applicationWillTerminate(_ application: UIApplication) {
        AppDiagnostics.shared.markTerminationCallback()
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }
}

/// Re-enables the edge swipe-back gesture. Every tab root and the
/// watch page hide the navigation bar (`.toolbar(.hidden, for:
/// .navigationBar)` in their own files), which makes UIKit disable
/// `interactivePopGestureRecognizer`; Dart's CupertinoPageRoute keeps
/// swipe-back with its custom bars. This only flips `isEnabled` back
/// on — the recognizer's delegate (SwiftUI/UIKit's own, which vetoes
/// the pop at the stack root) is left untouched, so NavigationStack
/// state stays in sync through the normal pop.
private struct SwipeBackEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> SwipeBackViewController {
        SwipeBackViewController()
    }
    func updateUIViewController(_ controller: SwipeBackViewController,
                                context: Context) {
        controller.enableSwipeBack()
    }
}

private final class SwipeBackViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
    }
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        enableSwipeBack()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        enableSwipeBack()
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        enableSwipeBack()
    }
    func enableSwipeBack() {
        // The representable sits inside the NavigationStack, so the
        // navigation controller is an ancestor. Enabling is deferred
        // a runloop turn so it lands after SwiftUI applies the hidden
        // toolbar for this appearance.
        DispatchQueue.main.async { [weak self] in
            var ancestor = self?.parent
            while let current = ancestor {
                if let nav = current as? UINavigationController {
                    nav.interactivePopGestureRecognizer?.isEnabled = true
                    return
                }
                ancestor = current.parent
            }
        }
    }
}

@main
struct NOIRApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var store = Store.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(colorScheme)
                .toastHost()
        }
    }

    private var colorScheme: ColorScheme? {
        switch store.themeMode {
        case "light": return .light
        case "system": return nil
        default: return .dark
        }
    }
}

/// Sets the global palette from the effective color scheme, exactly
/// once per change (main.dart builder), then shows age gate or shell.
/// No animated theme cross-fade: the switch lands in one frame.
private struct RootView: View {
    @ObservedObject private var store = Store.shared
    @Environment(\.colorScheme) private var colorScheme
    // Dynamic Type is fully respected with no cap (main.dart). The
    // N.* fonts are built from UIFontMetrics at view-build time, so
    // reading dynamicTypeSize here rebuilds the whole tree — and
    // therefore every scaled font — when the setting changes.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // Read colorScheme so this rebuilds (and re-sets N.dark) on a
        // Dark/Light switch; child views do the same.
        let _ = { N.dark = colorScheme == .dark }()
        Group {
            if store.ageConfirmed {
                MainTabView()
            } else {
                AgeGateView()
            }
        }
        .background(N.bg.ignoresSafeArea())
    }
}

private struct AgeGateView: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // Scrolls at large text sizes so the button stays reachable.
        GeometryReader { geo in
            ScrollView {
                gate.frame(minHeight: geo.size.height)
            }
        }
        .background(N.bg.ignoresSafeArea())
    }

    private var gate: some View {
        VStack(spacing: 0) {
            NoirMark(size: 84)
            Spacer().frame(height: 20)
            (Text("NOIR")
                .font(N.scaled(34, weight: .heavy))
                .tracking(4)
                .foregroundColor(N.text)
             + Text(".")
                .font(N.scaled(34, weight: .heavy))
                .foregroundColor(N.red))
            Spacer().frame(height: 28)
            Text("Adults only")
                .font(N.scaled(28, weight: .bold))
                .lineSpacing(N.lineSpacing(size: 28,
                                            height: N.titleLineHeight))
                .tracking(-0.4)
                .foregroundColor(N.text)
                .multilineTextAlignment(.center)
            Spacer().frame(height: 8)
            Text("By continuing you confirm you are 18 or older.")
                .font(N.scaled(17))
                .lineSpacing(N.lineSpacing(size: 17,
                                            height: N.bodyLineHeight))
                .foregroundColor(N.sub)
                .multilineTextAlignment(.center)
            Spacer().frame(height: 32)
            NoirButton(label: "I am 18 or older", expand: true,
                       onPressed: Store.shared.setAge)
        }
        .padding(.horizontal, Layout.margin + 8)
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity)
    }
}

/// Five tabs on a TabView whose system bar is hidden; NoirDock is the
/// floating hand-made glass control layer on every iOS version. Reselect pops to root or
/// scrolls to top; noirTabActive gates prefetch to the visible tab.
private struct MainTabView: View {
    @State private var tab: NoirTab = .home
    @State private var paths: [NoirTab: [WatchRoute]] = [:]
    @State private var minimized = false
    @State private var keyboardUp = false

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: selectionBinding) {
                tabStack(.home, title: "Home", icon: "house") { HomeView(dockMinimized: $minimized) }
                tabStack(.search, title: "Search", icon: "magnifyingglass") { SearchView(dockMinimized: $minimized) }
                tabStack(.scroll, title: "Scroll", icon: "play.rectangle.on.rectangle") { ScrollFeedView() }
                tabStack(.library, title: "Library", icon: "square.stack.3d.up") { LibraryView(dockMinimized: $minimized) }
                tabStack(.settings, title: "Settings", icon: "gearshape") { SettingsView(dockMinimized: $minimized) }
            }
            .tint(N.red)
            // Floating glass dock replaces the system bar on every
            // iOS version (Telegram/iOS 27 look on iOS 18 too).
            // Hidden under the keyboard and on pushed watch pages.
            if !keyboardUp && (paths[tab] ?? []).isEmpty {
                NoirDock(selected: $tab, minimized: minimized) { select($0) }
                    .transition(.opacity)
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardUp = true
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardUp = false
        }
    }

    private var selectionBinding: Binding<NoirTab> {
        Binding(get: { tab }, set: { select($0) })
    }

    private func select(_ t: NoirTab) {
        if t == tab {
            if !(paths[t] ?? []).isEmpty {
                paths[t] = []
            } else {
                NotificationCenter.default.post(name: .noirScrollToTop, object: t.rawValue)
            }
            return
        }
        tab = t
        minimized = false
        AppDiagnostics.shared.record("Tab selected", details: [
            "tab": String(describing: t)
        ])
        Haptics.play(.selection)
    }

    @ViewBuilder
    private func tabStack<Content: View>(
        _ t: NoirTab, title: String, icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        NavigationStack(path: pathBinding(t)) {
            content()
                .background(SwipeBackEnabler())
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.large)
                .toolbar(t == .scroll ? .hidden : .visible, for: .navigationBar)
                .navigationDestination(for: WatchRoute.self) { route in
                    WatchView(video: route.video, related: route.related)
                        .background(SwipeBackEnabler())
                }
        }
        .environment(\.noirTabActive, t == tab)
        .toolbar(.hidden, for: .tabBar)
        .tabItem { Label(title, systemImage: icon) }
        .tag(t)
    }

    private func pathBinding(_ t: NoirTab) -> Binding<[WatchRoute]> {
        Binding(get: { paths[t] ?? [] }, set: { paths[t] = $0 })
    }
}

