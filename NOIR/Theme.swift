import SwiftUI
import UIKit

// NOIR design tokens — port of theme.dart. Layered matte-black surfaces
// (pure black reserved for the video canvas), system grays, hairline
// separators, one signal-red tint, system type. Nothing decorative.
// Values: see DESIGN_TOKENS.md.

extension Color {
    /// 0xRRGGBB literal, matching the Dart `Color(0xFFRRGGBB)` tokens.
    init(hex: UInt32, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: alpha
        )
    }
}

/// Global palette, mirroring Dart `N`. `dark` is set once from the
/// effective color scheme by the app root (never as a side effect of
/// building a theme — that was the Dark-selected-but-light-UI bug).
/// Views read `@Environment(\.colorScheme)` so a Dark/Light switch
/// rebuilds them and the new palette lands in one frame, everywhere.
enum N {
    static let red = Color(hex: 0xFF1E3C)     // NOIR signal red
    static let redDark = Color(hex: 0xD90429) // fills that carry white text

    static var dark = true

    /// Feed background (Home, Search). Layered near-black so cards,
    /// fills and glass read as separate planes above it.
    static var bg: Color { dark ? Color(hex: 0x0A0A0B) : .white }

    /// Grouped background (Settings, Library): one step below the
    /// grouped-row surface, so groups lift off the page.
    static var groupBg: Color { dark ? Color(hex: 0x0A0A0B) : Color(hex: 0xF2F2F7) }
    static var surface: Color { dark ? Color(hex: 0x1A1A1E) : .white } // grouped rows
    static var surface2: Color { // image placeholders
        dark ? Color(hex: 0x2C2C2E) : Color(hex: 0xE5E5EA)
    }
    static var fill: Color { // search field, chips, segmented
        dark ? Color(hex: 0x1D1D1F) : Color(hex: 0xEEEEF0)
    }
    static var line: Color { dark ? Color(hex: 0x2E2E33) : Color(hex: 0xD8D8DE) }
    static var text: Color { dark ? .white : .black }
    static var sub: Color { dark ? Color(hex: 0x98989F) : Color(hex: 0x6C6C70) }
    static var faint: Color { Color(hex: 0x8E8E93) }

    /// Translucent fill of every glass surface (dock, toast).
    static var glass: Color {
        dark ? Color(hex: 0x141418, alpha: 0.35) : Color(hex: 0xF7F7F9, alpha: 0.60)
    }

    static let rCard: CGFloat = 16  // continuous artwork corner
    static let rField: CGFloat = 12
    static let dockBar: CGFloat = 58 // floating glass dock height

    // Text styles (theme.dart), Dynamic Type scaled. Dart respects the
    // system text scale fully, with no cap (main.dart), and every style
    // scales by the same factor, so all sizes go through the one
    // `.body` UIFontMetrics curve (no maximumPointSize cap) instead of
    // per-style curves that would change the proportions Dart keeps.
    // `UIFontMetrics` reads the current content-size category when the
    // font is built; RootView observes `dynamicTypeSize` so the tree
    // rebuilds (and these rebuild) when the setting changes.
    // Tracking stays at the call site (`.tracking(...)`), as in Dart.
    static func scaledSize(_ size: CGFloat) -> CGFloat {
        UIFontMetrics(forTextStyle: .body).scaledValue(for: size)
    }

    static func scaled(_ size: CGFloat,
                       weight: UIFont.Weight = .regular) -> Font {
        Font(UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .systemFont(ofSize: size, weight: weight)))
    }

    static var title: Font { scaled(22, weight: .bold) }
    static var head: Font { scaled(19, weight: .bold) }
    static var card: Font { scaled(13.5, weight: .semibold) }
    static var body: Font { scaled(15) }
    static var label: Font { scaled(15) }
    static var caption: Font { scaled(12) }
    static var overline: Font { scaled(11, weight: .semibold) }

    // Dart line-height multipliers (theme.dart `height:`). SwiftUI has
    // no line-height multiplier; the equivalent extra leading between
    // lines is scaledSize * (height - 1), applied via `.lineSpacing`.
    // (SwiftUI adds it between lines only, Dart also pads above/below
    // the block — close enough visually, not pixel-identical.)
    static let titleLineHeight: CGFloat = 1.08
    static let headLineHeight: CGFloat = 1.2
    static let cardLineHeight: CGFloat = 1.22
    static let bodyLineHeight: CGFloat = 1.35
    static let labelLineHeight: CGFloat = 1.25
    static let captionLineHeight: CGFloat = 1.3
    static let overlineLineHeight: CGFloat = 1.2

    static func lineSpacing(size: CGFloat, height: CGFloat) -> CGFloat {
        scaledSize(size) * (height - 1)
    }
    static var titleLineSpacing: CGFloat {
        lineSpacing(size: 22, height: titleLineHeight)
    }
    static var headLineSpacing: CGFloat {
        lineSpacing(size: 19, height: headLineHeight)
    }
    static var cardLineSpacing: CGFloat {
        lineSpacing(size: 13.5, height: cardLineHeight)
    }
    static var bodyLineSpacing: CGFloat {
        lineSpacing(size: 15, height: bodyLineHeight)
    }
    static var labelLineSpacing: CGFloat {
        lineSpacing(size: 15, height: labelLineHeight)
    }
    static var captionLineSpacing: CGFloat {
        lineSpacing(size: 12, height: captionLineHeight)
    }
    static var overlineLineSpacing: CGFloat {
        lineSpacing(size: 11, height: overlineLineHeight)
    }
}

