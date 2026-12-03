import SwiftUI
import UIKit

// ===========================================================================
// The Waiting Room collection's art (1.1): the Roll Along ball, floor, pit and
// boundary with a soft, flowing, color-shifting glow, like the shimmer on a
// soap bubble or the Apple Intelligence edge glow.  Colors blend into each
// other with no hard edges, no shapes and no patterns.
//
//   • Ball: the classic red, with a bright iridescent sheen sweeping across
//     it and shifting color through a full cycle every 3.5 seconds, plus a
//     glossy highlight.
//   • Floor: the classic white with a few large, very soft patches of pale
//     color drifting slowly across it, like clouds.
//   • Pit and boundary: a glowing edge from a MeshGradient (`FoilMesh`), its
//     colors mixed about half with white so they read pearly and soft.
//
// NOT YET LOCKED.  The owner reviews this art before it is added to
// tools/cosmetic-calendar/locked_pieces.json.
//
// KEEPING IT CHEAP
//   • Ball: two gradients and an ellipse on a 36-point circle, 30 frames a
//     second.  No blur, no mesh.
//   • Floor: the soft patches are drawn ONCE, as small blurry images, and
//     kept; each frame only moves and fades them.  No blur and no gradient
//     is recomputed per frame, 15 frames a second.
//   • Pit and wall: nine mesh points each, drawn by the GPU, 15 frames a
//     second.  Blur only on the small pit rims and once on the wall's glow,
//     flattened with the rest of the wall into a single layer
//     (`drawingGroup`).
//   • Nothing animates when it is not shown or should hold still: under
//     Reduce Motion, on a frozen Shop or Locker tile, or while a list
//     scrolls, the clock stops and the colors hold still.
// ===========================================================================
enum FoilArt {
    /// The pit and wall glow's saturation: about half white (a full rainbow
    /// would be around 0.75).  Pearly and soft.
    static let pearl: Double = 0.36

    /// Seconds for the ball's sheen to go once round the color wheel.
    static let ballColorCycle: Double = 3.5
    /// Seconds for the ball's sheen to sweep once across the ball.
    static let ballSweep: Double = 2.6

    /// A color on the glow's wheel: `phase` turns of the color wheel.
    static func tint(_ phase: Double, saturation: Double, brightness: Double) -> Color {
        let h = phase - phase.rounded(.down)
        return Color(hue: h, saturation: saturation, brightness: brightness)
    }

    /// The nine points of the mesh at time `t`.  Corners stay put; the edge
    /// midpoints slide a little along their edge; the center wanders in a
    /// slow loop.  Every period is 20 to 40 seconds.
    static func meshPoints(_ t: Double) -> [SIMD2<Float>] {
        func wave(_ period: Double, _ phase: Double, _ amount: Double) -> Float {
            Float(amount * sin(t * 2 * .pi / period + phase))
        }
        return [
            [0, 0],                          [0.5 + wave(29, 0.0, 0.14), 0],                          [1, 0],
            [0, 0.5 + wave(23, 1.1, 0.14)],  [0.5 + wave(31, 2.0, 0.18), 0.5 + wave(37, 0.4, 0.18)], [1, 0.5 + wave(27, 2.6, 0.14)],
            [0, 1],                          [0.5 + wave(33, 3.3, 0.14), 1],                          [1, 1],
        ]
    }

    /// The nine colors at time `t`: blue, violet, pink, orange and cyan, as in
    /// the Apple Intelligence glow, each turning slowly round the color wheel
    /// (a full turn takes about 80 seconds).
    static func meshColors(_ t: Double, saturation: Double, brightness: Double) -> [Color] {
        let turn = t / 80
        // Starting hues: blue, violet, pink / cyan, (center) blue, orange /
        // violet, pink, cyan.
        let hues: [Double] = [0.60, 0.76, 0.90,
                              0.50, 0.66, 0.07,
                              0.78, 0.94, 0.52]
        return hues.map { tint($0 + turn, saturation: saturation, brightness: brightness) }
    }
}

