import Foundation
import CoreGraphics
import CoreImage
import Vision
import UIKit

/// Handheld EIS for high zoom: a short burst is registered against the first frame with
/// translational estimation, then averaged. Averaging N aligned frames cancels random
/// shakiness (and sensor noise) instead of merely sharpening it.
enum FrameAligner {
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    struct Result {
        let image: CGImage
        let fusedFrames: Int
        let averageShiftPixels: CGFloat
    }

    static func fuse(_ images: [CGImage], context: CIContext) -> Result? {
        guard let base = images.first else { return nil }
        guard images.count > 1 else {
            return Result(image: base, fusedFrames: 1, averageShiftPixels: 0)
        }
        var shifted: [(CGImage, CGFloat)] = [(base, 0)]
        var totalShift: CGFloat = 0
        for candidate in images.dropFirst() {
            guard let scaled = matching(candidate, size: CGSize(width: base.width, height: base.height), context: context) else { continue }
            guard let shift = translation(from: base, to: scaled) else { continue }
            // Anything past a tenth of the frame is a different composition, not shake.
            guard abs(shift.dx) < CGFloat(base.width) * 0.1, abs(shift.dy) < CGFloat(base.height) * 0.1 else { continue }
            totalShift += hypot(shift.dx, shift.dy)
            if let aligned = apply(shift: (dx: -shift.dx, dy: -shift.dy), to: scaled, context: context) {
                shifted.append((aligned, hypot(shift.dx, shift.dy)))
            }
        }
        guard shifted.count > 1 else {
            return Result(image: base, fusedFrames: 1, averageShiftPixels: 0)
        }
        guard let fused = average(shifted.map(\.0)) else {
            return Result(image: base, fusedFrames: 1, averageShiftPixels: 0)
        }
        return Result(image: fused,
                      fusedFrames: shifted.count,
                      averageShiftPixels: totalShift / CGFloat(shifted.count - 1))
    }

    private static func translation(from base: CGImage, to floating: CGImage) -> (dx: CGFloat, dy: CGFloat)? {
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: base, options: [:])
        let handler = VNImageRequestHandler(cgImage: floating, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let observation = request.results?.first as? VNImageTranslationAlignmentObservation else {
            return nil
        }
        let t = observation.alignmentTransform
        return (t.tx, t.ty)
    }

    private static func apply(shift: (dx: CGFloat, dy: CGFloat), to image: CGImage, context: CIContext) -> CGImage? {
        let source = CIImage(cgImage: image)
        let moved = source.transformed(by: CGAffineTransform(translationX: shift.dx, y: shift.dy))
        let extent = source.extent
        // Reflect the border back in so the shifted edge is not a black seam.
        let filled = moved.clampedToExtent().cropped(to: extent)
        return context.createCGImage(filled, from: extent, format: .RGBA8, colorSpace: colorSpace)
    }

    private static func matching(_ image: CGImage, size: CGSize, context: CIContext) -> CGImage? {
        if CGFloat(image.width) == size.width, CGFloat(image.height) == size.height { return image }
        let scale = max(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let scaled = CIImage(cgImage: image).applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: scale,
            kCIInputAspectRatioKey: 1
        ])
        return context.createCGImage(scaled, from: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: colorSpace)
    }

    private static func average(_ images: [CGImage]) -> CGImage? {
        guard let first = images.first else { return nil }
        let width = first.width
        let height = first.height
        guard let canvas = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        canvas.setFillColor(UIColor.black.cgColor)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let alpha = 1.0 / CGFloat(images.count)
        for image in images {
            canvas.setAlpha(alpha)
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return canvas.makeImage()
    }
}
