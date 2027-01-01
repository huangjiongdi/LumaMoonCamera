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
    /// 纹理参与混合的默认强度：v11.2 抬到 0.95——超级月亮不再按相位抠明暗，
    /// 整块月盘就是一张满月贴图，纹理必须几乎完全覆盖原画面，否则相机的黄/蓝偏色会透出来。
    static let defaultStrength: Double = 0.95

    /// v11.2：超级月亮一律出满月。
    ///
    /// 用户实测放弃了"按日期/按识别结果选月相"这条路，要求"直接贴一个满月全月上去"。
    /// 于是这里不再读 `state.illuminatedFraction` 做明暗界线，整块圆盘全亮；
    /// 同时把输出改成严格中性灰白（R=G=B），消除传感器白平衡在月面暗部留下的
    /// 蓝紫/黄绿色块——"全月亮颜色都要一致"。
    @discardableResult
    static func apply(base: CGContext,
                      center: CGPoint,
                      radius: CGFloat,
                      state: MoonPhaseState,
                      strength: Double = MoonPhaseRenderer.defaultStrength,
                      fullDisc: Bool = true,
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

                // v11.2：整盘全亮。只有显式要求按相位渲染时才走几何界线（单元测试与回归对照用）。
                let lit = fullDisc
                    ? true
                    : MoonPhaseMath.isLit(dx: dx, dy: dy,
                                          illuminatedFraction: state.illuminatedFraction,
                                          waxing: state.waxing)

                // 纹理采样：圆盘占满贴图，中心 0.5，半径 0.5。
                let u = 0.5 + dx * 0.5
                let v = 0.5 + dy * 0.5
                let tx = min(textureSize - 1, max(0, Int(u * Double(textureSize))))
                let ty = min(textureSize - 1, max(0, Int(v * Double(textureSize))))
                let texIndex = (ty * textureSize + tx) * 4
                // 贴图是预乘 alpha：圆盘边缘自然变暗，正好当边缘羽化用。
                // 取三通道平均后统一成灰度：贴图本身若带轻微色偏，也不会在成片里变成色块。
                let texValue = (Double(texturePixels[texIndex])
                                + Double(texturePixels[texIndex + 1])
                                + Double(texturePixels[texIndex + 2])) / (3.0 * 255.0)
                // 对比拉伸：v11.2 把窗口收窄到 0.08…0.74、gamma 压到 0.70，
                // 月海的暗部更沉、环形山壁的亮边更立——这是"看得见环形山"的关键一步。
                let shaped = min(1, max(0, (texValue - 0.08) / 0.66))
                let relief = pow(shaped, 0.70)

                let index = (y * width + x) * 4
                let r = Double(basePixels[index])
                let g = Double(basePixels[index + 1])
                let b = Double(basePixels[index + 2])
                let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
                guard luminance > 2 else { continue }

                let limb = 0.86 + 0.14 * (1 - r2).squareRoot()
                let target = (28 + 227 * relief * limb) * (lit ? 1.0 : 0.10)
                let alpha = mask * clampedStrength
                let mixed = luminance * (1 - alpha) + target * alpha
                // 严格中性：三个通道写同一个值。原画面/贴图里任何色偏在贴图区都被抹平，
                // 月亮就是一个颜色——不会再出现蓝紫边、黄绿月海。
                let value = clampByte(mixed)
                basePixels[index] = value
                basePixels[index + 1] = value
                basePixels[index + 2] = value
            }
        }
        return true
    }

    private static func clampByte(_ value: Double) -> UInt8 {
        UInt8(max(0, min(255, value.rounded())))
    }
}