/// The glow itself: one 3 × 3 MeshGradient at time `t`.
struct FoilMesh: View {
    let t: Double
    var saturation: Double = 0.65
    var brightness: Double = 1.0

    var body: some View {
        MeshGradient(width: 3, height: 3,
                     points: FoilArt.meshPoints(t),
                     colors: FoilArt.meshColors(t, saturation: saturation, brightness: brightness),
                     smoothsColors: true)
    }
}

/// The clock every Waiting Room piece shares: paused (time 0, colors still)
/// under Reduce Motion, on a frozen tile and while a list scrolls; a frozen
/// Shop tile shows its chosen moment.
private struct FoilClock<Content: View>: View {
    let framesPerSecond: Double
    @ViewBuilder let content: (Double) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cosmeticMotion) private var cosmeticMotion
    @Environment(\.cosmeticHeroTime) private var heroTime

    var body: some View {
        TimelineView(.animation(minimumInterval: cosmeticMotion.frameInterval(1.0 / framesPerSecond),
                                paused: reduceMotion || cosmeticMotion.isPaused(reduceMotion: reduceMotion))) { tl in
            content(heroTime ?? (reduceMotion ? 0.0 : tl.date.timeIntervalSinceReferenceDate))
        }
    }
}

// ---------------------------------------------------------------------------
// Ball: the classic red, clearly red, with a bright iridescent sheen that
// sweeps across it and shifts color continuously (a full cycle every 3.5
// seconds), and a glossy highlight.  `still` is the ball renderer's own
// Reduce Motion / frozen-tile rule: then the sheen rests across the middle.
// ---------------------------------------------------------------------------
struct WaitingRoomBall: View {
    let colors: [Color]
    let still: Bool
    let paused: Bool
    let frameInterval: Double?

