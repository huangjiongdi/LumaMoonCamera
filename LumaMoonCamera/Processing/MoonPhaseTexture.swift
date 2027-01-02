import Foundation
import CoreGraphics
import ImageIO

/// 内置月面贴图（满月，1024×1024，圆盘外透明）。
///
/// 只有一张满月纹理，其余七个相位在运行时用几何明暗界线合成：
/// 月相本来就是球面被定向照亮的投影，这样任意日期、任意识别结果都能得到精确对应的形状，
/// 不会出现「库里的相位和今天对不上」的问题。
enum MoonPhaseLibrary {
    /// 旧调用点的默认母版名，保留兼容。
    static let textureName = "moonDisc"

    /// 按档位缓存：标准与超高清各一张 1024² 的灰度索引，切换档位不需要重新解包
    /// （两张合计约 8MB，相机进程里可以常驻）。
    private static var caches: [String: (pixels: [UInt8], size: Int)] = [:]
    private static let lock = NSLock()

    /// RGBA 像素，行 0 = 底部（与 CGContext 的位图方向一致），边长 1024。
    static func disc(clarity: MoonClarity = .ultra) -> (pixels: [UInt8], size: Int)? {
        lock.lock()
        defer { lock.unlock() }
        let key = clarity.textureName
        if let cached = caches[key] { return cached }
        guard let image = loadTexture(named: clarity.textureName) else {
            // 该档位素材缺失时退回旧满月母版，绝不让成片落回原图。
            if clarity != .ultra, let fallback = caches[MoonClarity.ultra.textureName] { return fallback }
            if let image = loadTexture(named: "moonDisc") { return rasterize(image, key: "moonDisc") }
            return nil
        }
        return rasterize(image, key: key)
    }

    /// 把一张母版画进 1024² 的 RGBA 画布并缓存。
    private static func rasterize(_ image: CGImage, key: String) -> (pixels: [UInt8], size: Int)? {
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
        let result = (pixels, size)
        caches[key] = result
        return result
    }

    static var isAvailable: Bool { disc() != nil }

