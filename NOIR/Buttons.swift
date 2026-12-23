import SwiftUI
import UIKit

// Buttons + press/haptic primitives — port of buttons.dart + touch.dart.

enum Haptic { case none, selection, light, medium, heavy }

/// Haptics, gated by the "Haptics" switch in Settings.
enum Haptics {
    static func play(_ kind: Haptic) {
        guard Store.shared.haptics else { return }
        switch kind {
        case .none:
            return
        case .selection:
            UISelectionFeedbackGenerator().selectionChanged()
        case .light:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .medium:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .heavy:
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        }
    }
}

/// Tap target with a springy press: shrinks slightly while held and
/// gives a haptic tick on release. Respects Reduce Motion.
/// Built on Button so scroll views keep their pan (a zero-distance
/// DragGesture would swallow scrolling, unlike Flutter's tap arena).
struct Pressable<Content: View>: View {
    var pressedScale: CGFloat = 0.97
    /// iOS convention: haptics for selection/state change, not for
    /// every tap. Callers opt in explicitly.
    var haptic: Haptic = .none
    var semanticLabel: String?
    var onTap: (() -> Void)?
    var onLongPress: (() -> Void)?
    @ViewBuilder var content: Content

    var body: some View {
        Group {
            if let onTap {
                Button {
                    Haptics.play(haptic)
                    onTap()
                } label: {
                    content
                }
                .buttonStyle(PressableStyle(pressedScale: pressedScale))
            } else {
                content
            }
        }
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                guard let onLongPress else { return }
                Haptics.play(.medium)
                onLongPress()
            }
        )
        .accessibilityElement(children: semanticLabel == nil ? .contain : .ignore)
        .accessibilityLabel(semanticLabel ?? "")
    }
}

private struct PressableStyle: ButtonStyle {
    var pressedScale: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
            .animation(configuration.isPressed ? Motion.curve(0.09) : Motion.normalAnim,
                       value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

enum NoirButtonStyle { case primary, secondary, tertiary }

/// NOIR button. primary = signal-red fill, secondary = glass-gray fill
/// with a hairline, tertiary = text only in red.
struct NoirButton: View {
    var label: String
    var icon: String?
    var style: NoirButtonStyle = .primary
    var loading = false
    var expand = false
    var iconColor: Color?
    var compact = false
    var onPressed: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let primary = style == .primary
        let tertiary = style == .tertiary
        let fg: Color = primary ? .white : (tertiary ? N.red : N.text)
        let bg: Color = primary ? N.redDark : (tertiary ? .clear : N.fill)
        let border: Color = primary || tertiary ? .clear : N.line
        // Dart scales min-height by text scale clamped to 1...1.3.
        let scale = min(max(dynamicTypeSize.noirScale, 1), 1.3)
        Pressable(semanticLabel: label, onTap: loading ? nil : onPressed) {
            HStack(spacing: 0) {
                if loading {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(fg)
                        .scaleEffect(0.8) // ~radius 8 spinner
                } else if let icon {
                    Image(systemName: icon)
                        .font(.system(size: compact ? 18 : 20))
                        .foregroundColor(iconColor ?? fg)
                }
                if (loading || icon != nil) && !label.isEmpty {
                    Spacer().frame(width: 8)
                }
                Text(label)
                    .font(.system(size: compact ? 14.5 : 16, weight: .semibold))
                    .foregroundColor(fg)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: expand ? .infinity : nil)
            .frame(minHeight: (compact ? 40 : 48) * scale)
            .padding(.horizontal, tertiary ? 12 : (compact ? 14 : 20))
            .background(bg)
            .overlay {
                RoundedRectangle(cornerRadius: Radii.button, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.5)
            }
            .clipShape(RoundedRectangle(cornerRadius: Radii.button, style: .continuous))
            .animation(Motion.quickAnim, value: loading)
        }
    }
}

/// Pill chip for category rows and filters.
struct NoirChip: View {
    var label: String
    var selected: Bool
    var onPressed: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Pressable(pressedScale: 0.93, haptic: .selection,
                  semanticLabel: selected ? "\(label), selected" : label,
                  onTap: onPressed) {
            Text(label)
                .font(.system(size: 13.5, weight: selected ? .bold : .medium))
                .foregroundColor(selected ? .white : N.text)
                .padding(.horizontal, 13)
                .frame(maxHeight: .infinity)
                .background(selected ? N.redDark : N.fill)
                .overlay {
                    Capsule().strokeBorder(selected ? .clear : N.line, lineWidth: 0.5)
                }
                .clipShape(Capsule())
                .animation(Motion.normalAnim, value: selected)
        }
    }
}

