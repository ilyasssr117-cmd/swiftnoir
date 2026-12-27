import SwiftUI

// Floating glass tab bar — port of dock.dart. A glass indicator slides
// under the selected tab; put a finger down and drag across — selection
// follows the finger, release selects. Shrinks to icons only while a
// feed scrolls (iOS 26 style).

enum NoirTab: Int, CaseIterable, Hashable {
    case home, search, library, settings
}

let kDockPadding: CGFloat = 5
let kDockMinimizedHeight: CGFloat = 48

struct NoirDock: View {
    @Binding var selected: NoirTab
    var minimized = false
    var onSelect: (NoirTab) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var dragging = false
    @State private var hovered: NoirTab?
    @State private var dragLeft: CGFloat?
    @State private var lastDragX: CGFloat?
    @State private var stretch: CGFloat = 1

    private struct Tab {
        let tab: NoirTab
        let icon: String
        let label: String
    }

    private static let tabs: [Tab] = [
        Tab(tab: .home, icon: "house.fill", label: "Home"),
        Tab(tab: .search, icon: "magnifyingglass", label: "Search"),
        Tab(tab: .library, icon: "square.stack.3d.up.fill", label: "Library"),
        Tab(tab: .settings, icon: "gearshape.fill", label: "Settings"),
    ]

    private var indicatorTab: NoirTab {
        dragging ? (hovered ?? selected) : selected
    }

    var body: some View {
        let bottom = Layout.dockBottomGap
        let width = min(UIScreen.main.bounds.width - 40, 380)
        let height = minimized ? kDockMinimizedHeight : N.dockBar
        let dur = reduceMotion ? 0 : Motion.normal

        VStack {
            Spacer()
            LiquidGlassBar(borderRadius: Radii.dock) {
                GeometryReader { geo in
                    let innerW = geo.size.width - kDockPadding * 2
                    let w = innerW / CGFloat(Self.tabs.count)
                    let selIndex = Self.tabs.firstIndex { $0.tab == indicatorTab } ?? 0
                    let left = dragging ? (dragLeft ?? CGFloat(selIndex) * w)
                                        : CGFloat(selIndex) * w
                    // Telegram-style liquid lens: stretches with finger
                    // speed, squashes on arrival, magnifies and tints
                    // whatever passes under it.
                    let lensCenter = left + w / 2
                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: Radii.dock - kDockPadding,
                                         style: .continuous)
                            .fill(Color.white.opacity(dragging ? 0.16 : 0.10))
                            .overlay {
                                RoundedRectangle(cornerRadius: Radii.dock - kDockPadding,
                                                 style: .continuous)
                                    .strokeBorder(
                                        LinearGradient(
                                            colors: [.white.opacity(0.55),
                                                     .white.opacity(0.08)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing),
                                        lineWidth: 0.8)
                            }
                            .padding(.horizontal, 2)
                            .frame(width: w, height: geo.size.height - kDockPadding * 2)
                            .scaleEffect(x: stretch,
                                         y: dragging ? 1.06 : 1,
                                         anchor: .center)
                            .offset(x: left, y: 0)
                            .animation(dragging || reduceMotion
                                       ? nil : Motion.curve(0.23), value: left)
                            .animation(.spring(response: 0.32, dampingFraction: 0.62),
                                       value: stretch)
                        HStack(spacing: 0) {
                            ForEach(Array(Self.tabs.enumerated()), id: \.offset) { i, t in
                                let center = CGFloat(i) * w + w / 2
                                let prox = max(0, 1 - abs(center - lensCenter) / w)
                                DockItem(icon: t.icon, label: t.label,
                                         active: indicatorTab == t.tab,
                                         proximity: dragging ? prox
                                             : (indicatorTab == t.tab ? 1 : 0),
                                         compact: minimized)
                                    .frame(width: w,
                                           height: geo.size.height - kDockPadding * 2)
                            }
                        }
                    }
                    .padding(kDockPadding)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                // Local x within the padded bar content.
                                let x = value.location.x - kDockPadding
                                let index = min(max(Int(x / w), 0), Self.tabs.count - 1)
                                let next = Self.tabs[index].tab
                                if dragging, next != hovered {
                                    Haptics.play(.selection)
                                }
                                if let last = lastDragX {
                                    let speed = abs(x - last)
                                    stretch = min(1.45, 1 + speed / 90)
                                }
                                lastDragX = x
                                dragging = true
                                hovered = next
                                dragLeft = min(max(x - w / 2, 0), innerW - w)
                            }
                            .onEnded { value in
                                endDrag(tap: abs(value.translation.width) < 10
                                        && abs(value.translation.height) < 10)
                            }
                    )
                }
            }
            .frame(width: width, height: height)
            .scaleEffect(dragging && !reduceMotion ? 1.03 : 1)
            .animation(.spring(response: 0.35, dampingFraction: 0.7),
                       value: dragging)
            .animation(Motion.curve(dur), value: height)
            .padding(.bottom, bottom)
        }
        .frame(maxWidth: .infinity)
        // dockBottomGap already includes the home-indicator inset
        // (safeBottom - 4, theme.dart); Dart measures it from the
        // screen's bottom edge. Without this the dock sits inside the
        // safe area AND pads by the gap, floating ~safeBottom too
        // high. Content/scroll insets (Layout.dockInset) are computed
        // from the same gap and are unchanged.
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private func endDrag(tap: Bool) {
        let target = hovered
        dragging = false
        lastDragX = nil
        stretch = 1
        hovered = nil
        dragLeft = nil
        guard let target else { return }
        if tap {
            // Dart _Item.onTap: selection haptic + onSelect, even when
            // tapping the already-selected tab (the shell ignores the
            // re-selection itself).
            Haptics.play(.selection)
            onSelect(target)
        } else if target != selected {
            // Dart _endDrag: light haptic + onSelect only when the
            // drag ends on a different tab; dragging back onto the
            // current tab fires nothing.
            Haptics.play(.light)
            onSelect(target)
        }
    }
}

private struct DockItem: View {
    var icon: String
    var label: String
    var active: Bool
    var proximity: CGFloat = 0
    var compact: Bool
    // Rebuild (rescale the label) when Dynamic Type changes.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: icon)
                .font(.system(size: 21))
                .foregroundColor(proximity > 0.5 ? N.red : N.faint)
                .scaleEffect(1 + proximity * 0.22)
                .animation(Motion.selectionSpring, value: proximity)
            if !compact {
                Spacer().frame(height: 3)
                // Label text scales with Dynamic Type like Dart's Text
                // (no cap; the 58pt bar height is fixed in Dart too,
                // so very large sizes clip the same way). The icon
                // glyph above stays fixed, as Dart's Icon does.
                Text(label)
                    .font(N.scaled(10.5, weight: active ? .bold : .medium))
                    .lineSpacing(N.lineSpacing(size: 10.5, height: 1.1))
                    .tracking(0.1)
                    .foregroundColor(proximity > 0.5 ? N.red : N.faint)
                    .scaleEffect(1 + proximity * 0.12)
                    .lineLimit(1)
                    .animation(Motion.selectionSpring, value: active)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
    }
}

extension Notification.Name {
    static let noirScrollToTop = Notification.Name("noir.scrollToTop")
}