    private static func loadTexture(named: String) -> CGImage? {
        let bundle = Bundle.main
        let candidates = [
            bundle.url(forResource: named, withExtension: "png"),
            bundle.url(forResource: named, withExtension: "png", subdirectory: "Moon"),
            bundle.url(forResource: named, withExtension: "png", subdirectory: "Resources/Moon")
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

    /// 纯黑底 + 一整轮满月：超级月亮的成片合成。
    ///
    /// 用户的要求是「拍摄圆形光源直接变成月亮贴图，纯黑背景覆盖原图，再在黑色背景上放月亮照片」，
    /// 并且 v12.0 追加「月亮要放在原图真实光源的位置，哪里有光源放哪」。
    /// 所以这里不再把贴图混进原画面（那会留下路灯的高光溢出、天空的渐变和传感器偏色），
    /// 而是**新建一张纯黑画布**，只在指定位置画一轮满月：原图像素一个都不参与。
    ///
    /// - Parameters:
    ///   - center: 月盘中心（图像坐标，原点左上）。传 nil 就是居中构图。
    ///   - radius: 月盘半径（像素）。传 nil 就按 `diameterRatio × 短边 / 2` 算。
    ///   - diameterRatio: 居中时的月盘直径占画面短边的比例（v11.4 从 0.92 收到 0.70）。
    ///   - strength: 贴图在月盘内的覆盖强度，默认 0.99。
    ///   - whiteBalanceShift: 整盘统一的白平衡偏移（Kelvin 语义，-10 偏冷 … +10 偏暖）。
    ///     它是"整轮月亮一起偏色"，不是局部色差——月盘内部依然单一色温。
    ///   - clarityScale: 相对母版原清晰度的倍率（0.75…2.0）。
    ///     小于 1 先把母版做盒式软化（压画质），大于 1 做 unsharp（提画质）。
    ///     母版本身只有 1024，"2.0" 是锐化+对比带来的观感提升，不是真的多出像素。
    static func renderFullDisc(width: Int,
                               height: Int,
                               clarity: MoonClarity,
                               center: CGPoint? = nil,
                               radius requestedRadius: CGFloat? = nil,
                               diameterRatio: Double = 0.70,
                               strength: Double = 0.99,
                               whiteBalanceShift: Double = 0,
                               clarityScale: Double = 2.0) -> CGImage? {
        guard width > 16, height > 16,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let texture = MoonPhaseLibrary.disc(clarity: clarity),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        // CGContext(data: nil) 拿到的是未初始化内存，必须自己刷黑，否则背景是噪点。
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }

        let side = Double(min(width, height))
        let fallbackRadius = side * max(0.2, min(1.0, diameterRatio)) / 2
        var radius = requestedRadius.map { Double($0) } ?? fallbackRadius
        // 上限收到 0.5×短边（直径=画幅）：再大就会把月盘顶出画面被切掉一圈，
        // 观感上就是"拉得太满"。识别到光源时也用这条上限兜住。
        // 上限按"不超出画幅"给到 0.62（直径 1.24×短边，被画幅裁边之前不会再缩小），
        // 这样识别到真实月亮时用的就是它自己的半径，不会被悄悄改小。
        radius = max(side * 0.06, min(side * 0.62, radius))
        var cx = Double(width) / 2
        var cy = Double(height) / 2
        if let center {
            // `MoonDisc.center` 是"原点左上"的图像坐标（y 向下），而这块位图的行号是 y 向上、
            // 首行在底部。方向不换算，月亮就会出现在光源的上下镜像位置——用户看到的
            // "按光源生成却没对准"有一半来自这里。所以先翻一次 y，再做边界收拢。
            let bitmapY = Double(height) - Double(center.y)
            // v12.3：位置照原图，**不做"推回画内"**。
            // 用户要求"画面中在哪就在哪、95% 精确"——把月盘往画内推虽然好看，
            // 但那是位移误差；宁可让它在边缘被切掉一圈，也不改圆心。
            cx = min(Double(width), max(0, Double(center.x)))
            cy = min(Double(height), max(0, bitmapY))
        }
        let feather = max(1.2, radius * 0.018)
        let window = clarity.contrastWindow
        let textureSize = texture.size
        let texturePixels = adjustedTexture(pixels: texture.pixels, size: textureSize, clarityScale: clarityScale)
        let clampedStrength = max(0, min(1, strength))
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        // 白平衡：±10 的 Kelvin 语义换成 RGB 增益。暖 → 抬红压蓝，冷 → 反过来。
        let wb = max(-10, min(10, whiteBalanceShift)) / 250.0

        let xStart = max(0, Int(cx - radius - feather) - 1)
        let xEnd = min(width, Int(cx + radius + feather) + 2)
        let yStart = max(0, Int(cy - radius - feather) - 1)
        let yEnd = min(height, Int(cy + radius + feather) + 2)

        for y in yStart..<yEnd {
            let dy = (Double(y) + 0.5 - cy) / radius
            for x in xStart..<xEnd {
                let dx = (Double(x) + 0.5 - cx) / radius
                let r2 = dx * dx + dy * dy
                guard r2 < 1.0 else { continue }
                let distance = r2.squareRoot()
                // 边缘按距离线性淡出到 0：贴图本身是硬圆边，这里补一层羽化，
                // 否则高像素画布上会出现锯齿状的月盘轮廓。
                let mask = min(1, max(0, (1 - distance) * radius / feather))
                guard mask > 0.01 else { continue }

                let u = 0.5 + dx * 0.5
                let v = 0.5 + dy * 0.5
                let tx = min(textureSize - 1, max(0, Int(u * Double(textureSize))))
                let ty = min(textureSize - 1, max(0, Int(v * Double(textureSize))))
                let texIndex = (ty * textureSize + tx) * 4
                let texValue = (Double(texturePixels[texIndex])
                                + Double(texturePixels[texIndex + 1])
                                + Double(texturePixels[texIndex + 2])) / (3.0 * 255.0)
                // 贴图外切圆之外是纯黑，这里按素材值做一道闸门，
                // 避免把贴图的方形黑角当成"很暗的月面"写出一条灰环。
                let gate = min(1, max(0, texValue / 0.03))
                guard gate > 0.01 else { continue }
                let shaped = min(1, max(0, (texValue - window.low) / window.span))
                let relief = pow(shaped, window.gamma)
                // 边缘减光：真实满月边界的亮度本来就低于中心，保留这一点才不像贴纸。
                let limb = 0.86 + 0.14 * (1 - r2).squareRoot()
                let target = (26 + 229 * relief * limb) * gate
                let alpha = mask * clampedStrength
                let value = target * alpha
                let index = (y * width + x) * 4
                if abs(wb) < 0.0005 {
                    let byte = clampByte(value)
                    pixels[index] = byte
                    pixels[index + 1] = byte
                    pixels[index + 2] = byte
                } else {
                    // 整盘一起偏色：红蓝各乘一个互补增益，绿不动，保持月面亮度的中性。
                    pixels[index] = clampByte(value * (1 + wb))
                    pixels[index + 1] = clampByte(value)
                    pixels[index + 2] = clampByte(value * (1 - wb))
                }
            }
        }
        return context.makeImage()
    }

    /// 按"清晰度倍率"预处理母版：小于 1 做盒式软化（压画质），大于 1 做 unsharp（提画质）。
    ///
    /// 只处理 1024² 的母版一次，成片循环里仍然是纯数组读取，不会拖慢高像素合成。
    private static func adjustedTexture(pixels: [UInt8], size: Int, clarityScale: Double) -> [UInt8] {
        let scale = max(0.5, min(2.0, clarityScale))
        guard abs(scale - 1) > 0.02 else { return pixels }
        var gray = [Double](repeating: 0, count: size * size)
        for i in 0..<(size * size) {
            let o = i * 4
            gray[i] = (Double(pixels[o]) + Double(pixels[o + 1]) + Double(pixels[o + 2])) / 3.0
        }
        // 3×3 盒式模糊一次：软化与 unsharp 都用它当低频参考。
        var blurred = [Double](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size {
                var sum = 0.0
                var count = 0.0
                for dy in -1...1 {
                    let ny = min(size - 1, max(0, y + dy))
                    for dx in -1...1 {
                        let nx = min(size - 1, max(0, x + dx))
                        sum += gray[ny * size + nx]
                        count += 1
                    }
                }
                blurred[y * size + x] = sum / count
            }
        }
        let gain = scale > 1 ? min(1.4, (scale - 1) * 0.9) : 0
        var result = pixels
        for y in 0..<size {
            for x in 0..<size {
                let i = y * size + x
                var value = gray[i]
                if scale < 1 {
                    // 直接取低频 = 变糊（压画质）；越接近 0.75 越糊。
                    value = blurred[i]
                } else {
                    // unsharp：原值 + 增益 ×(原值 − 低频)（提画质）。
                    value = gray[i] + (gray[i] - blurred[i]) * gain
                }
                let byte = UInt8(max(0, min(255, value.rounded())))
                let o = i * 4
                // 保留原 alpha（贴图圆外的 0 必须保住，否则会露出灰角）。
                result[o] = byte
                result[o + 1] = byte
                result[o + 2] = byte
                result[o + 3] = pixels[o + 3]
            }
        }
        return result
    }

    private static func clampByte(_ value: Double) -> UInt8 {
        UInt8(max(0, min(255, value.rounded())))
    }
}