/// Round translucent icon button for over-video / over-artwork controls.
struct RoundIconButton: View {
    var icon: String
    var label: String
    var size: CGFloat = 38
    var iconSize: CGFloat = 20
    var color: Color = .white
    var background: Color = .black.opacity(0.55)      // 0x8C000000
    var border: Color = .white.opacity(0.15)          // 0x26FFFFFF
    /// Backdrop blur. Must be false when the button sits ON a glass
    /// bar — nested blurs stack and jank.
    var blur = true
    var onTap: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let box: CGFloat = size < 44 ? 44 : size
        let opaque = !Glass.enabled || reduceTransparency || contrast == .increased
        Pressable(pressedScale: 0.88, semanticLabel: label, onTap: onTap) {
            ZStack {
                if blur && !opaque {
                    Circle().fill(Glass.material(sigma: 14))
                }
                Circle()
                    .fill((!blur || opaque) ? background.opacity(1) : background)
                Circle().strokeBorder(border, lineWidth: 0.5)
                Image(systemName: icon)
                    .font(.system(size: iconSize))
                    .foregroundColor(color)
            }
            .frame(width: size, height: size)
            .frame(width: box, height: box)
            .contentShape(Rectangle())
        }
    }
}

/// Back button. Over video/artwork it is a dark circle; on a glass bar
/// (`onGlass`) it takes the theme's fill so it reads in light and dark.
struct PageBackButton: View {
    var onGlass = false
    var onPressed: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        RoundIconButton(
            icon: "chevron.left",
            label: "Back",
            iconSize: 17,
            color: onGlass ? N.text : .white,
            background: onGlass ? N.fill : .black.opacity(0.55),
            border: onGlass ? N.line : .white.opacity(0.15),
            blur: !onGlass
        ) {
            if let onPressed { onPressed() } else { dismiss() }
        }
    }
}

/// Segmented control: neutral thumb (white in light, system gray in
/// dark), selected label in full contrast. Same on every screen.
struct NoirSegmented<T: Hashable>: View {
    var value: T
    var options: [(T, String)]
    var onChanged: (T) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let index = max(options.firstIndex { $0.0 == value } ?? 0, 0)
        GeometryReader { geo in
            let w = geo.size.width / CGFloat(max(options.count, 1))
            ZStack(alignment: .leading) {
                // One sliding thumb, no separators between segments.
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(N.dark ? Color(hex: 0x636366) : .white)
                    .shadow(color: .black.opacity(0.18), radius: 3.5, x: 0, y: 2)
                    .frame(width: w)
                    .offset(x: CGFloat(index) * w)
                    .animation(reduceMotion ? nil : Motion.curve(0.26), value: index)
                HStack(spacing: 0) {
                    ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                        Pressable(semanticLabel: option.1, onTap: {
                            if option.0 == value { return }
                            Haptics.play(.selection)
                            onChanged(option.0)
                        }) {
                            Text(option.1)
                                .font(.system(size: 13,
                                              weight: option.0 == value ? .semibold : .medium))
                                .foregroundColor(option.0 == value ? N.text : N.sub)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(width: w, height: 32)
                                .contentShape(Rectangle())
                                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2),
                                           value: value)
                        }
                    }
                }
            }
        }
        .frame(height: 32)
        .padding(3)
        .background(N.fill)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

extension DynamicTypeSize {
    /// Rough text-scale factor vs the default (.large), for the Dart
    /// `textScaler.scale(16) / 16` button-height rule.
    var noirScale: CGFloat {
        switch self {
        case .xSmall: return 0.82
        case .small: return 0.88
        case .medium: return 0.94
        case .large: return 1
        case .xLarge: return 1.12
        case .xxLarge: return 1.24
        case .xxxLarge: return 1.35
        default: return 1.6 // accessibility sizes
        }
    }
}
