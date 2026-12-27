import SwiftUI

// Full-width opaque tab bar. Not a floating glass dock: HIG tab bars
// are persistent, edge-to-edge, and sit in the bottom safe area.
// Selected state is the signal-red tint on the symbol, not a capsule.
// Tap the selected tab again to pop to root or scroll to the top.

enum NoirTab: Int, CaseIterable {
    case home, search, library, settings
}

extension Notification.Name {
    static let noirScrollToTop = Notification.Name("noir.scrollToTop")
}

struct NoirDock: View {
    @Binding var selected: NoirTab
    var minimized = false
    var onSelect: (NoirTab) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Tab {
        let tab: NoirTab
        let icon: String
        let selectedIcon: String
        let label: String
    }

    private static let tabs: [Tab] = [
        Tab(tab: .home, icon: "house", selectedIcon: "house.fill", label: "Home"),
        Tab(tab: .search, icon: "magnifyingglass", selectedIcon: "magnifyingglass", label: "Search"),
        Tab(tab: .library, icon: "square.stack.3d.up", selectedIcon: "square.stack.3d.up.fill", label: "Library"),
        Tab(tab: .settings, icon: "gearshape", selectedIcon: "gearshape.fill", label: "Settings"),
    ]

    var body: some View {
        // `minimized` is still written by scroll tracking. The bar stays
        // put: a tab bar that hides on scroll is not the iOS 18 pattern.
        let _ = minimized
        VStack(spacing: 0) {
            Rectangle().fill(N.line).frame(height: 0.5)
            HStack(spacing: 0) {
                ForEach(Self.tabs, id: \.tab) { t in
                    Button {
                        onSelect(t.tab)
                    } label: {
                        DockItem(icon: selected == t.tab ? t.selectedIcon : t.icon,
                                 label: t.label,
                                 active: selected == t.tab)
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityAddTraits(selected == t.tab ? .isSelected : [])
                }
            }
            .padding(.top, 4)
            .padding(.bottom, Layout.safeBottom > 0 ? Layout.safeBottom : 8)
        }
        // Fixed intrinsic height: this bar is overlaid in ShellView's
        // ZStack, so it must never accept the full proposed height.
        .fixedSize(horizontal: false, vertical: true)
        .background(N.bg.ignoresSafeArea(edges: .bottom))
        .animation(reduceMotion ? nil : Motion.quickAnim, value: selected)
    }
}

private struct DockItem: View {
    var icon: String
    var label: String
    var active: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let _ = dynamicTypeSize
        VStack(spacing: 2) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .regular))
                .symbolRenderingMode(.monochrome)
                .foregroundColor(active ? (N.dark ? N.red : N.redDark) : N.faint)
            Text(label)
                .font(N.scaled(10, weight: active ? .semibold : .regular))
                .foregroundColor(active ? (N.dark ? N.red : N.redDark) : N.faint)
                .lineLimit(1)
        }
        // No maxHeight: .infinity here — it made the whole bar expand
        // to screen height, centring the tabs and covering content.
        .frame(maxWidth: .infinity, minHeight: 45)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
    }
}