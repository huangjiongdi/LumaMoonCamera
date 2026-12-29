import Foundation
import CoreGraphics
import CoreImage
import Vision

struct MoonProcessingResult {
    let image: CGImage
    let moonDetected: Bool
    let framesFused: Int
}

final class MoonProcessor {
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private lazy var context = CIContext(options: [.workingColorSpace: colorSpace, .cacheIntermediates: false])

    func process(images: [CGImage]) -> MoonProcessingResult? {
        guard let originalBase = images.first else { return nil }
        // Three full-resolution captures plus aligned copies can exceed the per-app memory limit.
        // Align and fuse at a bounded working size; the selected SR pipeline runs afterwards.
        let fusionScale = min(1, 2048 / CGFloat(max(originalBase.width, originalBase.height)))
        let prepared = images.compactMap { image in
            autoreleasepool { resized(image, scale: fusionScale) }
        }
        guard let base = prepared.first else { return nil }
        var fused = base
        var fusedCount = 1
        if prepared.count > 1 {
            let baseRect = CGRect(x: 0, y: 0, width: base.width, height: base.height)
            var accumulated: CIImage?
            var successful: [CGImage] = [base]
            for image in prepared.dropFirst() {
                if image.width == base.width, image.height == base.height, let transform = alignmentTransform(base: base, floating: image) {
                    successful.append(image.transformed(by: transform) ?? image)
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
            }
        }
        if let moonRect = detectMoon(in: fused) {
            let padded = paddedMoonRect(moonRect, image: fused)
            if let cropped = fused.cropping(to: padded) {
                return MoonProcessingResult(image: cropped, moonDetected: true, framesFused: fusedCount)
            }
        }
        return MoonProcessingResult(image: fused, moonDetected: false, framesFused: fusedCount)
    }

    private func alignmentTransform(base: CGImage, floating: CGImage) -> CGAffineTransform? {
        autoreleasepool {
            let scale = min(1, 1024 / CGFloat(max(base.width, base.height)))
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

    private func detectMoon(in image: CGImage) -> CGRect? {
        let size = 128
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: size * size * 4)
        var visited = [Bool](repeating: false, count: size * size)
        var best: (rect: CGRect, score: Double)?

        for start in 0..<(size * size) where !visited[start] {
            let offset = start * 4
            let r = Float(pixels[offset]), g = Float(pixels[offset + 1]), b = Float(pixels[offset + 2])
            let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let chroma = max(r, max(g, b)) - min(r, min(g, b))
            if luminance < 175 || chroma > 95 { visited[start] = true; continue }
            var stack = [start]
            var points: [(Int, Int)] = []
            var luminanceSum = 0.0
            visited[start] = true
            while let index = stack.popLast() {
                let x = index % size, y = index / size
                points.append((x, y))
                let p = index * 4
                luminanceSum += Double(0.2126 * Float(pixels[p]) + 0.7152 * Float(pixels[p + 1]) + 0.0722 * Float(pixels[p + 2]))
                let neighbors = [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                for (nx, ny) in neighbors where nx >= 0 && nx < size && ny >= 0 && ny < size {
                    let next = ny * size + nx
                    if visited[next] { continue }
                    visited[next] = true
                    let q = next * 4
                    let rr = Float(pixels[q]), gg = Float(pixels[q + 1]), bb = Float(pixels[q + 2])
                    let l = 0.2126 * rr + 0.7152 * gg + 0.0722 * bb
                    let c = max(rr, max(gg, bb)) - min(rr, min(gg, bb))
                    if l >= 165 && c <= 105 { stack.append(next) }
                }
            }
            guard points.count >= 6, points.count < size * size / 3 else { continue }
            let xs = points.map(\.0), ys = points.map(\.1)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { continue }
            let width = maxX - minX + 1, height = maxY - minY + 1
            let aspect = Double(width) / Double(height)
            let fill = Double(points.count) / Double(width * height)
            guard aspect > 0.48 && aspect < 2.1 && fill > 0.28 else { continue }
            let centerDistance = hypot(Double(minX + maxX) / 2 - 64, Double(minY + maxY) / 2 - 64)
            let mean = luminanceSum / Double(points.count)
            let score = mean * sqrt(Double(points.count)) * fill / (1 + centerDistance / 180)
            if score > best?.score ?? 0 {
                let rect = CGRect(x: CGFloat(minX) / 128, y: CGFloat(minY) / 128, width: CGFloat(width) / 128, height: CGFloat(height) / 128)
                best = (rect, score)
            }
        }
        guard let normalized = best?.rect else { return nil }
        // The downsampling context has a bottom-left coordinate system.
        return CGRect(x: normalized.origin.x * CGFloat(image.width), y: (1 - normalized.origin.y - normalized.height) * CGFloat(image.height), width: normalized.width * CGFloat(image.width), height: normalized.height * CGFloat(image.height)).integral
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
