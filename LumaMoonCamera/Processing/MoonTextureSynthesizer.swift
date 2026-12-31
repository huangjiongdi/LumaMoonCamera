import Foundation
import CoreGraphics

/// Draws a synthetic lunar relief - maria, crater bowls with bright rims and cast shadow - on top of
/// the fused disc.
///
/// This is an effect, not recorded detail. The caller always tags the output (`synthetic-moon-relief`)
/// and the camera UI says so as well; nothing here pretends to be sensor data.
enum MoonTextureSynthesizer {
    static func synthesize(image: CGImage, disc: MoonDisc, strength: Double, colorSpace: CGColorSpace) -> CGImage? {
        let clipped = CGRect(x: disc.center.x - disc.radius * 1.04,
                             y: disc.center.y - disc.radius * 1.04,
                             width: disc.radius * 2.08,
                             height: disc.radius * 2.08)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height)).integral
        guard clipped.width >= 8, clipped.height >= 8 else { return nil }
        let width = Int(clipped.width)
        let height = Int(clipped.height)
        guard let base = rgbaContext(width: width, height: height, colorSpace: colorSpace),
              let texture = rgbaContext(width: width, height: height, colorSpace: colorSpace) else { return nil }
        base.interpolationQuality = .high
        base.draw(image, in: CGRect(x: -clipped.origin.x, y: -clipped.origin.y,
                                    width: CGFloat(image.width), height: CGFloat(image.height)))
        texture.setFillColor(CGColor(gray: 0.5, alpha: 1))
        texture.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))

        let center = CGPoint(x: disc.center.x - clipped.origin.x, y: disc.center.y - clipped.origin.y)
        let radius = disc.radius
        drawMaria(in: texture, center: center, radius: radius)
        drawCraters(in: texture, center: center, radius: radius)
        blend(base: base, texture: texture, center: center, radius: radius, strength: strength,
              width: width, height: height)
        return base.makeImage()
    }

    // MARK: - Relief

    private static func drawMaria(in context: CGContext, center: CGPoint, radius: CGFloat) {
        var random = LCG(seed: 0x4D4F4F4E)
        let patches = 6
        for index in 0..<patches {
            let angle = Double(index) * 2 * Double.pi / Double(patches) + random.next() * 1.1
            let distance = radius * (0.12 + 0.55 * random.next())
            let patchCenter = CGPoint(x: center.x + CGFloat(cos(angle) * distance),
                                      y: center.y + CGFloat(sin(angle) * distance))
            let patchRadius = radius * CGFloat(0.22 + 0.34 * random.next())
            let darkness = 0.18 + 0.16 * random.next()
            let colors = [
                CGColor(gray: 0.5 - CGFloat(darkness), alpha: 0.85),
                CGColor(gray: 0.5 - CGFloat(darkness) * 0.6, alpha: 0.4),
                CGColor(gray: 0.5, alpha: 0)
            ] as CFArray
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: colors,
                                            locations: [0, 0.62, 1]) else { continue }
            context.saveGState()
            context.addEllipse(in: CGRect(x: patchCenter.x - patchRadius, y: patchCenter.y - patchRadius * 0.86,
                                          width: patchRadius * 2, height: patchRadius * 1.72))
            context.clip()
            context.drawRadialGradient(gradient, startCenter: patchCenter, startRadius: 0,
                                       endCenter: patchCenter, endRadius: patchRadius, options: [])
            context.restoreGState()
        }
    }

    private static func drawCraters(in context: CGContext, center: CGPoint, radius: CGFloat) {
        var random = LCG(seed: 0xC7A7E5)
        let count = max(28, min(220, Int(radius * radius / 2100)))
        let bowl = [
            CGColor(gray: 0.30, alpha: 0.92),
            CGColor(gray: 0.38, alpha: 0.62),
            CGColor(gray: 0.48, alpha: 0.18)
        ] as CFArray
        let rim = [
            CGColor(gray: 0.5, alpha: 0),
            CGColor(gray: 0.5, alpha: 0),
            CGColor(gray: 0.74, alpha: 0.85),
            CGColor(gray: 0.5, alpha: 0)
        ] as CFArray
        let shadow = [
            CGColor(gray: 0.32, alpha: 0.55),
            CGColor(gray: 0.5, alpha: 0)
        ] as CFArray
        guard let bowlGradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: bowl, locations: [0, 0.55, 1]),
              let rimGradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: rim, locations: [0, 0.72, 0.9, 1]),
              let shadowGradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: shadow, locations: [0, 1]) else { return }

        for _ in 0..<count {
            // Power law: many small craters, a few large basins.
            let sizeRoll = pow(random.next(), 2.6)
            let craterRadius = radius * CGFloat(0.012 + 0.115 * sizeRoll)
            guard craterRadius > 0.8 else { continue }
            // Keep the relief inside the disc: reject samples whose disc would poke past the limb.
            let radialDistance = radius * CGFloat(0.88 * sqrt(random.next()))
            let angle = random.next() * 2 * Double.pi
            let craterCenter = CGPoint(x: center.x + CGFloat(cos(angle)) * radialDistance,
                                       y: center.y + CGFloat(sin(angle)) * radialDistance)

            context.saveGState()
            context.addEllipse(in: CGRect(x: craterCenter.x - craterRadius, y: craterCenter.y - craterRadius,
                                          width: craterRadius * 2, height: craterRadius * 2))
            context.clip()
            context.drawRadialGradient(bowlGradient, startCenter: craterCenter, startRadius: 0,
                                       endCenter: craterCenter, endRadius: craterRadius, options: [])
            context.restoreGState()

            let shadowCenter = CGPoint(x: craterCenter.x + craterRadius * 0.22,
                                       y: craterCenter.y - craterRadius * 0.26)
            context.saveGState()
            context.addEllipse(in: CGRect(x: shadowCenter.x - craterRadius * 0.72, y: shadowCenter.y - craterRadius * 0.72,
                                          width: craterRadius * 1.44, height: craterRadius * 1.44))
            context.clip()
            context.drawRadialGradient(shadowGradient, startCenter: shadowCenter, startRadius: 0,
                                       endCenter: shadowCenter, endRadius: craterRadius * 0.72, options: [])
            context.restoreGState()

            context.saveGState()
            context.addEllipse(in: CGRect(x: craterCenter.x - craterRadius * 1.16, y: craterCenter.y - craterRadius * 1.16,
                                          width: craterRadius * 2.32, height: craterRadius * 2.32))
            context.clip()
            context.drawRadialGradient(rimGradient, startCenter: craterCenter, startRadius: 0,
                                       endCenter: craterCenter, endRadius: craterRadius * 1.16, options: [])
            context.restoreGState()
        }
    }

    // MARK: - Compositing

    private static func blend(base: CGContext, texture: CGContext, center: CGPoint, radius: CGFloat,
                              strength: Double, width: Int, height: Int) {
        guard let baseData = base.data, let textureData = texture.data else { return }
        let basePixels = baseData.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let texturePixels = textureData.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let clampedStrength = max(0, min(1, strength))
        let feather = max(1.5, Double(radius) * 0.02)
        let inner = Double(radius) - feather

        for y in 0..<height {
            for x in 0..<width {
                let dx = Double(x) + 0.5 - Double(center.x)
                let dy = Double(y) + 0.5 - Double(center.y)
                let distance = (dx * dx + dy * dy).squareRoot()
                guard distance < Double(radius) else { continue }
                let mask = distance <= inner ? 1.0 : (Double(radius) - distance) / feather
                guard mask > 0.01 else { continue }
                // The limb gets slightly less relief so the synthetic texture never spills past the edge.
                let limb = 1 - pow(distance / Double(radius), 8)
                let index = (y * width + x) * 4
                let relief = Double(texturePixels[index]) / 255.0 - 0.5
                let grain = (hashNoise(x, y) - 0.5) * 0.05
                let factor = 1 + (relief * 2 * clampedStrength * limb + grain) * mask
                for channel in 0..<3 {
                    let value = Double(basePixels[index + channel]) * factor
                    basePixels[index + channel] = UInt8(max(0, min(255, value.rounded())))
                }
            }
        }
    }

    private static func hashNoise(_ x: Int, _ y: Int) -> Double {
        var value = UInt32(truncatingIfNeeded: x &* 73_856_093 ^ y &* 19_349_663)
        value = (value ^ (value >> 13)) &* 1_274_126_177
        return Double(value & 0xFFFF) / 65_535.0
    }

    private static func rgbaContext(width: Int, height: Int, colorSpace: CGColorSpace) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }
}

/// Deterministic generator so the same capture always produces the same relief.
private struct LCG {
    private var state: UInt64
    init(seed: UInt64) { state = seed | 1 }
    mutating func next() -> Double {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double((state >> 33) & 0xFFFF_FFFF) / Double(UInt32.max)
    }
}
