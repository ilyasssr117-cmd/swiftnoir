import SwiftUI

enum NoirTab: Int, CaseIterable, Hashable {
    case home, search, library, settings

    var title: String {
        switch self {
        case .home: return "Home"
        case .search: return "Search"
        case .library: return "Library"
        case .settings: return "Settings"
        }
    }

    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .search: return "magnifyingglass"
        case .library: return "square.stack.3d.up.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

extension Notification.Name {
    static let noirScrollToTop = Notification.Name("noir.scrollToTop")
}

/// Floating Liquid Glass dock, Telegram/iOS 27 style: a glass capsule
/// hovering above content on every iOS version, selected tab inside a
/// sliding lighter pill, minimizes on scroll down. Glass is the
/// control layer only; content scrolls underneath.
struct NoirDock: View {
    @Binding var selected: NoirTab
    var minimized: Bool
    var onSelect: (NoirTab) -> Void

    @Namespace private var pill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassSurface(borderRadius: Radii.dock, sigma: 22) {
            HStack(spacing: 2) {
                ForEach(NoirTab.allCases, id: \.self) { tab in
                    Button {
                        onSelect(tab)
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 21, weight: .semibold))
                            if !minimized {
                                Text(tab.title)
                                    .font(.system(size: 10, weight: .semibold))
                                    .lineLimit(1)
                            }
                        }
                        .foregroundStyle(tab == selected ? N.red : N.sub)
                        .frame(maxWidth: .infinity)
                        .frame(height: minimized ? 44 : 54)
                        .background {
                            if tab == selected {
                                Capsule(style: .continuous)
                                    .fill(N.fill)
                                    .matchedGeometryEffect(id: "dockPill", in: pill)
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.title)
                    .accessibilityAddTraits(tab == selected ? .isSelected : [])
                }
            }
            .padding(5)
        }
        .padding(.horizontal, 16)
        .scaleEffect(minimized ? 0.92 : 1, anchor: .bottom)
        .animation(reduceMotion ? nil : Motion.selectionSpring, value: minimized)
        .animation(reduceMotion ? nil : Motion.selectionSpring, value: selected)
    }
}
