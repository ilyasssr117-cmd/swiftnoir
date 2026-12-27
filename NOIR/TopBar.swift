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

/// Opaque tab-root bar. Title shrinks from 22pt to 19pt as content
/// scrolls. Matte fill, hairline only once the bar is covering content.
/// `shrink` is 0 at rest, 1 fully shrunk.
struct NavBar: View {
    var title: String
    var grouped = false
    var shrink: CGFloat = 0

    var body: some View {
        let t = min(max(shrink, 0), 1)
        let bg = grouped ? N.groupBg : N.bg
        VStack {
            Spacer()
            HStack {
                Text(title)
                    .font(N.scaled(22 - 3 * t, weight: .bold))
                    .tracking(-0.4)
                    .foregroundColor(N.text)
                Spacer()
            }
            .padding(.horizontal, Layout.margin)
            .padding(.bottom, 8)
        }
        .frame(height: Layout.safeTop + 54 - 10 * t)
        .background {
            // Opaque matte bar. A translucent fill let titles show
            // through while scrolling (same defect as the search field).
            Rectangle().fill(bg)
                .ignoresSafeArea(edges: .top)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(N.line.opacity(t > 0.02 ? 1 : 0))
                .frame(height: 0.5)
        }
    }
}

/// Height the tab-root scroll content must inset by so it starts below
/// the resting NavBar and scrolls under it (Flutter sliver maxExtent).
var navBarRestingHeight: CGFloat { Layout.safeTop + 54 }
