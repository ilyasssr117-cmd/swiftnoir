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
                ShellView()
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(N.bg.ignoresSafeArea())
    }
}

/// Four tabs, state preserved, floating glass dock that minimizes on
/// scroll and hides under the keyboard and pushed watch pages.
private struct ShellView: View {
    @State private var tab: NoirTab = .home
    @State private var visited: Set<NoirTab> = [.home]
    @State private var minimized = false
    @State private var keyboardUp = false
    @State private var paths: [NoirTab: [WatchRoute]] = [:]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .bottom) {
            // Exactly one page visible/hit-testable; the rest stay
            // mounted offstage (state kept: scroll position, feeds).
            ForEach(NoirTab.allCases.filter { visited.contains($0) }, id: \.self) { t in
                NavigationStack(path: pathBinding(t)) {
                    page(t)
                        .background(SwipeBackEnabler())
                        .navigationDestination(for: WatchRoute.self) { route in
                            WatchView(video: route.video, related: route.related)
                                .background(SwipeBackEnabler())
                        }
                }
                .environment(\.noirTabActive, t == tab)
                .opacity(t == tab ? 1 : 0)
                .allowsHitTesting(t == tab)
                .accessibilityHidden(t != tab)
            }
            // The keyboard covers the dock, as in system apps; a
            // pushed watch page covers it too (root-navigator push).
            if !keyboardUp && (paths[tab] ?? []).isEmpty {
                NoirDock(selected: $tab, minimized: minimized) { select($0) }
                    .transition(.opacity)
            }
        }
        .background(N.bg.ignoresSafeArea())
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardUp = true
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardUp = false
        }
    }

    @ViewBuilder
    private func page(_ t: NoirTab) -> some View {
        switch t {
        case .home: HomeView(dockMinimized: $minimized)
        case .search: SearchView(dockMinimized: $minimized)
        case .library: LibraryView(dockMinimized: $minimized)
        case .settings: SettingsView(dockMinimized: $minimized)
        }
    }

    private func pathBinding(_ t: NoirTab) -> Binding<[WatchRoute]> {
        Binding(get: { paths[t] ?? [] }, set: { paths[t] = $0 })
    }

    private func select(_ t: NoirTab) {
        // HIG: reselecting the current tab pops to its root, or scrolls
        // to the top when already at the root.
        if t == tab {
            if !(paths[t] ?? []).isEmpty {
                paths[t] = []
            } else {
                NotificationCenter.default.post(name: .noirScrollToTop, object: t.rawValue)
            }
            return
        }
        visited.insert(t)
        withAnimation(Motion.selectionSpring) { tab = t }
        AppDiagnostics.shared.record("Tab selected", details: [
            "tab": String(describing: t)
        ])
        Haptics.play(.selection)
        minimized = false
    }
}
