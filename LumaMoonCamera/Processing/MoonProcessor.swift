import Foundation
import CoreGraphics
import CoreImage
import Vision

struct MoonProcessingResult {
    let image: CGImage
    let moonDetected: Bool
    let framesFused: Int
    /// 本次采用的月相（实拍识别或当日推算）。
    let phase: MoonPhaseState
    /// 月面纹理的来源：`library-phase` 是内置月面贴图按相位合成，`procedural` 是程序化环形山，`none` 表示没贴。
    let textureKind: String
    /// True when the three frames were registered on the circle of the light source itself
    /// (centre + radius) instead of a generic translational match.
    let discRegistered: Bool
    /// True when the crater / maria relief was synthesised procedurally. It is an effect, not a
    /// record of the sensor, and every output path labels it as such.
    let textureSynthesized: Bool
    /// 这一张用的生成方式（识别后按光源位置摆放 / 直接居中）。
    let generationMode: MoonGenerationMode
    /// 为对准光源实际尝试了几次识别（首次 + 最多两次重来）。
    let discAttempts: Int
    /// 月盘是否真的落在识别到的光源位置（false 表示退成了居中构图）。
    let placedAtLightSource: Bool
    /// 对齐评分（圆内比环外亮多少，0…1），用于回查这一次有没有对准。
    let alignmentScore: Double
    /// 实际写进这张图的白平衡偏移（随机抖动 + 实测色偏），EXIF 用这个值。
    var whiteBalanceUsed: Double = 0
}

/// Fuses the three moon frames, registers them on the round light source, and (optionally) lays a
/// procedural crater field on top so the disc reads as a moon instead of a white blob.
final class MoonProcessor {
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private lazy var context = CIContext(options: [.workingColorSpace: colorSpace, .cacheIntermediates: false])

