import Foundation
import CoreGraphics
import ImageIO

/// 内置月面贴图（满月，1024×1024，圆盘外透明）。
///
/// 只有一张满月纹理，其余七个相位在运行时用几何明暗界线合成：
/// 月相本来就是球面被定向照亮的投影，这样任意日期、任意识别结果都能得到精确对应的形状，
/// 不会出现「库里的相位和今天对不上」的问题。
enum MoonPhaseLibrary {
    static let textureName = "moonDisc"

    private static var cache: (pixels: [UInt8], size: Int)?
    private static let lock = NSLock()

    /// RGBA 像素，行 0 = 底部（与 CGContext 的位图方向一致），边长 1024。
    static func disc() -> (pixels: [UInt8], size: Int)? {
        lock.lock()
        defer { lock.unlock() }
        if let cache { return cache }
        guard let image = loadTexture() else { return nil }
        let size = 1024
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: size, height: size,
                                      bitsPerComponent: 8, bytesPerRow: size * 4,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        let source = data.bindMemory(to: UInt8.self, capacity: size * size * 4)
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        pixels.withUnsafeMutableBufferPointer { destination in
            guard let base = destination.baseAddress else { return }
            base.update(from: source, count: size * size * 4)
        }
        cache = (pixels, size)
        return cache
    }

    static var isAvailable: Bool { disc() != nil }

    private static func loadTexture() -> CGImage? {
        let bundle = Bundle.main
        let candidates = [
            bundle.url(forResource: textureName, withExtension: "png"),
            bundle.url(forResource: textureName, withExtension: "png", subdirectory: "Moon"),
            bundle.url(forResource: textureName, withExtension: "png", subdirectory: "Resources/Moon")
        ].compactMap { $0 }
        for url in candidates {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            return image
        }
        return nil
    }
}

/// 把内置月面纹理按目标相位贴到已经识别出来的圆盘上。
enum MoonPhaseRenderer {
    /// 纹理参与混合的默认强度：v11.0 从 0.82 抬到 0.90，
    /// 配合下面的对比拉伸，环形山才真正看得见（0.82 在手机上还是一张奶油盘）。
    static let defaultStrength: Double = 0.90

    @discardableResult
    static func apply(base: CGContext,
                      center: CGPoint,
                      radius: CGFloat,
                      state: MoonPhaseState,
                      strength: Double = MoonPhaseRenderer.defaultStrength,
                      width: Int,
                      height: Int) -> Bool {
        guard radius >= 8, width > 0, height > 0,
              let texture = MoonPhaseLibrary.disc(),
              let baseData = base.data else { return false }
        let basePixels = baseData.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let texturePixels = texture.pixels
        let textureSize = texture.size

        let clampedStrength = max(0, min(1, strength))
        let feather = max(1.5, Double(radius) * 0.025)
        let inner = Double(radius) - feather
        let limit = Double(radius)

        for y in 0..<height {
            let dy = (Double(y) + 0.5 - Double(center.y)) / limit
            guard abs(dy) <= 1 else { continue }
            for x in 0..<width {
                let dx = (Double(x) + 0.5 - Double(center.x)) / limit
                let r2 = dx * dx + dy * dy
                guard r2 < 1 else { continue }
                let distance = r2.squareRoot()
                let mask = distance <= inner ? 1.0 : max(0, (limit - distance * limit) / feather)
                guard mask > 0.01 else { continue }

                // 相位：waxing 亮面在右，waning 镜像。几何与单元测试共用同一套公式。
                let lit = MoonPhaseMath.isLit(dx: dx, dy: dy,
                                              illuminatedFraction: state.illuminatedFraction,
                                              waxing: state.waxing)

                // 纹理采样：圆盘占满贴图，中心 0.5，半径 0.5。
                let u = 0.5 + dx * 0.5
                let v = 0.5 + dy * 0.5
                let tx = min(textureSize - 1, max(0, Int(u * Double(textureSize))))
                let ty = min(textureSize - 1, max(0, Int(v * Double(textureSize))))
                let texIndex = (ty * textureSize + tx) * 4
                // 贴图是预乘 alpha：圆盘边缘自然变暗，正好当边缘羽化用。
                let texValue = Double(texturePixels[texIndex]) / 255.0
                // 对比拉伸：把月面的亮部/月海冬冬拉出层次，环形山的边缘才立得住。
                // 0.14 以下是月海阴影、0.80 以上是高地亮面，线性压到 0…1 再轻微提亮中间调。
                let shaped = min(1, max(0, (texValue - 0.14) / 0.66))
                let relief = pow(shaped, 0.82)

                let index = (y * width + x) * 4
                let r = Double(basePixels[index])
                let g = Double(basePixels[index + 1])
                let b = Double(basePixels[index + 2])
                let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
                guard luminance > 2 else { continue }

                let limb = 0.84 + 0.16 * (1 - r2).squareRoot()
                let target = (46 + 209 * relief * limb) * (lit ? 1.0 : 0.10)
                let alpha = mask * clampedStrength
                let mixed = luminance * (1 - alpha) + target * alpha
                let scale = mixed / luminance
                basePixels[index] = clampByte(r * scale)
                basePixels[index + 1] = clampByte(g * scale)
                basePixels[index + 2] = clampByte(b * scale)
            }
        }
        return true
    }

    private static func clampByte(_ value: Double) -> UInt8 {
        UInt8(max(0, min(255, value.rounded())))
    }
}
