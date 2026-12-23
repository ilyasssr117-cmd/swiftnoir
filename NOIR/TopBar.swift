import SwiftUI

// Top bars — port of topbar.dart (pushed pages) and theme.dart `navBar`
// (tab roots).

/// Translucent glass top bar for pushed pages: round back button on the
/// left, centered title, optional trailing action. Hairline on the bottom.
struct NoirTopBar<Title: View, Trailing: View>: View {
    static var height: CGFloat { 52 }

    var onBack: (() -> Void)?
    @ViewBuilder var title: Title
    @ViewBuilder var trailing: Trailing

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var opaque: Bool {
        !Glass.enabled || reduceTransparency || contrast == .increased
    }

    var body: some View {
        let top = Layout.safeTop
        HStack(spacing: 0) {
            PageBackButton(onGlass: true, onPressed: onBack)
                .frame(width: 52, alignment: .leading)
            title
                .frame(maxWidth: .infinity)
            trailing
                .frame(width: 52, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .frame(height: Self.height)
        .padding(.top, top)
        .background {
            ZStack {
                if !opaque {
                    Rectangle().fill(Glass.material(sigma: 22))
                }
                Rectangle().fill(opaque ? N.bg : N.glass)
            }
            .ignoresSafeArea(edges: .top)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(N.line).frame(height: 0.33)
        }
    }
}

extension NoirTopBar where Trailing == EmptyView {
    init(onBack: (() -> Void)? = nil, @ViewBuilder title: () -> Title) {
        self.onBack = onBack
        self.title = title()
        self.trailing = EmptyView()
    }
}

/// Compact glass navigation bar for tab roots: 22pt title shrinking to
/// 19pt as content scrolls under it, blurred translucent background,
/// hairline bottom that fades in with shrink. No huge empty
/// large-title area. `shrink` is 0 at rest, 1 fully shrunk
/// (theme.dart `_NavHeader`: extent safeTop+54 → safeTop+44).
struct NavBar: View {
    var title: String
    var grouped = false
    var shrink: CGFloat = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var opaque: Bool {
        !Glass.enabled || reduceTransparency || contrast == .increased
    }

    var body: some View {
        let t = min(max(shrink, 0), 1)
        let bg = grouped ? N.groupBg : N.bg
        VStack {
            Spacer()
            HStack {
                Text(title)
                    .font(.system(size: 22 - 3 * t, weight: .bold))
                    .tracking(-0.4)
                    .foregroundColor(N.text)
                Spacer()
            }
            .padding(.horizontal, Layout.margin)
            .padding(.bottom, 8)
        }
        .frame(height: Layout.safeTop + 54 - 10 * t)
        .background {
            ZStack {
                if !opaque {
                    Rectangle().fill(Glass.material(sigma: 22))
                }
                // Near-opaque once scrolled: at 0.72 the titles
                // scrolling under stayed readable and looked clipped
                // against the header (2026-12-23 phone review).
                Rectangle().fill(bg.opacity(opaque ? 1 : 0.85 + 0.15 * t))
            }
            .ignoresSafeArea(edges: .top)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 0) {
                Rectangle().fill(N.line.opacity(t)).frame(height: 0.5)
                // Fade edge: content dissolves under the bar instead
                // of being cut by a hard line.
                LinearGradient(colors: [bg.opacity(0.55 * t), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 18)
                    .offset(y: 18)
            }
            .allowsHitTesting(false)
        }
    }
}

/// Height the tab-root scroll content must inset by so it starts below
/// the resting NavBar and scrolls under it (Flutter sliver maxExtent).
var navBarRestingHeight: CGFloat { Layout.safeTop + 54 }
