import SwiftUI

// Liquid Glass design system — port of glass.dart.
//
// Two layers, strictly separated:
// - Content layer: layered solid surfaces (N.bg, N.surface, N.fill) —
//   readable, cheap, never blurred.
// - Control layer: only floating bars, detached controls and focused
//   overlays (dock, top bars, toast, over-video buttons) use glass:
//   backdrop blur + saturation/brightness compensation so colours
//   behind stay vivid, a translucent tint, a diagonal light gradient
//   and a 1px specular edge.
//
// SwiftUI cannot take a blur sigma: the backdrop is a system Material
// (which carries its own vibrancy, standing in for glass.dart's blur
// + saturation x1.6 + brightness lift of +6/255 dark / +2/255 light).
// Limitation: there is no SwiftUI API to saturate/brighten the
// *backdrop* by Dart's exact matrix — `.saturation()`/`.brightness()`
// on the surface would only affect its own content (text, icons), so
// they are deliberately not applied. Material vibrancy plus the
// translucent tint and diagonal white gradient below are the
// approximation; backdrop colours will read slightly less saturated
// than Dart's x1.6 lift. Sigma only selects the material weight.
// Accessibility: Dart keys opaque glass off MediaQuery.highContrast
// (its comment: Increase Contrast / Reduce Transparency both surface
// there). SwiftUI exposes the two separately, so both are checked —
// a superset of Dart's trigger, never less opaque. Either renders
// every glass surface solid opaque: text never sits on a busy blur.

enum Glass {
    static var enabled = true

    /// Material weight for a glass.dart sigma (22 dock/topbar, 20 toast,
    /// 18 nav bar, 14 round button). Higher sigma = stronger blur =
    /// heavier (more opaque) material. `.regularMaterial` is the
    /// heaviest used: the N.glass tint and white gradient layer over
    /// it, so `.thickMaterial` + tint would read as the solid opaque
    /// fallback instead of glass; sigma 20 and 22 therefore share it
    /// (their Dart blur difference is subtle under the tint).
    static func material(sigma: Double) -> Material {
        switch sigma {
        case 20...: return .regularMaterial
        case 16..<20: return .thinMaterial
        default: return .ultraThinMaterial
        }
    }
}

/// One glass surface. Never nest these: a control sitting on a glass
/// bar renders solid.
struct GlassSurface<Content: View>: View {
    var borderRadius: CGFloat = Radii.dock
    var sigma: Double = 22
    var tint: Color?
    var shadow = true
    var blur = true
    @ViewBuilder var content: Content

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var opaque: Bool {
        !Glass.enabled || reduceTransparency || contrast == .increased
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: borderRadius, style: .continuous)
        let dark = N.dark
        content
            .background {
                ZStack {
                    if blur && !opaque {
                        shape.fill(Glass.material(sigma: sigma))
                    }
                    shape.fill(opaque ? N.surface : (tint ?? N.glass))
                    if !opaque {
                        // Diagonal light gradient, top-left to bottom-right.
                        shape.fill(LinearGradient(
                            stops: [
                                .init(color: .white.opacity(dark ? 0.18 : 0.5), location: 0),
                                .init(color: .white.opacity(0), location: 0.7),
                            ],
                            startPoint: .topLeading, endPoint: .bottomTrailing))
                    }
                }
            }
            .overlay {
                // 1px specular edge: brightest where light catches the
                // top-left, fading around the rim. Solid `line` when opaque.
                RoundedRectangle(cornerRadius: max(borderRadius - 0.5, 0),
                                 style: .continuous)
                    .strokeBorder(
                        opaque
                            ? AnyShapeStyle(N.line)
                            : AnyShapeStyle(LinearGradient(
                                stops: [
                                    .init(color: .white.opacity(dark ? 0.45 : 0.95), location: 0),
                                    .init(color: .white.opacity(dark ? 0.05 : 0.25), location: 0.55),
                                    .init(color: .white.opacity(dark ? 0.22 : 0.70), location: 1),
                                ],
                                startPoint: .topLeading, endPoint: .bottomTrailing)),
                        lineWidth: 1)
                    .padding(0.5)
            }
            .clipShape(shape)
            // glass.dart: blurRadius 24 offset (0,8). Flutter's blurRadius
            // is ~1.73x the Gaussian sigma SwiftUI's shadow radius uses,
            // hence 14 here for the same visual spread.
            .shadow(color: shadow && !opaque
                        ? .black.opacity(dark ? 0.45 : 0.14) : .clear,
                    radius: 14, x: 0, y: 8)
    }
}

/// Floating glass bar (dock, detached toolbars): a GlassSurface with bar
/// proportions. Content inside must render solid — no nested blur.
struct LiquidGlassBar<Content: View>: View {
    var borderRadius: CGFloat = Radii.dock
    var sigma: Double = 22
    @ViewBuilder var content: Content

    var body: some View {
        GlassSurface(borderRadius: borderRadius, sigma: sigma) { content }
    }
}

/// Dimming scrim behind text/controls over photos or video, so contrast
/// holds whatever the frame contains. Gradient form fades to
/// transparent; flat form dims evenly. Never intercepts touches.
struct GlassScrim: View {
    var alpha: Double
    var gradient: Bool

    static func flat(alpha: Double = 0.4) -> GlassScrim {
        GlassScrim(alpha: alpha, gradient: false)
    }
    static func gradient(alpha: Double = 0.55) -> GlassScrim {
        GlassScrim(alpha: alpha, gradient: true)
    }

    var body: some View {
        Group {
            if gradient {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(alpha), location: 0),
                        .init(color: .clear, location: 0.28),
                        .init(color: .clear, location: 0.72),
                        .init(color: .black.opacity(alpha), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom)
            } else {
                Color.black.opacity(alpha)
            }
        }
        .allowsHitTesting(false)
    }
}
