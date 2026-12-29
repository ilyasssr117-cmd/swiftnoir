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
        case 20...: return .thinMaterial
        case 16..<20: return .ultraThinMaterial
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
    /// Telegram-style clear glass (dock): ultra-thin material and a
    /// near-zero tint so content stays readable through the bar,
    /// with the rim carrying the glass read instead of a grey wash.
    var clear = false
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
                        shape.fill(clear ? .ultraThinMaterial
                                         : Glass.material(sigma: sigma))
                    }
                    shape.fill(opaque ? N.surface
                               : (tint ?? (clear
                                    ? Color.primary.opacity(dark ? 0.04 : 0.05)
                                    : N.glass)))
                    if !opaque {
                        // Diagonal light gradient, top-left to bottom-right.
                        // Clear glass keeps only a whisper of it: the
                        // backdrop must stay readable, Telegram-style.
                        shape.fill(LinearGradient(
                            stops: [
                                .init(color: .white.opacity(
                                    clear ? (dark ? 0.05 : 0.14)
                                          : (dark ? 0.10 : 0.28)), location: 0),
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
                                    .init(color: .white.opacity(
                                        clear ? (dark ? 0.65 : 1.0)
                                              : (dark ? 0.45 : 0.95)), location: 0),
                                    .init(color: .white.opacity(dark ? 0.05 : 0.25), location: 0.55),
                                    .init(color: .white.opacity(
                                        clear ? (dark ? 0.35 : 0.85)
                                              : (dark ? 0.22 : 0.70)), location: 1),
                                ],
                                startPoint: .topLeading, endPoint: .bottomTrailing)),
                        lineWidth: clear ? 1.25 : 1)
                    .padding(0.5)
            }
            .clipShape(shape)
            // glass.dart: blurRadius 24 offset (0,8). Flutter's blurRadius
            // is ~1.73x the Gaussian sigma SwiftUI's shadow radius uses,
            // hence 14 here for the same visual spread.
            .shadow(color: shadow && !opaque
                        ? .black.opacity(clear ? (dark ? 0.30 : 0.10)
                                               : (dark ? 0.45 : 0.14)) : .clear,
                    radius: clear ? 18 : 14, x: 0, y: 8)
    }
}

