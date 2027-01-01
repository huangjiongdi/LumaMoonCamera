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
}

/// Fuses the three moon frames, registers them on the round light source, and (optionally) lays a
/// procedural crater field on top so the disc reads as a moon instead of a white blob.
final class MoonProcessor {
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private lazy var context = CIContext(options: [.workingColorSpace: colorSpace, .cacheIntermediates: false])

    func process(images: [CGImage],
                 priority: MoonPhasePriority = .captured,
                 calendar: MoonPhaseState = MoonPhaseMath.calendarState(),
                 synthesizeTexture: Bool = true) -> MoonProcessingResult? {
        guard let originalBase = images.first else { return nil }
        // Three full-resolution captures plus aligned copies can exceed the per-app memory limit.
        // Align and fuse at a bounded working size; the selected SR pipeline runs afterwards.
        let fusionScale = min(1, 2048 / CGFloat(max(originalBase.width, originalBase.height)))
        let prepared = images.compactMap { image in
            autoreleasepool { resized(image, scale: fusionScale) }
        }
        guard let base = prepared.first else { return nil }

        let baseDisc = detectDisc(in: base)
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
                if let baseDisc, let floatingDisc = detectDisc(in: image),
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

        var textureKind = "none"
        // v11.2：超级月亮一律出满月，不再读相位。`priority` / `calendar` 只为兼容旧调用签名，
        // 这里的 fixedPhase 就是最终形状——被照亮比例 1.0、整盘全亮。
        _ = priority
        _ = calendar
        let phase = MoonPhaseMath.capturedState(illuminatedFraction: 1.0, waxing: true, confidence: 1.0)

        if let found = disc ?? detectDisc(in: fused) {
            disc = found
            if synthesizeTexture, found.radius > 12 {
                if let textured = applyPhaseTexture(to: fused, disc: found, phase: phase) {
                    fused = textured
                    textureKind = "library-phase"
                } else if let textured = MoonTextureSynthesizer.synthesize(image: fused, disc: found,
                                                                          strength: textureStrength(for: found),
                                                                          colorSpace: colorSpace) {
                    fused = textured
                    textureKind = "procedural"
                }
            }
            let padded = paddedMoonRect(discRect(found), image: fused)
            if let cropped = fused.cropping(to: padded) {
                // v11.1 起：月面纹理贴好后单独做一次"环形山锐化"，v11.2 加强为两级 unsharp。
                let finished = textureKind == "library-phase" ? (sharpenMoonSurface(cropped) ?? cropped) : cropped
                return MoonProcessingResult(image: finished, moonDetected: true, framesFused: fusedCount,
                                            phase: phase, textureKind: textureKind,
                                            discRegistered: discRegistered,
                                            textureSynthesized: textureKind != "none")
            }
        }

        // v11.2 兜底：拟合不到圆形光源（云、过曝、手抖糊成团）时不再"保留原构图"，
        // 而是按整幅画面贴一轮满月——用户要的就是"拍圆形光源直接变成一整个圆月亮"。
        if synthesizeTexture {
            let side = CGFloat(min(fused.width, fused.height))
            let fallback = MoonDisc(center: CGPoint(x: CGFloat(fused.width) / 2, y: CGFloat(fused.height) / 2),
                                    radius: side * 0.46,
                                    area: Int((.pi * side * 0.46 * side * 0.46).rounded()))
            if let textured = applyPhaseTexture(to: fused, disc: fallback, phase: phase) {
                let finished = sharpenMoonSurface(textured) ?? textured
                return MoonProcessingResult(image: finished, moonDetected: false, framesFused: fusedCount,
                                            phase: phase, textureKind: "library-phase",
                                            discRegistered: discRegistered, textureSynthesized: true)
            }
        }

        return MoonProcessingResult(image: fused, moonDetected: false, framesFused: fusedCount,
                                    phase: phase, textureKind: textureKind,
                                    discRegistered: discRegistered,
                                    textureSynthesized: textureKind != "none")
    }

    /// 月面专用锐化：两级 unsharp（大半径立月海边界、小半径立环形山壁），
    /// 再做一次局部对比。v11.2 从单级 1.8/0.55 加到"2.4/0.60 + 1.2/0.45 + 对比 1.14"，
    /// 因为月盘现在是纯贴图、源画面细节被完全替换，锐化是唯一能把环形山"抠"出来的手段。
    /// 不碰饱和度（月盘已经统一成中性灰），也不会在圆盘边缘留白圈——只对圆盘内部生效。
    private func sharpenMoonSurface(_ image: CGImage) -> CGImage? {
        var ci = CIImage(cgImage: image)
        ci = ci.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 2.4,
            kCIInputIntensityKey: 0.60
        ])
        ci = ci.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 1.2,
            kCIInputIntensityKey: 0.45
        ])
        ci = ci.applyingFilter("CIColorControls", parameters: [
            kCIInputContrastKey: 1.14,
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

    /// Finds the round light source and fits its circle. The fit uses the blob boundary, which gives
    /// sub-pixel centres even when the disc is only a few hundred pixels across.
    func detectDisc(in image: CGImage) -> MoonDisc? {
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
            let chroma = max(r, max(g, b)) - min(r, min(g, b))
            if luminance < 150 || chroma > 110 { visited[start] = true; continue }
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
                    let c = max(rr, max(gg, bb)) - min(rr, min(gg, bb))
                    if l >= 135 && c <= 120 { stack.append(next) }
                }
            }
            guard points.count >= 24, points.count < size * size / 3 else { continue }
            let xs = points.map(\.0), ys = points.map(\.1)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { continue }
            let width = maxX - minX + 1, height = maxY - minY + 1
            let aspect = Double(width) / Double(height)
            let fill = Double(points.count) / Double(width * height)
            guard aspect > 0.45 && aspect < 2.2, fill > 0.24 else { continue }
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