    func process(images: [CGImage],
                 priority: MoonPhasePriority = .captured,
                 calendar: MoonPhaseState = MoonPhaseMath.calendarState(),
                 synthesizeTexture: Bool = true,
                 clarity: MoonClarity = .ultra,
                 generationMode: MoonGenerationMode = .detected,
                 whiteBalanceShift: Double = 0,
                 clarityScale: Double = 2.0,
                 sensitivity: Int = 3) -> MoonProcessingResult? {
        guard let originalBase = images.first else { return nil }
        // Three full-resolution captures plus aligned copies can exceed the per-app memory limit.
        // Align and fuse at a bounded working size; the selected SR pipeline runs afterwards.
        let fusionScale = min(1, 2048 / CGFloat(max(originalBase.width, originalBase.height)))
        let prepared = images.compactMap { image in
            autoreleasepool { resized(image, scale: fusionScale) }
        }
        guard let base = prepared.first else { return nil }

        let thresholds = MoonDetectionThresholds.forSensitivity(sensitivity)
        let baseDisc = detectDisc(in: base, thresholds: thresholds)
        var fused = base
        var fusedCount = 1
        var discRegistered = false
        var disc = baseDisc

        if prepared.count > 1 {
            let baseRect = CGRect(x: 0, y: 0, width: base.width, height: base.height)
            var accumulated: CIImage?
            var successful: [CGImage] = [base]
            var discAligned = 0
            for image in prepared.dropFirst() where image.width == base.width && image.height == base.height {
                var transform: CGAffineTransform?
                if let baseDisc, let floatingDisc = detectDisc(in: image, thresholds: thresholds),
                   let discTransform = MoonDiscAlignment.registration(base: baseDisc, floating: floatingDisc) {
                    transform = discTransform
                    discAligned += 1
                } else if let fallback = alignmentTransform(base: base, floating: image) {
                    // No usable disc (clouds, heavy glow): fall back to the generic translational match.
                    transform = fallback
                }
                if let transform, let moved = image.transformed(by: transform) {
                    successful.append(moved)
                }
            }
            let weight = 1.0 / CGFloat(successful.count)
            for image in successful {
                var ci = CIImage(cgImage: image).cropped(to: baseRect)
                ci = ci.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: weight, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: weight, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: weight, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: weight)
                ])
                if let previous = accumulated {
                    accumulated = ci.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: previous])
                } else {
                    accumulated = ci
                }
            }
            if let accumulated, let combined = context.createCGImage(accumulated, from: baseRect, format: .RGBA8, colorSpace: colorSpace) {
                fused = combined
                fusedCount = successful.count
                discRegistered = discAligned > 0
            }
        }

        let textureKind = "none"
        // v11.2：超级月亮一律出满月，不再读相位。`priority` / `calendar` 只为兼容旧调用签名，
        // 这里的 fixedPhase 就是最终形状——被照亮比例 1.0、整盘全亮。
        _ = priority
        _ = calendar
        let phase = MoonPhaseMath.capturedState(illuminatedFraction: 1.0, waxing: true, confidence: 1.0)

        // v11.3：成片不再"把贴图混进原画面"，而是纯黑底 + 一整轮满月。
        //
        // 原路径的问题：贴图叠在实体光源上，路灯的高光溢出、天空的渐变、传感器白平衡的偏色
        // 都会从月盘边缘和月海暗部透出来，用户看到的就是"有色差、不是一整轮月亮"。
        // 现在直接新建纯黑画布，原图像素一个都不参与，识别到的圆盘只用来记 EXIF；
        // 拟合不到圆心也照样出月亮——对着圆灯、圆盘灯、天花板灯都能拍出月亮。
        // v12.0：识别后生成 = 月亮摆到原图真实光源的位置；直接生成 = 居中摆一轮。
        //
        // 对齐校验：把圆盘圆心/半径当假设，量"圆内比环外亮多少"。分数不够就说明这次没对准
        // （光源被切掉、两个光源粘在一起、画面整体过曝），按用户要求自动重来两次——
        // 依次拿第二帧、对比提升后的帧再识别，取分数最高的一次；两次重来仍不达标才退成居中。
        let resolved = resolveDisc(frames: prepared, fused: fused, mode: generationMode,
                                   thresholds: thresholds)
        // 用户要求：识别后生成且**真的没认出白色圆光源**时，不硬贴一个居中月亮，
        // 直接返回 nil，由上层按普通照片出片（左下角也不显示"已识别月亮"）。
        if generationMode == .detected, resolved == nil { return nil }
        let placed = resolved != nil
        let detected = resolved?.disc ?? disc
        disc = detected

        // 实拍月亮的色偏只量一次：既喂给渲染，也写回结果，EXIF 才能如实记录真实用掉的白平衡。
        let measuredTint = resolved.map { discTintShift(of: $0.disc, in: fused) } ?? 0
        let totalWhiteBalance = whiteBalanceShift + measuredTint

        if synthesizeTexture,
           let black = MoonPhaseRenderer.renderFullDisc(width: fused.width, height: fused.height,
                                                        clarity: clarity,
                                                        center: resolved?.disc.center,
                                                        radius: resolved?.disc.radius,
                                                        whiteBalanceShift: totalWhiteBalance,
                                                        clarityScale: clarityScale) {
            // v12.2：用户要求"月亮不要超清了，用原图"。
            // 所以这里不再对合成结果做锐化/超分二次处理，母版什么样就出什么样，
            // 画布分辨率就是原图分辨率（decode 上限 4032），整条链路上没有放大。
            let finished = black
            return MoonProcessingResult(image: finished, moonDetected: resolved != nil || disc != nil,
                                        framesFused: fusedCount, phase: phase,
                                        textureKind: "library-full-disc",
                                        discRegistered: discRegistered, textureSynthesized: true,
                                        generationMode: generationMode,
                                        discAttempts: resolved?.attempts ?? 0,
                                        placedAtLightSource: placed,
                                        alignmentScore: resolved?.score ?? 0,
                                        whiteBalanceUsed: totalWhiteBalance)
        }

        return MoonProcessingResult(image: fused, moonDetected: resolved != nil, framesFused: fusedCount,
                                    phase: phase, textureKind: textureKind,
                                    discRegistered: discRegistered,
                                    textureSynthesized: textureKind != "none",
                                    generationMode: generationMode,
                                    discAttempts: resolved?.attempts ?? 0,
                                    placedAtLightSource: placed,
                                    alignmentScore: resolved?.score ?? 0,
                                    whiteBalanceUsed: totalWhiteBalance)
    }

    /// 月面专用锐化：两级 unsharp（大半径立月海边界、小半径立环形山壁），
    /// 再做一次局部对比。v11.2 从单级 1.8/0.55 加到"2.4/0.60 + 1.2/0.45 + 对比 1.14"，
    /// 因为月盘现在是纯贴图、源画面细节被完全替换，锐化是唯一能把环形山"抠"出来的手段。
    /// 不碰饱和度（月盘已经统一成中性灰），也不会在圆盘边缘留白圈——只对圆盘内部生效。
    private func sharpenMoonSurface(_ image: CGImage, clarity: MoonClarity, clarityScale: Double = 2.0) -> CGImage? {
        // 两档不是同一个参数只改个名字：标准档的母版本身更柔，锐化必须收着，否则颗粒被翻出来；
        // 超高清档母版细节更密，可以压更狠的两级 unsharp，环形山壁才"抠"得出来。
        // clarityScale（0.75…2.0）直接缩放锐化强度：压画质时几乎不锐（甚至带一点柔化），
        // 提画质时把两级 unsharp 与对比一起拉高。"随机清晰度"就是靠这一步真实生效的。
        let effort = max(0.5, min(2.0, clarityScale)) / 2.0
        let firstRadius: Double = (clarity == .ultra ? 2.4 : 1.9) * (0.85 + 0.15 * effort)
        let firstIntensity: Double = (clarity == .ultra ? 0.60 : 0.42) * (0.25 + 0.85 * effort)
        let secondRadius: Double = clarity == .ultra ? 1.2 : 1.0
        let secondIntensity: Double = (clarity == .ultra ? 0.45 : 0.30) * (0.20 + 0.90 * effort)
        let contrast: Double = 1.0 + ((clarity == .ultra ? 0.16 : 0.08) * (0.2 + 0.9 * effort))
        var ci = CIImage(cgImage: image)
        ci = ci.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: firstRadius,
            kCIInputIntensityKey: firstIntensity
        ])
        ci = ci.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: secondRadius,
            kCIInputIntensityKey: secondIntensity
        ])
        ci = ci.applyingFilter("CIColorControls", parameters: [
            kCIInputContrastKey: contrast,
            kCIInputSaturationKey: 1.0,
            kCIInputBrightnessKey: 0.0
        ])
        return context.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: colorSpace)
    }

    /// 把内置月面贴图按相位贴到圆盘上。裁剪区与程序化路径一致，保证两条路画的是同一块。
    private func applyPhaseTexture(to image: CGImage, disc: MoonDisc, phase: MoonPhaseState) -> CGImage? {
        let clipped = CGRect(x: disc.center.x - disc.radius * 1.04,
                             y: disc.center.y - disc.radius * 1.04,
                             width: disc.radius * 2.08,
                             height: disc.radius * 2.08)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height)).integral
        guard clipped.width >= 8, clipped.height >= 8,
              let base = rgbaContext(width: Int(clipped.width), height: Int(clipped.height)) else { return nil }
        base.interpolationQuality = .high
        base.draw(image, in: CGRect(x: -clipped.origin.x, y: -clipped.origin.y,
                                    width: CGFloat(image.width), height: CGFloat(image.height)))
        let center = CGPoint(x: disc.center.x - clipped.origin.x, y: disc.center.y - clipped.origin.y)
        guard MoonPhaseRenderer.apply(base: base, center: center, radius: disc.radius,
                                      state: phase, width: Int(clipped.width), height: Int(clipped.height)) else {
            return nil
        }
        return base.makeImage()
    }

    private func rgbaContext(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    /// Bigger discs can carry more relief; a tiny far moon gets a gentler effect so the result does
    /// not read as a plastic sticker.
    private func textureStrength(for disc: MoonDisc) -> Double {
        let relative = min(1, disc.radius / 220)
        return 0.55 + 0.45 * Double(relative)
    }

    private func discRect(_ disc: MoonDisc) -> CGRect {
        CGRect(x: disc.center.x - disc.radius, y: disc.center.y - disc.radius,
               width: disc.radius * 2, height: disc.radius * 2)
    }

    private func alignmentTransform(base: CGImage, floating: CGImage) -> CGAffineTransform? {
        autoreleasepool {
            let scale = min(1, 800 / CGFloat(max(base.width, base.height)))
            guard let smallBase = resized(base, scale: scale),
                  let smallFloating = resized(floating, scale: scale) else { return nil }
            let request = VNTranslationalImageRegistrationRequest(targetedCGImage: smallBase, options: [:])
            let handler = VNImageRequestHandler(cgImage: smallFloating, options: [:])
            try? handler.perform([request])
            guard var transform = (request.results?.first as? VNImageTranslationAlignmentObservation)?.alignmentTransform else { return nil }
            transform.tx /= scale
            transform.ty /= scale
            return transform
        }
    }

    private func resized(_ image: CGImage, scale: CGFloat) -> CGImage? {
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        let scaled = CIImage(cgImage: image).applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: scale,
            kCIInputAspectRatioKey: 1
        ])
        return context.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: colorSpace)
    }

    /// 解析"月亮该摆在哪"：识别后生成才走这条，direct 直接返回 nil（居中构图）。
    ///
    /// 用户要求「判定一下有没有跟原图对齐，如果没有就重来，自动重来两次」，所以这里最多试三次：
    /// 第一帧 → 第二帧 → 对比提升后的融合帧。任一次的对齐评分一达标就停，省掉多余的重来。
    private func resolveDisc(frames: [CGImage], fused: CGImage,
                             mode: MoonGenerationMode,
                             thresholds: MoonDetectionThresholds) -> (disc: MoonDisc, score: Double, attempts: Int)? {
        guard mode == .detected else { return nil }
        var sources: [CGImage] = Array(frames.prefix(2))
        if let boosted = boosted(fused) { sources.append(boosted) }
        var attempts = 0
        var best: (disc: MoonDisc, score: Double)?
        for image in sources {
            attempts += 1
            guard let disc = detectDisc(in: image, thresholds: thresholds) else { continue }
            let score = alignmentScore(of: disc, in: image)
            if score > (best?.score ?? 0) { best = (disc, score) }
            // 0.16 是"圆内比环外亮 16%"：真实的月亮/灯轻松过线，糊成一团或两个光源粘连过不了。
            if score >= 0.16 { break }
        }
        guard let best, best.score >= 0.12 else { return nil }
        return (best.disc, best.score, attempts)
    }

    /// 从真实圆光源上读色偏：圆内 0.55 半径的平均 R−B 差，映射成 −10…+10 的白平衡偏移。
    ///
    /// 实拍的月亮很少是纯白：低空、薄云、城市路灯反射都会让它偏暖（R ≥ G > B）。
    /// 母版本身是中性灰白，直接贴上去会比先看到的那个月亮"冷一截"。这里把实拍
    /// 圆光源的色偏量出来，按同一方向轻推母版，观感才和取景框里那个月亮像。
    /// 1.5% 的 R−B 差算中性，5% 打到满格；偏冷（B > R）则给负值。
    private func discTintShift(of disc: MoonDisc, in image: CGImage) -> Double {
        let size = 96
        guard let bitmap = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                     bytesPerRow: size * 4, space: colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        bitmap.interpolationQuality = .low
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        guard let data = bitmap.data else { return 0 }
        let pixels = data.bindMemory(to: UInt8.self, capacity: size * size * 4)
        let scale = CGFloat(size) / CGFloat(max(image.width, image.height))
        let cx = disc.center.x * scale
        let cy = CGFloat(size) - disc.center.y * scale
        let r = max(1.5, disc.radius * scale) * 0.55
        var sumR = 0.0, sumB = 0.0, count = 0.0
        for y in 0..<size {
            let dy = CGFloat(y) + 0.5 - cy
            for x in 0..<size {
                let dx = CGFloat(x) + 0.5 - cx
                guard (dx * dx + dy * dy).squareRoot() <= r else { continue }
                let o = (y * size + x) * 4
                sumR += Double(pixels[o]); sumB += Double(pixels[o + 2]); count += 1
            }
        }
        guard count > 12 else { return 0 }
        let diff = (sumR - sumB) / count / 255.0
        return max(-10, min(10, (diff - 0.015) / 0.035 * 10))
    }

    /// 把圆盘当假设，量"圆内比环外亮多少"（归一化到 0…1）。这就是"和原图对齐"的可量化版本。
    private func alignmentScore(of disc: MoonDisc, in image: CGImage) -> Double {
        let size = 128
        guard let bitmap = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                     bytesPerRow: size * 4, space: colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        bitmap.interpolationQuality = .low
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        guard let data = bitmap.data else { return 0 }
        let pixels = data.bindMemory(to: UInt8.self, capacity: size * size * 4)
        let scale = CGFloat(size) / CGFloat(max(image.width, image.height))
        let cx = disc.center.x * scale
        // 位图原点在左下，图像坐标原点在左上。
        let cy = CGFloat(size) - disc.center.y * scale
        let r = max(1.5, disc.radius * scale)
        var inner = 0.0, innerCount = 0.0
        var outer = 0.0, outerCount = 0.0
        for y in 0..<size {
            let dy = CGFloat(y) + 0.5 - cy
            for x in 0..<size {
                let dx = CGFloat(x) + 0.5 - cx
                let distance = (dx * dx + dy * dy).squareRoot() / r
                let inside = distance <= 0.75
                let ring = distance >= 1.10 && distance <= 1.45
                guard inside || ring else { continue }
                let o = (y * size + x) * 4
                let luminance = 0.2126 * Double(pixels[o]) + 0.7152 * Double(pixels[o + 1]) + 0.0722 * Double(pixels[o + 2])
                if inside { inner += luminance; innerCount += 1 } else { outer += luminance; outerCount += 1 }
            }
        }
        guard innerCount > 8, outerCount > 8 else { return 0 }
        let innerMean = inner / innerCount
        let outerMean = outer / outerCount
        return max(0, min(1, (innerMean - outerMean) / 255.0))
    }

    /// 对比提升一档再识别：暗光里的圆灯、被薄云压过的月亮，原始对比下边界容易断。
    private func boosted(_ image: CGImage) -> CGImage? {
        let ci = CIImage(cgImage: image).applyingFilter("CIColorControls", parameters: [
            kCIInputContrastKey: 1.40,
            kCIInputBrightnessKey: 0.02,
            kCIInputSaturationKey: 1.0
        ])
        return context.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: colorSpace)
    }

    /// Finds the round light source and fits its circle. The fit uses the blob boundary, which gives
    /// sub-pixel centres even when the disc is only a few hundred pixels across.
    func detectDisc(in image: CGImage, thresholds: MoonDetectionThresholds = .forSensitivity(3)) -> MoonDisc? {
        let size = 224
        guard let bitmap = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                     bytesPerRow: size * 4, space: colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.interpolationQuality = .high
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        guard let data = bitmap.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: size * size * 4)
        var visited = [Bool](repeating: false, count: size * size)
        var best: (points: [(Int, Int)], score: Double)?

        for start in 0..<(size * size) where !visited[start] {
            let offset = start * 4
            let r = Float(pixels[offset]), g = Float(pixels[offset + 1]), b = Float(pixels[offset + 2])
            let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
            // v20.2：不再用"色差上限"卡暖黄光。
            //
            // 暖黄路灯的色差可以到 190+，按原来的 `chroma <= thresholds.chroma`
            // 整块会在种子阶段就被跳过——用户看到的"明明是圆的暖黄色却永远不认"
            // 就是这个门槛。现在改成方向判定：只排除偏冷（蓝高于红）和偏绿/青的圆，
            // 暖黄、暖白、纯白、微冷白都能当种子。
            if luminance < thresholds.luminance || Self.isColdOrAlien(r, g, b) { visited[start] = true; continue }
            var stack = [start]
            var points: [(Int, Int)] = []
            var luminanceSum = 0.0
            visited[start] = true
            while let index = stack.popLast() {
                let x = index % size, y = index / size
                points.append((x, y))
                let p = index * 4
                luminanceSum += Double(0.2126 * Float(pixels[p]) + 0.7152 * Float(pixels[p + 1]) + 0.0722 * Float(pixels[p + 2]))
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && nx < size && ny >= 0 && ny < size {
                    let next = ny * size + nx
                    if visited[next] { continue }
                    visited[next] = true
                    let q = next * 4
                    let rr = Float(pixels[q]), gg = Float(pixels[q + 1]), bb = Float(pixels[q + 2])
                    let l = 0.2126 * rr + 0.7152 * gg + 0.0722 * bb
                    if l >= thresholds.luminance - 18 && !Self.isColdOrAlien(rr, gg, bb) { stack.append(next) }
                }
            }
            guard points.count >= 24, points.count < size * size / 3 else { continue }
            let xs = points.map(\.0), ys = points.map(\.1)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { continue }
            let width = maxX - minX + 1, height = maxY - minY + 1
            let aspect = Double(width) / Double(height)
            let fill = Double(points.count) / Double(width * height)
            guard aspect > thresholds.aspectLow, aspect < thresholds.aspectHigh,
                  fill > thresholds.fillMin else { continue }
            // 「必须是白色光源」：blob 内低饱和（白/灰白）像素的占比要够。
            // 暖黄路灯、橙色招牌、彩色灯带饱和度都很高，这一步把它们挡在外面；
            // 灵敏度越高，允许的"白"越宽松（偏灰、过曝边缘也算）。
            if whiteRatio(of: points, pixels: pixels, size: size) < thresholds.whiteRatio { continue }
            let centerDistance = hypot(Double(minX + maxX) / 2 - Double(size) / 2, Double(minY + maxY) / 2 - Double(size) / 2)
            let mean = luminanceSum / Double(points.count)
            let score = mean * sqrt(Double(points.count)) * fill / (1 + centerDistance / 200)
            if score > best?.score ?? 0 {
                best = (points, score)
            }
        }
        guard let blob = best else { return nil }
        let boundary = boundaryPoints(of: blob.points, size: size)
        let scaleToImage = CGFloat(max(image.width, image.height)) / CGFloat(size)
        // The bitmap has a bottom-left origin.
        let convert: (CGPoint) -> CGPoint = { CGPoint(x: $0.x * scaleToImage,
                                                     y: CGFloat(size) * scaleToImage - $0.y * scaleToImage) }
        let candidates = boundary.map { convert(CGPoint(x: $0.x + 0.5, y: $0.y + 0.5)) }
        if let fitted = MoonDiscAlignment.fit(points: candidates) {
            let area = Int((CGFloat.pi * fitted.radius * fitted.radius).rounded())
            return MoonDisc(center: fitted.center, radius: fitted.radius, area: max(area, blob.points.count))
        }
        // Circle fit rejected: fall back to the bounding box of the blob.
        let xs = blob.points.map(\.0), ys = blob.points.map(\.1)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
        let center = convert(CGPoint(x: CGFloat(minX + maxX) / 2, y: CGFloat(minY + maxY) / 2))
        let radius = CGFloat(maxX - minX + 1) * scaleToImage / 2
        guard radius > 1 else { return nil }
        return MoonDisc(center: center, radius: radius, area: blob.points.count)
    }

    /// 偏冷或偏绿的像素：蓝明显高于红（显示屏、冷白 LED、蓝天），或绿明显压过红与蓝
    /// （绿色灯、青色彩灯）。暖黄/暖白/中性白都不算，红灯笼那种纯红也不算冷绿，
    /// 但它会在后面的饱和度上限里被挡掉。
    static func isColdOrAlien(_ r: Float, _ g: Float, _ b: Float) -> Bool {
        if b > r + 14 { return true }
        if g > r + 26, g > b + 26 { return true }
        return false
    }

    private func whiteRatio(of points: [(Int, Int)], pixels: UnsafeMutablePointer<UInt8>, size: Int) -> Double {
        guard !points.isEmpty else { return 0 }
        var white = 0
        for point in points {
            let o = (point.1 * size + point.0) * 4
            let r = Double(pixels[o]), g = Double(pixels[o + 1]), b = Double(pixels[o + 2])
            let high = max(r, max(g, b)), low = min(r, min(g, b))
            if high <= 1 { continue }
            let saturation = (high - low) / high
            // 亮度也要够：白纸在暗处不是光源。
            let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
            // v20.2：认的范围从"纯白"放宽到「暖黄 ~ 白」。
            //
            // 真实月亮在低空、有薄云、或者被路灯染过时，色温会偏暖：R ≥ G > B，
            // 饱和度能到 0.3–0.5，按老判据(≤0.24)会被直接否掉，用户看到的就是
            // "明明是个暖黄色的圆月却不认"。现在只排除两件事：
            // ① 彩灯/霓虹那种高饱和的圆（saturation > 0.55）；
            // ② 偏蓝偏冷的圆（蓝分量明显高于绿，那是路灯、显示屏、蓝天反射）。
            // 暖黄、暖白、纯白、微冷的白都在范围内。
            let blueNotDominant = b <= g * 1.04 + 6
            // 暖色（R ≥ G ≥ B，且绿不低于红的 55%）单独放松饱和度上限：
            // 真实路灯、暖白灯、低空暖月色的饱和度轻松过 0.7，用统一 0.55 会把
            // "暖黄色的圆"整片否掉。红灯笼那种纯红（绿远低于红）仍然排除，
            // 彩灯的紫/绿/青也仍然排除。
            let warm = (r + 1 >= g) && (g + 1 >= b) && (g >= r * 0.55)
            let cap = warm ? 0.92 : 0.55
            if saturation <= cap, blueNotDominant, luminance >= 95 { white += 1 }
        }
        return Double(white) / Double(points.count)
    }

    private func boundaryPoints(of points: [(Int, Int)], size: Int) -> [CGPoint] {
        var members = [Bool](repeating: false, count: size * size)
        for point in points where point.0 >= 0 && point.0 < size && point.1 >= 0 && point.1 < size {
            members[point.1 * size + point.0] = true
        }
        var result: [CGPoint] = []
        for point in points {
            let x = point.0, y = point.1
            var edge = false
            for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] {
                if nx < 0 || nx >= size || ny < 0 || ny >= size { edge = true; break }
                if !members[ny * size + nx] { edge = true; break }
            }
            if edge { result.append(CGPoint(x: CGFloat(x), y: CGFloat(y))) }
        }
        return result
    }

    private func paddedMoonRect(_ rect: CGRect, image: CGImage) -> CGRect {
        let padding: CGFloat = 0.85
        var expanded = rect.insetBy(dx: -rect.width * padding / 2, dy: -rect.height * padding / 2)
        let minimum = CGFloat(min(image.width, image.height) / 8)
        if expanded.width < minimum {
            let delta = minimum - expanded.width
            expanded = expanded.insetBy(dx: -delta / 2, dy: -delta / 2)
        }
        return expanded.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height)).integral
    }
}

