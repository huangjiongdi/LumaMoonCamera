import Foundation
import CoreGraphics

/// A circular light source (the moon) located inside one frame.
struct MoonDisc: Equatable {
    var center: CGPoint
    var radius: CGFloat
    var area: Int
}

/// Circular-source registration for the three moon frames.
///
/// A generic translational registration only matches gradients; a round light source is better
/// matched by its centre and its radius, which also absorbs the small framing drift and the tiny
/// focal breathing between the three captures. Everything here is pure geometry so it can be
/// unit tested without a camera.
enum MoonDiscAlignment {
    /// Kåsa algebraic circle fit. `points` are boundary samples, so a partially lit or gibbous disc
    /// still fits as long as the visible arc covers enough of the circumference.
    static func fit(points: [CGPoint]) -> MoonDisc? {
        guard points.count >= 8 else { return nil }
        let count = Double(points.count)
        let meanX = points.reduce(0) { $0 + Double($1.x) } / count
        let meanY = points.reduce(0) { $0 + Double($1.y) } / count

        var suu = 0.0, svv = 0.0, suv = 0.0
        var suuu = 0.0, svvv = 0.0, suvv = 0.0, svuu = 0.0
        for point in points {
            let u = Double(point.x) - meanX
            let v = Double(point.y) - meanY
            suu += u * u
            svv += v * v
            suv += u * v
            suuu += u * u * u
            svvv += v * v * v
            suvv += u * v * v
            svuu += v * u * u
        }
        let determinant = suu * svv - suv * suv
        guard abs(determinant) > 1e-9 else { return nil }
        let rhsU = 0.5 * (suuu + suvv)
        let rhsV = 0.5 * (svvv + svuu)
        let offsetX = (rhsU * svv - rhsV * suv) / determinant
        let offsetY = (rhsV * suu - rhsU * suv) / determinant
        let center = CGPoint(x: meanX + offsetX, y: meanY + offsetY)
        let radii = points.map { hypot(Double($0.x - center.x), Double($0.y - center.y)) }
        let radius = radii.reduce(0, +) / count
        guard radius.isFinite, radius > 0.5 else { return nil }

        // Reject degenerate ellipses: a blurry blob or a crescent-only fit would otherwise drag the
        // registration off the real disc.
        let spread = (radii.map { abs($0 - radius) }.reduce(0, +) / count) / radius
        guard spread < 0.28 else { return nil }
        return MoonDisc(center: center, radius: CGFloat(radius), area: points.count)
    }

    /// Maps `floating` onto `base`: `p' = (p - floatingCenter) * scale + baseCenter`.
    /// Returns nil when the discs are implausible for the same exposure (a 3× radius difference can
    /// only come from a mis-detection, not from handheld drift).
    static func registration(base: MoonDisc, floating: MoonDisc) -> CGAffineTransform? {
        guard floating.radius > 0.5, base.radius > 0.5 else { return nil }
        let scale = base.radius / floating.radius
        guard scale.isFinite, scale > 0.7, scale < 1.45 else { return nil }
        let dx = base.center.x - floating.center.x * scale
        let dy = base.center.y - floating.center.y * scale
        guard dx.isFinite, dy.isFinite else { return nil }
        guard abs(dx) < base.radius * 4, abs(dy) < base.radius * 4 else { return nil }
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: dx, ty: dy)
    }
}