    var body: some View {
        GeometryReader { geo in
            let d = min(geo.size.width, geo.size.height)
            TimelineView(.animation(minimumInterval: frameInterval, paused: paused || still)) { tl in
                let t = still ? 0 : tl.date.timeIntervalSinceReferenceDate
                // Where the sheen is: it enters at the top-left, leaves at the
                // bottom-right, and comes round again.  It is off the ball at
                // both ends, so the restart is never seen.  Held across the
                // middle when still.
                let progress = still ? 0.5 : (t / FoilArt.ballSweep).truncatingRemainder(dividingBy: 1)
                let along = -0.45 + 1.9 * progress
                let hue = still ? 0.0 : t / FoilArt.ballColorCycle
                ZStack {
                    // The red ball, as red as the classic one.
                    Circle().fill(RadialGradient(colors: colors,
                                                 center: UnitPoint(x: 0.32, y: 0.30),
                                                 startRadius: 0, endRadius: d * 0.62))
                    // The sheen: a diagonal band of shifting color, bright in
                    // the middle and fading to nothing at both sides.
                    Circle().fill(LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: FoilArt.tint(hue, saturation: 0.55, brightness: 1).opacity(0.75), location: 0.40),
                            .init(color: FoilArt.tint(hue + 0.18, saturation: 0.45, brightness: 1).opacity(0.85), location: 0.50),
                            .init(color: FoilArt.tint(hue + 0.36, saturation: 0.55, brightness: 1).opacity(0.75), location: 0.60),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: UnitPoint(x: along - 0.38, y: along - 0.38),
                        endPoint: UnitPoint(x: along + 0.38, y: along + 0.38)))
                        .blendMode(.screen)
                    // Shade toward the rim, so it stays round.
                    Circle().fill(RadialGradient(
                        stops: [.init(color: .clear, location: 0.62),
                                .init(color: .black.opacity(0.38), location: 1.0)],
                        center: .center, startRadius: 0, endRadius: d * 0.5))
                    // The glossy highlight.
                    Ellipse()
                        .fill(RadialGradient(colors: [.white.opacity(0.95), .white.opacity(0)],
                                             center: .center, startRadius: 0, endRadius: d * 0.18))
                        .frame(width: d * 0.42, height: d * 0.28)
                        .offset(x: -d * 0.16, y: -d * 0.24)
                }
                .frame(width: d, height: d)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

// ---------------------------------------------------------------------------
// Floor: the classic white with a few large, very soft patches of pale
// iridescent color drifting slowly across it, like clouds.  Pale enough that
// holes and coins stay just as easy to see; strong enough to notice within
// a few seconds.
//
// Cheap: each patch is a small blurry image drawn ONCE (`FloorCloud.image`)
// and kept.  Each frame only moves it and changes its opacity.
// ---------------------------------------------------------------------------
enum FloorCloud {
    /// The patches: a pale hue, where it drifts around (fractions of the
    /// floor), how far, how fast (seconds per loop) and how large (fraction
    /// of the floor's width).
    struct Patch {
        let hue: Double
        let home: CGPoint
        let reach: CGSize
        let period: Double
        let phase: Double
        let size: CGFloat
    }

    static let patches: [Patch] = [
        Patch(hue: 0.58, home: CGPoint(x: 0.25, y: 0.22), reach: CGSize(width: 0.30, height: 0.12), period: 22, phase: 0.0, size: 1.05),
        Patch(hue: 0.82, home: CGPoint(x: 0.75, y: 0.40), reach: CGSize(width: 0.28, height: 0.14), period: 26, phase: 1.7, size: 1.15),
        Patch(hue: 0.08, home: CGPoint(x: 0.30, y: 0.65), reach: CGSize(width: 0.32, height: 0.12), period: 24, phase: 3.1, size: 1.00),
        Patch(hue: 0.48, home: CGPoint(x: 0.70, y: 0.85), reach: CGSize(width: 0.26, height: 0.10), period: 28, phase: 4.4, size: 1.10),
    ]

    /// Drawn once per hue and kept: a soft round patch, full color at the
    /// center fading smoothly to nothing at the edge.  Small (96 × 96); it is
    /// scaled up, and scaling only makes it softer.
    @MainActor private static var cache: [Double: UIImage] = [:]

    @MainActor static func image(hue: Double) -> UIImage {
        if let cached = cache[hue] { return cached }
        let side: CGFloat = 96
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        let color = UIColor(hue: CGFloat(hue), saturation: 0.40, brightness: 1, alpha: 1)
        let img = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { rc in
            let colors = [color.withAlphaComponent(1).cgColor,
                          color.withAlphaComponent(0.55).cgColor,
                          color.withAlphaComponent(0.18).cgColor,
                          color.withAlphaComponent(0).cgColor] as CFArray
            let locations: [CGFloat] = [0, 0.35, 0.68, 1]
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                            colors: colors, locations: locations) else { return }
            let c = CGPoint(x: side / 2, y: side / 2)
            rc.cgContext.drawRadialGradient(gradient, startCenter: c, startRadius: 0,
                                            endCenter: c, endRadius: side / 2, options: [])
        }
        cache[hue] = img
        return img
    }
}

struct WaitingRoomFloorOverlay: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            FoilClock(framesPerSecond: 15) { t in
                ZStack {
                    ForEach(Array(FloorCloud.patches.enumerated()), id: \.offset) { _, patch in
                        let a = t * 2 * .pi / patch.period + patch.phase
                        let x = (patch.home.x + patch.reach.width * CGFloat(sin(a))) * w
                        let y = (patch.home.y + patch.reach.height * CGFloat(sin(a * 0.7 + 1.3))) * h
                        // Each patch brightens and fades a little as it drifts.
                        let level = 0.24 + 0.08 * sin(a * 1.3 + 0.5)
                        let side = patch.size * w
                        Image(uiImage: FloorCloud.image(hue: patch.hue))
                            .resizable()
                            .interpolation(.medium)
                            .frame(width: side, height: side * 0.8)
                            .position(x: x, y: y)
                            .opacity(level)
                    }
                }
                .frame(width: w, height: h)
            }
        }
        .allowsHitTesting(false)
    }
}

