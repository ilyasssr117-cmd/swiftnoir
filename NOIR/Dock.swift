import SwiftUI

// Floating glass tab bar — port of dock.dart. A glass indicator slides
// under the selected tab; put a finger down and drag across — selection
// follows the finger, release selects. Shrinks to icons only while a
// feed scrolls (iOS 26 style).

enum NoirTab: Int, CaseIterable, Hashable {
    case home, search, library, settings
}

let kDockPadding: CGFloat = 6
let kDockPaddingV: CGFloat = 4
let kDockMinimizedHeight: CGFloat = 46

struct NoirDock: View {
    @Binding var selected: NoirTab
    var minimized = false
    var onSelect: (NoirTab) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @State private var dragging = false
    @State private var hovered: NoirTab?
    @State private var dragLeft: CGFloat?
    @State private var lastDragX: CGFloat?
    @State private var stretch: CGFloat = 1
    @State private var settle: Task<Void, Never>?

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
        let width = UIScreen.main.bounds.width - 32
        let height = minimized ? kDockMinimizedHeight : 58
        let dur = reduceMotion ? 0 : Motion.normal

        VStack {
            Spacer()
            LiquidGlassBar(borderRadius: 999, clear: true) {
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
                    let lensW = min(innerW, (w - 6) * stretch)
                    let lensLeft = min(max(left + (w - lensW) / 2, 0), innerW - lensW)
                    let itemH = geo.size.height - kDockPaddingV * 2
                    // One shape drives the pill and both icon masks,
                    // so the colour edge always follows the lens.
                    let lensShape = Capsule()
                        .frame(width: lensW, height: itemH)
                        .offset(x: lensLeft)

                    // Drawn twice: plain outside the lens, tinted inside.
                    func row(_ color: Color) -> some View {
                        HStack(spacing: 0) {
                            ForEach(Array(Self.tabs.enumerated()), id: \.offset) { i, t in
                                let center = CGFloat(i) * w + w / 2
                                let prox = max(0, 1 - abs(center - lensCenter) / w)
                                DockItem(icon: t.icon, label: t.label,
                                         color: color,
                                         active: indicatorTab == t.tab,
                                         proximity: dragging ? prox
                                             : (indicatorTab == t.tab ? 1 : 0),
                                         compact: minimized)
                                    .frame(width: w, height: itemH)
                                    .accessibilityAction { onSelect(t.tab) }
                            }
                        }
                    }

                    ZStack(alignment: .topLeading) {
                        // Calm grey pill, BEHIND the icons.
                        Group {
                            if BackdropLens.isAvailable && Glass.enabled
                                && !reduceTransparency && contrast != .increased {
                                BackdropLens()
                                    .clipShape(Capsule())
                            } else {
                                Capsule()
                                    .fill(.ultraThinMaterial)
                            }
                        }
                        .overlay(Capsule().fill(
                            Color.white.opacity(dragging ? 0.12 : 0.09)))
                        .frame(width: lensW, height: itemH)
                        .offset(x: lensLeft)
                        .allowsHitTesting(false)

                        row(Color.primary)
                            .mask {
                                // Everything except the lens.
                                ZStack(alignment: .topLeading) {
                                    Rectangle()
                                    lensShape.blendMode(.destinationOut)
                                }
                                .compositingGroup()
                            }

                        row(N.red)
                            .mask(alignment: .topLeading) { lensShape }
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .animation(dragging || reduceMotion
                               ? nil : Motion.curve(0.23), value: lensLeft)
                    .animation(reduceMotion ? nil
                               : .spring(response: 0.32, dampingFraction: 0.62),
                               value: stretch)
                    .padding(.horizontal, kDockPadding)
                    .padding(.vertical, kDockPaddingV)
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
                                    stretch = reduceMotion
                                        ? 1 : min(1.28, 1 + speed / 140)
                                    // Relax if the finger stops moving.
                                    settle?.cancel()
                                    settle = Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 90_000_000)
                                        if !Task.isCancelled { stretch = 1 }
                                    }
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
            .scaleEffect(dragging && !reduceMotion ? 1.01 : 1)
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
        settle?.cancel()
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
    var color: Color
    var active: Bool
    var proximity: CGFloat = 0
    var compact: Bool
    // Rebuild (rescale the label) when Dynamic Type changes.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .frame(width: 30, height: 25)
                .foregroundColor(color)
                .scaleEffect(1 + proximity * 0.15)
                .animation(Motion.selectionSpring, value: proximity)
            if !compact {
                Spacer().frame(height: 0)
                // Label text scales with Dynamic Type like Dart's Text
                // (no cap; the 58pt bar height is fixed in Dart too,
                // so very large sizes clip the same way). The icon
                // glyph above stays fixed, as Dart's Icon does.
                Text(label)
                    .font(N.scaled(10, weight: .semibold))
                    .lineSpacing(N.lineSpacing(size: 10.5, height: 1.1))
                    .tracking(0.1)
                    .foregroundColor(color)
                    .scaleEffect(1 + proximity * 0.05)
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