/// Corner radii, one descending scale by role (theme.dart `Radii`).
enum Radii {
    static let pill: CGFloat = 999
    static let dock: CGFloat = 28 // floating bar; indicator = dock - padding
    static let button: CGFloat = 16
    static let card: CGFloat = 18 // grouped lists
}

/// Durations + the one curve (theme.dart `Motion`).
/// Flutter `Curves.easeOutCubic` == cubic-bezier(0.215, 0.61, 0.355, 1).
enum Motion {
    static let quick: Double = 0.120
    static let normal: Double = 0.220
    static let fade: Double = 0.260

    static func curve(_ duration: Double) -> Animation {
        .timingCurve(0.215, 0.61, 0.355, 1, duration: duration)
    }
    static var quickAnim: Animation { curve(quick) }
    static var normalAnim: Animation { curve(normal) }
    static var fadeAnim: Animation { curve(fade) }
    static var selectionSpring: Animation {
        .spring(response: 0.34, dampingFraction: 0.82, blendDuration: 0.08)
    }
}

/// Layout helpers (theme.dart `Ctx` extension). SwiftUI has no
/// BuildContext; these read the key window / screen directly.
enum Layout {
    static var shortestSide: CGFloat {
        min(UIScreen.main.bounds.width, UIScreen.main.bounds.height)
    }
    static var margin: CGFloat { shortestSide < 600 ? 16 : 20 }

    static var safeTop: CGFloat { keyWindow?.safeAreaInsets.top ?? 0 }
    static var safeBottom: CGFloat { keyWindow?.safeAreaInsets.bottom ?? 0 }

    /// Gap between the floating dock and the screen's bottom edge.
    static var dockBottomGap: CGFloat { safeBottom > 14 ? safeBottom - 4 : 10 }

    /// Bottom padding that keeps scrolling content clear of the dock.
    /// +40 (was +24): on the phone the last row / pager still sat
    /// half under the dock at full scroll (2026-12-23 review).
    static var dockInset: CGFloat { N.dockBar + dockBottomGap + 40 }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }
}


private struct NoirTabActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var noirTabActive: Bool {
        get { self[NoirTabActiveKey.self] }
        set { self[NoirTabActiveKey.self] = newValue }
    }
}

// MARK: - Toast HUD

/// iOS-style HUD state: a small blurred capsule that fades in, never
/// covers the tab bar, and disappears on its own (theme.dart `toast`).
final class ToastCenter: ObservableObject {
    static let shared = ToastCenter()
    @Published var message: String?
    @Published var aboveDock = false
    private var dismissWork: DispatchWorkItem?

    func show(_ message: String, aboveDock: Bool = false) {
        dismissWork?.cancel()
        self.aboveDock = aboveDock
        withAnimation(.easeOut(duration: 0.22)) { self.message = message }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.22)) { self?.message = nil }
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }
}

/// Show the toast HUD. Replaces any toast already on screen.
func toast(_ message: String, aboveDock: Bool = false) {
    ToastCenter.shared.show(message, aboveDock: aboveDock)
}

/// Overlay host for the toast; attach once at the app root so it floats
/// above tabs, dock and pushed pages exactly like Flutter's root overlay.
struct ToastHost: ViewModifier {
    @ObservedObject private var center = ToastCenter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Rebuild (rescale the toast font) when Dynamic Type changes.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let message = center.message {
                GlassSurface(borderRadius: 22, sigma: 20) {
                    Text(message)
                        .font(N.scaled(15, weight: .medium))
                        .foregroundColor(N.text)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                }
                .padding(.horizontal, 24)
                // Dart positions the toast from the screen's bottom
                // edge (Positioned bottom:), so the padding must not
                // also sit inside the bottom safe area — that would
                // double-count safeBottom. ignoresSafeArea below
                // makes these values measure from the screen edge.
                .padding(.bottom, center.aboveDock
                    ? Layout.dockBottomGap + N.dockBar + 14
                    : Layout.safeBottom + 18)
                .ignoresSafeArea(.container, edges: .bottom)
                .allowsHitTesting(false)
                .transition(reduceMotion
                    ? .opacity
                    : .opacity.combined(with: .offset(y: 10)))
            }
        }
    }
}

extension View {
    func toastHost() -> some View { modifier(ToastHost()) }
}