// ---------------------------------------------------------------------------
// Pit: the classic black pit with a thin glowing rim that slowly shifts
// color, like the Apple Intelligence border.  Drawn over the pit's own
// rectangle.
// ---------------------------------------------------------------------------
struct WaitingRoomPitOverlay: View {
    var body: some View {
        FoilClock(framesPerSecond: 15) { t in
            ZStack {
                // The soft glow just inside the rim.  Saturation about half
                // of a full rainbow: the colors are mixed with white, pearly.
                FoilMesh(t: t, saturation: FoilArt.pearl)
                    .mask(Rectangle().strokeBorder(lineWidth: 5).blur(radius: 3))
                    .opacity(0.55)
                // The thin bright rim.
                FoilMesh(t: t, saturation: FoilArt.pearl)
                    .mask(Rectangle().strokeBorder(lineWidth: 1.5))
            }
        }
        .allowsHitTesting(false)
    }
}

// ---------------------------------------------------------------------------
// Boundary: the same glowing, color-shifting edge, like the Apple
// Intelligence glow around the screen: a thin bright line, and a soft glow
// falling inward from it.
// ---------------------------------------------------------------------------
struct WaitingRoomBoundaryOverlay: View {
    let cornerRadius: CGFloat

    private func ring(_ inset: CGFloat) -> some InsettableShape {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).inset(by: inset)
    }

    var body: some View {
        FoilClock(framesPerSecond: 15) { t in
            ZStack {
                FoilMesh(t: t, saturation: FoilArt.pearl)
                    .mask(ring(2).stroke(lineWidth: 14).blur(radius: 8))
                    .opacity(0.60)
                FoilMesh(t: t, saturation: FoilArt.pearl)
                    .mask(ring(2).stroke(lineWidth: 3))
            }
            // One flattened layer: the masks and the blur render together.
            .drawingGroup()
        }
        .allowsHitTesting(false)
    }
}

#if DEBUG
/// Debug builds only (Settings > Debug > End room > "Waiting Room art"): the
/// four pieces large, for the owner to review before they are locked.
struct WaitingRoomArtPreview: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Waiting Room — for review, not locked")
                    .font(.system(.title3, design: .rounded).weight(.bold))
                    .foregroundStyle(.white)
                piece("Ball") {
                    BallSkinView(skin: .waitingRoom, diameter: 160)
                        .frame(width: 160, height: 160)
                        .frame(maxWidth: .infinity)
                }
                piece("Floor, with the ball and a coin-sized dot") {
                    ZStack {
                        Floor.waitingRoom.color
                        WaitingRoomFloorOverlay()
                        HStack(spacing: 40) {
                            BallSkinView(skin: .waitingRoom, diameter: 36).frame(width: 36, height: 36)
                            Circle().fill(Color(red: 1.0, green: 0.80, blue: 0.20)).frame(width: 18, height: 18)
                        }
                    }
                    .frame(height: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
                piece("Pit, on the floor") {
                    ZStack {
                        Floor.waitingRoom.color
                        WaitingRoomFloorOverlay()
                        ZStack {
                            Pit.waitingRoom.color
                            WaitingRoomPitOverlay()
                        }
                        .frame(width: 220, height: 60)
                    }
                    .frame(height: 160)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
                piece("Boundary") {
                    ZStack {
                        Floor.waitingRoom.color
                        RoundedRectangle(cornerRadius: 30, style: .continuous)
                            .strokeBorder(Boundary.waitingRoom.color, lineWidth: 4)
                        WaitingRoomBoundaryOverlay(cornerRadius: 30)
                    }
                    .frame(height: 220)
                }
                Text("Turn on Reduce Motion to see the still version.")
                    .font(.system(.caption, design: .rounded))
                    .foregroundStyle(Color(white: 0.55))
                Button("Close") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
            }
            .padding(20)
        }
        .background(Color(white: 0.08).ignoresSafeArea())
    }

    private func piece<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .foregroundStyle(Color(white: 0.8))
            content()
        }
    }
}
#endif
