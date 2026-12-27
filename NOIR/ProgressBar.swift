import SwiftUI

/// A buffered span of the video, in absolute seconds.
struct BufferedRange: Equatable {
    var start: Double
    var end: Double
}

/// `1:05`, `1:02:03`. Negative values clamp to `0:00`.
/// Port of fmtProgressTime (progress.dart), in seconds.
func fmtProgressTime(_ seconds: Double) -> String {
    let total = max(0, Int(seconds))
    let h = total / 3600, m = (total % 3600) / 60, s = total % 60
    let mm = h > 0 ? String(format: "%02d", m) : "\(m)"
    return "\(h > 0 ? "\(h):" : "")\(mm):\(String(format: "%02d", s))"
}

/// NOIR progress bar: smooth interpolated position, buffered ranges,
/// drag scrubbing with a preview label, tap to seek. Port of
/// NoirProgressBar (progress.dart).
///
/// Pure value view — it knows nothing about AVPlayer. A zero/negative
/// `duration` means "unknown": the bar is disabled and labels read
/// `--:--`. `onSeek` is called once, on tap or drag release, with the
/// clamped target in seconds; nil disables seeking.
struct ProgressBar: View {
    var position: Double
    var duration: Double
    var buffered: [BufferedRange] = []
    /// While playing (and not buffering) the displayed position is
    /// interpolated between the coarse position updates, so the bar
    /// glides instead of stepping or sitting at 0.
    var isPlaying = false
    var isBuffering = false
    var playbackSpeed = 1.0
    var onSeek: ((Double) -> Void)?
    var labelFontSize: Double = 11

    // Interpolation base: displayed = basePos + (now - baseDate) * speed,
    // rebased whenever the reported position jumps (seek, stall
    // recovery) or playback state changes.
    @State private var basePos = 0.0
    @State private var baseDate = Date()
    /// Non-nil while the finger is down; drag state always wins over
    /// interpolation and over incoming position updates.
    @State private var dragFraction: Double?
    /// Seek target awaiting player confirmation. Until the reported
    /// position lands near it (or a timeout), stale pre-seek updates
    /// must not move the bar: that was the snap-back-then-jump bug.
    @State private var pendingTarget: Double?
    @State private var pendingSince: Date?

    // N.red is appearance-independent (theme.dart signal red).
    private static var red: Color { N.red }

    private var known: Bool { duration > 0 }
    private var canSeek: Bool { known && onSeek != nil }
    private var interpolating: Bool {
        isPlaying && !isBuffering && known && dragFraction == nil
    }

    private func predicted(now: Date) -> Double {
        if !isPlaying || isBuffering { return position }
        var pos = basePos + now.timeIntervalSince(baseDate) * playbackSpeed
        // Never run far ahead of the last reported position: if updates
        // stop (frozen stream), the bar stalls near reality instead of
        // gliding to the end on its own.
        let cap = position + 2.0 * playbackSpeed
        if pos > cap { pos = cap }
        if pos < 0 { pos = 0 }
        if known && pos > duration { pos = duration }
        return pos
    }

    private func displayPos(now: Date) -> Double {
        if !known { return 0 }
        if let dragFraction { return duration * dragFraction }
        if let pendingTarget {
            // Sit at the drop point (gliding forward if playing) until
            // the player confirms; never snap back to pre-seek.
            if !isPlaying || isBuffering { return pendingTarget }
            let dt = (pendingSince.map { now.timeIntervalSince($0) } ?? 0) * playbackSpeed
            return min(pendingTarget + dt, duration)
        }
        return interpolating ? predicted(now: now) : position
    }

    private func seekToFraction(_ fraction: Double) {
        guard canSeek else { return }
        let target = duration * min(max(fraction, 0), 1)
        // Rebase + mark pending so the bar sits at the target while the
        // player catches up, instead of snapping back on stale updates.
        pendingTarget = target
        pendingSince = Date()
        basePos = target
        baseDate = Date()
        onSeek?(target)
    }

    private func positionChanged(_ new: Double) {
        let now = Date()
        if let pendingTarget {
            let confirmed = abs(new - pendingTarget) <= 1.5
            let expired = pendingSince.map { now.timeIntervalSince($0) > 5 } ?? false
            if confirmed || expired {
                self.pendingTarget = nil
                pendingSince = nil
                basePos = new
                baseDate = now
            }
            // While pending, ignore stale positions entirely.
            return
        }
        if abs(new - predicted(now: now)) > 0.7 {
            basePos = new
            baseDate = now
        }
    }

