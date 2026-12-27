import SwiftUI

// Liquid Glass — control layer only: floating dock, player controls,
// toast, over-video buttons. Content stays opaque; never on feeds.
//
// Two layers, strictly separated:
// - Content layer: layered solid surfaces (N.bg, N.surface, N.fill) —
//   readable, cheap, never blurred.
// - Control layer: floating dock, player controls, toast, buttons.
//   Backdrop blur stays off feeds.
//   Glass still uses a translucent tint, a diagonal light edge, and
//   a 1px rim, and only on that control layer.
//
// The deployment devices here (iOS 18) have no glassEffect, so the
// surface is layered by hand. It cannot refract the backdrop.
//
// Accessibility: Dart keys opaque glass off MediaQuery.highContrast
// (its comment: Increase Contrast / Reduce Transparency both surface
// there). SwiftUI exposes the two separately, so both are checked —
// a superset of Dart's trigger, never less opaque. Either renders
// every glass surface solid opaque: text never sits on a busy blur.

enum Glass {
    static var enabled = true

    /// iOS 18 has no real Liquid Glass. The look is layered by hand over
    /// the thinnest system blur: tint, top specular, inner rim, edge.
    static let material: Material = .ultraThinMaterial
}

/// One glass surface. Never nest these: a control sitting on a glass
/// bar renders solid.
struct GlassSurface<Content: View>: View {
    var borderRadius: CGFloat = Radii.dock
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
        let dark = colorScheme == .dark
        content
            .background {
                ZStack {
                    if blur && !opaque {
                        shape.fill(Glass.material)
                    }
                    shape.fill(opaque ? N.surface : (tint ?? N.glass))
                    if !opaque {
                        // Specular sheen on the upper half only.
                        shape.fill(LinearGradient(
                            stops: [
                                .init(color: .white.opacity(dark ? 0.12 : 0.35), location: 0),
                                .init(color: .white.opacity(dark ? 0.02 : 0.08), location: 0.45),
                                .init(color: .clear, location: 0.75),
                                .init(color: .white.opacity(dark ? 0.05 : 0.12), location: 1),
                            ],
                            startPoint: .top, endPoint: .bottom))
                        // Soft inner rim: suggests thickness at the edge.
                        shape
                            .stroke(Color.white.opacity(dark ? 0.10 : 0.45), lineWidth: 5)
                            .blur(radius: 3)
                    }
                }
                .clipShape(shape)
            }
            .overlay {
                shape
                    .strokeBorder(
                        opaque
                            ? AnyShapeStyle(N.line)
                            : AnyShapeStyle(LinearGradient(
                                stops: [
                                    .init(color: .white.opacity(dark ? 0.50 : 0.95), location: 0),
                                    .init(color: .white.opacity(dark ? 0.06 : 0.30), location: 0.5),
                                    .init(color: .white.opacity(dark ? 0.24 : 0.75), location: 1),
                                ],
                                startPoint: .topLeading, endPoint: .bottomTrailing)),
                        lineWidth: 0.8)
                    .allowsHitTesting(false)
            }
            .clipShape(shape)
            .shadow(color: shadow && !opaque
                        ? .black.opacity(dark ? 0.40 : 0.14) : .clear,
                    radius: 16, x: 0, y: 8)
    }
}

/// Floating glass bar (dock, detached toolbars).
struct LiquidGlassBar<Content: View>: View {
    var borderRadius: CGFloat = Radii.dock
    @ViewBuilder var content: Content
    var body: some View {
        GlassSurface(borderRadius: borderRadius) { content }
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