/// Floating glass bar (dock, detached toolbars).
struct LiquidGlassBar<Content: View>: View {
    var borderRadius: CGFloat = Radii.dock
    var sigma: Double = 22
    var clear = false
    @ViewBuilder var content: Content
    var body: some View {
        GlassSurface(borderRadius: borderRadius, sigma: sigma,
                     clear: clear) { content }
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

// MARK: - Backdrop lens (private CABackdropLayer)
//
// NOIR is sideload-only and never ships to the App Store, so the dock
// lens uses the same private stack Telegram's open-source iOS client
// uses for its pre-iOS 26 glass (GlassBackgroundComponent /
// LegacyGlassView, reviewed 2026-12-29):
// - CABackdropLayer resolved at runtime via NSClassFromString — no
//   direct link, so the build never depends on the private class.
// - CAFilter "colorMatrix" (Telegram's saturation/contrast matrix,
//   inputBackdropAware) + "gaussianBlur" inputRadius 2.0, in that
//   order (their "normal" style; "clear" is blur only).
// - CAMeshTransform on the backdrop layer warping sample coordinates
//   inward at the edges (their refraction stand-in): SDF-based
//   displacement, edgeDistance min(12, cornerRadius), magnitude 20pt,
//   same bezier easing control points, mesh inset by -1pt.
// Everything is capability-checked before use; if the class, the
// filters, or the mesh factory are missing (future iOS), the lens
// falls back to the layered-material simulation in Dock.swift and
// nothing crashes. Reduce Transparency / Increase Contrast also keep
// the opaque fallback (see Dock.swift).

/// Runtime-resolved private classes, checked once.
private enum BackdropSPI {
    static let backdropClass: CALayer.Type? =
        NSClassFromString("CABackdropLayer") as? CALayer.Type
    static let filterClass: AnyObject? =
        NSClassFromString("CAFilter") as AnyObject?
    static let meshClass: AnyObject? =
        NSClassFromString("CAMeshTransform") as AnyObject?

    static var isAvailable: Bool {
        guard backdropClass != nil,
              let filterClass,
              filterClass.responds(to: NSSelectorFromString("filterWithType:")),
              let meshClass,
              meshClass.responds(to: NSSelectorFromString(
                "meshTransformWithVertexCount:vertices:faceCount:faces:depthNormalization:"))
        else { return false }
        return true
    }

    /// CAFilter factory via IMP, the way Telegram resolves it —
    /// no compile-time reference to the private class.
    static func makeFilter(_ type: String) -> NSObject? {
        guard let filterClass else { return nil }
        let selector = NSSelectorFromString("filterWithType:")
        guard let object = filterClass as? NSObject,
              let method = object.method(for: selector) else { return nil }
        typealias Factory = @convention(c) (AnyObject, Selector, NSString) -> NSObject?
        let factory = unsafeBitCast(method, to: Factory.self)
        return factory(filterClass, selector, type as NSString)
    }
}

private struct MeshPoint3D {
    var x: CGFloat
    var y: CGFloat
    var z: CGFloat
}

private struct MeshVertex {
    var from: CGPoint
    var to: MeshPoint3D
}

private struct MeshFace {
    var i0: UInt32
    var i1: UInt32
    var i2: UInt32
    var i3: UInt32
    var w0: Float
    var w1: Float
    var w2: Float
    var w3: Float
}

/// Builds a CAMeshTransform that pulls backdrop samples inward near
/// the capsule edge — Telegram's generateGlassMesh parameters, on a
/// plain grid (their corner-wedge topology only avoids T-junctions
/// in a baked template; a dense grid + capsule clip reads the same
/// at dock-lens size).
private func makeGlassMesh(size: CGSize) -> NSObject? {
    guard let meshClass = BackdropSPI.meshClass,
          size.width > 1, size.height > 1 else { return nil }
    let selector = NSSelectorFromString(
        "meshTransformWithVertexCount:vertices:faceCount:faces:depthNormalization:")
    guard let object = meshClass as? NSObject,
          let method = object.method(for: selector) else { return nil }
    typealias Factory = @convention(c) (
        AnyObject, Selector, UInt, UnsafeMutableRawPointer,
        UInt, UnsafeMutableRawPointer, NSString) -> NSObject?
    let factory = unsafeBitCast(method, to: Factory.self)

    let width = size.width
    let height = size.height
    let radius = min(width, height) / 2
    let edgeDistance = min(12.0, radius)
    let magnitude: CGFloat = 20.0 // points, as in LegacyGlassView

    // Rounded-rect SDF (negative inside) and its gradient.
    func sdf(_ x: CGFloat, _ y: CGFloat) -> CGFloat {
        let qx = abs(x - width / 2) - (width / 2 - radius)
        let qy = abs(y - height / 2) - (height / 2 - radius)
        let ax = max(qx, 0), ay = max(qy, 0)
        return hypot(ax, ay) + min(max(qx, qy), 0) - radius
    }
    // Telegram's displacement bezier control points.
    func ease(_ t: CGFloat) -> CGFloat {
        // Cubic bezier (0.8161, 0.2050, 0.5807, 0.8730), solved by
        // Newton iteration on x, as in their bezierPoint.
        let x1: CGFloat = 0.816137566137566, y1: CGFloat = 0.20502645502645533
        let x2: CGFloat = 0.5806878306878306, y2: CGFloat = 0.873015873015873
        func calc(_ t: CGFloat, _ a1: CGFloat, _ a2: CGFloat) -> CGFloat {
            let a = 1 - 3 * a2 + 3 * a1
            let b = 3 * a2 - 6 * a1
            let c = 3 * a1
            return ((a * t + b) * t + c) * t
        }
        func slope(_ t: CGFloat, _ a1: CGFloat, _ a2: CGFloat) -> CGFloat {
            let a = 1 - 3 * a2 + 3 * a1
            let b = 3 * a2 - 6 * a1
            let c = 3 * a1
            return 3 * a * t * t + 2 * b * t + c
        }
        let x0 = t
        var t = t
        for _ in 0..<4 {
            let s = slope(t, x1, x2)
            if s == 0 { break }
            t -= (calc(t, x1, x2) - x0) / s
        }
        let value = calc(t, y1, y2)
        return value >= 0.997 ? 1 : value
    }

    let cols = 28
    let rows = 14
    // Mesh inset by -1pt so the warp clears the clip mask.
    let inset: CGFloat = -1
    var vertices: [MeshVertex] = []
    vertices.reserveCapacity((cols + 1) * (rows + 1))
    for row in 0...rows {
        for col in 0...cols {
            let u = CGFloat(col) / CGFloat(cols)
            let v = CGFloat(row) / CGFloat(rows)
            let mappedU = inset / width + u * (width - inset * 2) / width
            let mappedV = inset / height + v * (height - inset * 2) / height
            let worldX = inset + u * (width - inset * 2)
            let worldY = inset + v * (height - inset * 2)
            // Inward normal from the SDF gradient.
            let e: CGFloat = 0.5
            var nx = sdf(worldX + e, worldY) - sdf(worldX - e, worldY)
            var ny = sdf(worldX, worldY + e) - sdf(worldX, worldY - e)
            let length = hypot(nx, ny)
            if length > 0 { nx /= length; ny /= length }
            let distFromEdge = -sdf(worldX, worldY)
            let weight = max(0, min(1, 1 - distFromEdge / edgeDistance))
            var dx = -nx * weight
            var dy = -ny * weight
            let mag = hypot(dx, dy)
            if mag > 0 {
                let scale = ease(mag) / mag
                dx *= scale
                dy *= scale
            }
            // Edge boost near the silhouette (outerEdgeDistance 2).
            let edgeBand: CGFloat = 2
            let t = max(0, min(1, (edgeBand - max(0, distFromEdge)) / edgeBand))
            let boost = 1 + t * t * (3 - 2 * t) * 0.5
            let fromX = max(0, min(1, mappedU + dx * (magnitude / width) * boost))
            let fromY = max(0, min(1, mappedV + dy * (magnitude / height) * boost))
            vertices.append(MeshVertex(
                from: CGPoint(x: fromX, y: fromY),
                to: MeshPoint3D(x: mappedU, y: mappedV, z: 0)))
        }
    }
    var faces: [MeshFace] = []
    faces.reserveCapacity(cols * rows)
    for row in 0..<rows {
        for col in 0..<cols {
            let i0 = UInt32(row * (cols + 1) + col)
            faces.append(MeshFace(
                i0: i0, i1: i0 + 1,
                i2: i0 + UInt32(cols + 2), i3: i0 + UInt32(cols + 1),
                w0: 0, w1: 0, w2: 0, w3: 0))
        }
    }
    let vertexCount = vertices.count
    let faceCount = faces.count
    return vertices.withUnsafeMutableBufferPointer {
        (vertexBuffer) -> NSObject? in
        faces.withUnsafeMutableBufferPointer {
            (faceBuffer) -> NSObject? in
            guard let vertexBase = vertexBuffer.baseAddress,
                  let faceBase = faceBuffer.baseAddress else { return nil }
            return factory(meshClass, selector,
                           UInt(vertexCount),
                           UnsafeMutableRawPointer(vertexBase),
                           UInt(faceCount),
                           UnsafeMutableRawPointer(faceBase),
                           "none" as NSString)
        }
    }
}

/// The dock lens glass: a CABackdropLayer sampling everything under
/// it (feed, dock bar, icons) through Telegram's filter stack and
/// mesh warp, so content under the lens really bends/magnifies at
/// the edges instead of the layered simulation. Falls back to an
/// ultra-thin material view if any private piece is missing.
struct BackdropLens: UIViewRepresentable {
    static var isAvailable: Bool { BackdropSPI.isAvailable }

    func makeUIView(context: Context) -> LensUIView {
        LensUIView()
    }

    func updateUIView(_ view: LensUIView, context: Context) {
        view.setNeedsLayout()
    }
}

final class LensUIView: UIView {
    private var backdropLayer: CALayer?
    private var fallbackView: UIVisualEffectView?
    private var meshSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.cornerCurve = .continuous
        clipsToBounds = true

        guard let backdropClass = BackdropSPI.backdropClass,
              let blur = BackdropSPI.makeFilter("gaussianBlur") else {
            installFallback()
            return
        }
        let backdrop = backdropClass.init()
        // Telegram: setScale 1.0 + rasterizationScale 1.0.
        if backdrop.responds(to: NSSelectorFromString("setScale:")) {
            backdrop.setValue(NSNumber(value: 1.0), forKey: "scale")
        }
        backdrop.rasterizationScale = 1.0

        blur.setValue(NSNumber(value: 2.0), forKey: "inputRadius")
        blur.setValue(NSNumber(value: true), forKey: "inputNormalizeEdges")
        var filters: [Any] = []
        if let colorMatrix = BackdropSPI.makeFilter("colorMatrix") {
            // Telegram's LegacyGlassView matrix: contrast/saturation
            // lift so colours survive the blur instead of going grey.
            var matrix: [Float32] = [
                2.6705, -1.1087999, -0.1117, 0.0, 0.049999997,
                -0.3295, 1.8914, -0.111899994, 0.0, 0.049999997,
                -0.3297, -1.1084, 2.8881, 0.0, 0.049999997,
                0.0, 0.0, 0.0, 1.0, 0.0,
            ]
            colorMatrix.setValue(
                NSValue(bytes: &matrix,
                        objCType: "{CAColorMatrix=ffffffffffffffffffff}"),
                forKey: "inputColorMatrix")
            colorMatrix.setValue(NSNumber(value: true),
                                 forKey: "inputBackdropAware")
            filters.append(colorMatrix)
        }
        filters.append(blur)
        backdrop.filters = filters
        layer.addSublayer(backdrop)
        backdropLayer = backdrop
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func installFallback() {
        let view = UIVisualEffectView(
            effect: UIBlurEffect(style: .systemUltraThinMaterial))
        view.isUserInteractionEnabled = false
        addSubview(view)
        fallbackView = view
    }

    // No implicit animations on the backdrop layer (layout wraps it
    // in a disabled-actions transaction); SwiftUI drives the lens
    // frame/offset, the mesh is rebuilt on size change.

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        fallbackView?.frame = bounds
        guard let backdropLayer, bounds.width > 1, bounds.height > 1
        else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        if abs(meshSize.width - bounds.width) > 0.5
            || abs(meshSize.height - bounds.height) > 0.5 {
            meshSize = bounds.size
            if backdropLayer.responds(
                to: NSSelectorFromString("setMeshTransform:")),
               let mesh = makeGlassMesh(size: bounds.size) {
                backdropLayer.setValue(mesh, forKey: "meshTransform")
            }
        }
        CATransaction.commit()
    }
}