    private func rebase() {
        basePos = position
        baseDate = Date()
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0,
                                 paused: !interpolating && pendingTarget == nil)) { context in
            content(now: context.date)
        }
        .onAppear { rebase() }
        .onChange(of: position) { positionChanged($0) }
        .onChange(of: isPlaying) { _ in rebase() }
        .onChange(of: isBuffering) { _ in rebase() }
        .onChange(of: playbackSpeed) { _ in rebase() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Video progress")
        .accessibilityValue(known
            ? "\(fmtProgressTime(displayPos(now: Date()))) of \(fmtProgressTime(duration))"
            : "Unknown duration")
        .accessibilityAdjustableAction { direction in
            guard canSeek else { return }
            let display = displayPos(now: Date())
            switch direction {
            case .increment: seekToFraction((display + 10) / duration)
            case .decrement: seekToFraction((display - 10) / duration)
            @unknown default: break
            }
        }
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        let display = displayPos(now: now)
        let remaining = known ? duration - display : 0
        let labelSize = min(N.scaledSize(CGFloat(labelFontSize)), CGFloat(labelFontSize) * 1.4)
        let labelStyle = Font.system(size: labelSize, weight: .medium).monospacedDigit()
        VStack(spacing: 0) {
            GeometryReader { geo in
                let width = geo.size.width
                let fraction = known ? min(max(display / duration, 0), 1) : 0.0
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in
                        paint(ctx: &ctx, size: size, fraction: fraction)
                    }
                    if dragFraction != nil && known {
                        // Bubble centered on the thumb, clamped inside.
                        Text(fmtProgressTime(display))
                            .font(.system(size: labelFontSize, weight: .semibold).monospacedDigit())
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.75))
                            .clipShape(Capsule())
                            .frame(width: 60)
                            .offset(x: min(max(Self.thumbX(fraction: fraction,
                                                           width: width) - 30, 0),
                                           max(width - 60, 0)),
                                    y: -10)
                    }
                }
                .frame(width: width, height: 44) // full touch target, track centered
                .contentShape(Rectangle())
                .gesture(scrubGesture(width: width))
            }
            .frame(height: 44)
            HStack {
                Text(known ? fmtProgressTime(display) : "--:--")
                Spacer()
                Text(known ? "-\(fmtProgressTime(max(remaining, 0)))" : "--:--")
            }
            .font(labelStyle)
            .foregroundColor(.white.opacity(0.7))
        }
    }

    /// Track is inset by the thumb radius at both ends, so the
    /// thumb is fully visible at 0% and 100% (it was half-clipped
    /// at the left edge). Fraction <-> x mapping uses the inset
    /// track everywhere: paint, gesture and bubble agree.
    private static let trackInset: CGFloat = 8
    private static func thumbX(fraction: Double, width: CGFloat) -> CGFloat {
        trackInset + CGFloat(min(max(fraction, 0), 1))
            * max(width - trackInset * 2, 0)
    }
    private static func fraction(x: CGFloat, width: CGFloat) -> Double {
        let usable = max(width - trackInset * 2, 1)
        return min(max(Double((x - trackInset) / usable), 0), 1)
    }

    private func scrubGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard canSeek, width > 0 else { return }
                dragFraction = Self.fraction(x: value.location.x, width: width)
            }
            .onEnded { value in
                guard canSeek, width > 0 else { dragFraction = nil; return }
                // Tap and drag release both seek once, here.
                let f = Self.fraction(x: value.location.x, width: width)
                dragFraction = nil
                seekToFraction(f)
            }
    }

    private func paint(ctx: inout GraphicsContext, size: CGSize, fraction: Double) {
        // Native iOS scrubber: thin track that does NOT expand or
        // turn white while scrubbing; thumb grows only slightly.
        let dragging = dragFraction != nil
        let trackH: CGFloat = 3
        let cy = size.height / 2
        func span(_ from: Double, _ to: Double) -> Path {
            let x0 = Self.thumbX(fraction: from, width: size.width)
            let x1 = Self.thumbX(fraction: to, width: size.width)
            return Path(roundedRect: CGRect(x: x0, y: cy - trackH / 2,
                                            width: max(x1 - x0, 0),
                                            height: trackH),
                        cornerRadius: trackH / 2)
        }
        ctx.fill(span(0, 1), with: .color(.white.opacity(0.24))) // white24
        if known {
            for r in buffered {
                let start = min(max(r.start / duration, 0), 1)
                let end = min(max(r.end / duration, 0), 1)
                if end > start {
                    ctx.fill(span(start, end), with: .color(.white.opacity(0.38))) // white38
                }
            }
        }
        if fraction > 0 {
            ctx.fill(span(0, fraction),
                     with: .color(known ? Self.red : .white.opacity(0.38)))
        }
        let thumbX = Self.thumbX(fraction: fraction, width: size.width)
        let thumbR: CGFloat = dragging ? 7.5 : 6
        let thumb = Path(ellipseIn: CGRect(x: thumbX - thumbR, y: cy - thumbR,
                                           width: thumbR * 2, height: thumbR * 2))
        ctx.fill(thumb, with: .color(known ? Self.red : .white.opacity(0.38)))
    }
}