private extension CGImage {
    func transformed(by transform: CGAffineTransform) -> CGImage? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let ci = CIImage(cgImage: self).transformed(by: transform)
        let crop = CGRect(x: 0, y: 0, width: width, height: height)
        return CIContext(options: [.workingColorSpace: colorSpace]).createCGImage(ci, from: crop, format: .RGBA8, colorSpace: colorSpace)
    }
}

struct MoonDetectionThresholds {
    let luminance: Float
    let chroma: Float
    let fillMin: Double
    let aspectLow: Double
    let aspectHigh: Double
    let whiteRatio: Double

    /// 五档识别强度。1 = 只认干净的白月，5 = 超灵敏（偏灰的圆灯、被薄云压过的月亮都能认）。
    /// 数字不是装饰：每一档同时放宽亮度门槛、"白"的色度上限、圆度与填充下限、白像素占比。
    static func forSensitivity(_ raw: Int) -> MoonDetectionThresholds {
        switch min(5, max(1, raw)) {
        case 1: return MoonDetectionThresholds(luminance: 190, chroma: 60, fillMin: 0.34,
                                               aspectLow: 0.70, aspectHigh: 1.43, whiteRatio: 0.62)
        case 2: return MoonDetectionThresholds(luminance: 175, chroma: 80, fillMin: 0.30,
                                               aspectLow: 0.62, aspectHigh: 1.61, whiteRatio: 0.54)
        case 3: return MoonDetectionThresholds(luminance: 160, chroma: 105, fillMin: 0.27,
                                               aspectLow: 0.55, aspectHigh: 1.82, whiteRatio: 0.46)
        case 4: return MoonDetectionThresholds(luminance: 145, chroma: 130, fillMin: 0.23,
                                               aspectLow: 0.48, aspectHigh: 2.08, whiteRatio: 0.36)
        default: return MoonDetectionThresholds(luminance: 128, chroma: 165, fillMin: 0.18,
                                                aspectLow: 0.40, aspectHigh: 2.50, whiteRatio: 0.26)
        }
    }
}

