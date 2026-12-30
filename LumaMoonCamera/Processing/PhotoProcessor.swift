import Foundation
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import UIKit

struct ProcessedPhoto {
    let data: Data
    let thumbnail: UIImage?
    let warning: String?
    let usedModel: Bool
    let modelName: String
}

actor PhotoProcessor {
    private let engine = SuperResolutionEngine()
    private let moonProcessor = MoonProcessor()
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private lazy var context = CIContext(options: [.workingColorSpace: colorSpace, .cacheIntermediates: false])

    func process(images: [Data], options: ProcessingOptions, progress: @escaping (Double) -> Void) async throws -> ProcessedPhoto {
        guard !images.isEmpty else { throw ProcessingError.invalidImage }
        progress(0.02)
        var decoded = try images.map { data in
            try autoreleasepool {
                try decode(data, maximumDimension: options.mode == .moon ? 2048 : nil)
            }
        }
        var warning: String?

        if options.mode == .moon {
            progress(0.08)
            let frames = Array(decoded.prefix(3))
            if let moon = moonProcessor.process(images: frames) {
                decoded = [moon.image]
                if !moon.moonDetected {
                    warning = "未稳定识别月面，已保留原构图并完成增强"
                } else if moon.framesFused > 1 {
                    warning = "已融合 \(moon.framesFused) 帧并保存月面照片"
                }
            } else {
                warning = "月面融合失败，已用单帧继续处理"
            }
        }
        guard var source = decoded.first else { throw ProcessingError.invalidImage }
        if options.extraDigitalCrop > 1.001 {
            source = try centerCrop(source, factor: options.extraDigitalCrop)
        }
        progress(0.12)

        let model = options.model
        var processingTuning = options.tuning
        if options.mode == .moon {
            processingTuning.noiseReduction = min(0.75, max(0.3, processingTuning.noiseReduction))
            processingTuning.sharpening = min(0.85, max(0.55, processingTuning.sharpening))
        } else if options.extraDigitalCrop > 4 {
            // Extreme crops need conservative denoising and stronger edge readability, without
            // claiming that synthesized texture is sensor-recorded detail.
            processingTuning.noiseReduction = min(0.75, max(0.35, processingTuning.noiseReduction))
            processingTuning.sharpening = min(0.8, max(0.45, processingTuning.sharpening))
        }
        let output: CGImage
        var didUseModel = false
        do {
            output = try engine.process(source, resolution: options.resolution, model: model, tuning: processingTuning, progress: { value in
                progress(0.12 + value * 0.78)
            })
            didUseModel = true
        } catch {
            let modelError = error
            do {
                output = try engine.fallbackProcess(source, resolution: options.resolution, tuning: processingTuning)
                warning = "\(model.displayName) 模型处理失败：\(modelError.localizedDescription)；已用兼容增强保存照片"
            } catch {
                output = source
                warning = "\(model.displayName) 模型处理失败：\(modelError.localizedDescription)；内存或编码资源不足，已保存未超分照片"
            }
        }

        progress(0.92)
        var finalImage = output
        if options.resolution.pixelCount > output.width * output.height {
            progress(0.93)
            if let upscaled = try? resample(output, pixelCount: options.resolution.pixelCount) {
                finalImage = upscaled
                let srPixels = Double(output.width * output.height) / 1_000_000
                warning = [warning, String(format: "%.0fMP 输出由 %.0fMP 超分母版上采样得到", Double(options.resolution.pixelCount) / 1_000_000, srPixels)]
                    .compactMap { $0 }.joined(separator: "；")
            } else {
                warning = [warning, "内存不足，已保存 \(Int(Double(output.width * output.height) / 1_000_000))MP 超分母版"]
                    .compactMap { $0 }.joined(separator: "；")
            }
        }
        let encoded = try encode(finalImage, jpeg: options.tuning.jpegInsteadOfHEIF, options: options, usedModel: didUseModel)
        if encoded.usedJPEGFallback && !options.tuning.jpegInsteadOfHEIF {
            warning = [warning, "HEIF 编码不可用，已改用 JPEG 保存"].compactMap { $0 }.joined(separator: "；")
        }
        let thumbnail = makeThumbnail(finalImage)
        progress(1)
        return ProcessedPhoto(
            data: encoded.data,
            thumbnail: thumbnail,
            warning: warning,
            usedModel: didUseModel,
            modelName: model.displayName
        )
    }

    func handleMemoryWarning() {
        engine.removeCachedModels()
    }

    private func decode(_ data: Data, maximumDimension: CGFloat? = nil) throws -> CGImage {
        if let maximumDimension {
            // Downsample while decoding. Rasterising a full 48 MP capture and then shrinking it
            // peaks at several hundred MB per frame and is what killed the moon mode.
            let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            if let source {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: Int(maximumDimension)
                ]
                if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    return thumbnail
                }
            }
        }
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { throw ProcessingError.invalidImage }
        let extent = image.extent.integral
        guard let output = context.createCGImage(image, from: extent, format: .RGBA8, colorSpace: colorSpace) else { throw ProcessingError.invalidImage }
        if let maximumDimension, max(output.width, output.height) > Int(maximumDimension) {
            let scale = maximumDimension / CGFloat(max(output.width, output.height))
            let width = max(1, Int((CGFloat(output.width) * scale).rounded()))
            let height = max(1, Int((CGFloat(output.height) * scale).rounded()))
            let scaled = CIImage(cgImage: output).applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: scale,
                kCIInputAspectRatioKey: 1
            ])
            guard let resized = context.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: colorSpace) else {
                throw ProcessingError.invalidImage
            }
            return resized
        }
        return output
    }

    /// Resamples a rendered super-resolution master up to the requested pixel count.
    /// Returns nil instead of trapping when the target canvas is too large for memory.
    private func resample(_ image: CGImage, pixelCount: Int) throws -> CGImage? {
        let aspect = Double(image.width) / Double(image.height)
        let width = Int((Double(pixelCount) * aspect).squareRoot().rounded()) & ~1
        let height = max(2, Int((Double(width) / aspect).rounded()) & ~1)
        guard width <= 16_384, height <= 16_384 else { return nil }
        let byteCount = width * height * 4
        let budget = Int(ProcessInfo.processInfo.physicalMemory) / 3
        guard byteCount < budget else { return nil }
        guard let canvas = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        canvas.interpolationQuality = .high
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return canvas.makeImage()
    }

    private func centerCrop(_ image: CGImage, factor: CGFloat) throws -> CGImage {        let width = CGFloat(image.width) / factor
        let height = CGFloat(image.height) / factor
        let rect = CGRect(x: (CGFloat(image.width) - width) / 2, y: (CGFloat(image.height) - height) / 2, width: width, height: height).integral
        guard let cropped = image.cropping(to: rect) else { throw ProcessingError.tileFailed }
        return cropped
    }

    private func encode(_ image: CGImage, jpeg: Bool, options: ProcessingOptions, usedModel: Bool) throws -> (data: Data, usedJPEGFallback: Bool) {
        if !jpeg, let data = encode(image, type: .heic, quality: 0.94, options: options, usedModel: usedModel) {
            return (data, false)
        }
        if let data = encode(image, type: .jpeg, quality: 0.95, options: options, usedModel: usedModel) {
            return (data, true)
        }
        throw ProcessingError.encodingFailed
    }

    private func encode(_ image: CGImage, type: UTType, quality: CGFloat, options: ProcessingOptions, usedModel: Bool) -> Data? {
        autoreleasepool { () -> Data? in
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
            let modeName: String
            switch options.mode {
            case .photo: modeName = "photo"
            case .superPixel: modeName = "super-pixel"
            case .moon: modeName = "moon"
            }
            let comment = "LumaMoonCamera | mode=\(modeName) | model=\(options.model.id) | engine=\(usedModel ? "coreml" : "compatibility-fallback") | displayZoom=\(String(format: "%.3f", Double(options.displayZoom)))x | nativeZoom=\(String(format: "%.3f", Double(options.nativeZoom)))x | softwareCrop=\(String(format: "%.3f", Double(options.extraDigitalCrop)))x | output=\(image.width)x\(image.height) | frames=\(options.frameCount) | detail=\(options.model.isGenerative ? "estimated-generative" : "estimated-conservative")"

            var metadata = options.sourceMetadata
            var tiff = metadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            tiff[kCGImagePropertyTIFFImageDescription as String] = comment
            metadata[kCGImagePropertyTIFFDictionary as String] = tiff

            var exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
            exif[kCGImagePropertyExifPixelXDimension as String] = image.width
            exif[kCGImagePropertyExifPixelYDimension as String] = image.height
            exif[kCGImagePropertyExifUserComment as String] = comment
            metadata[kCGImagePropertyExifDictionary as String] = exif
            metadata[kCGImagePropertyPixelWidth as String] = image.width
            metadata[kCGImagePropertyPixelHeight as String] = image.height
            metadata[kCGImagePropertyOrientation as String] = 1

            var destinationOptions = metadata
            destinationOptions[kCGImageDestinationLossyCompressionQuality as String] = quality
            destinationOptions[kCGImageDestinationMergeMetadata as String] = true

            // Add an equivalent XMP EXIF UserComment as well as the classic EXIF dictionary.
            // MergeMetadata preserves the capture-time tags supplied by AVCapturePhoto.
            let xmp = CGImageMetadataCreateMutable()
            CGImageMetadataRegisterNamespaceForPrefix(xmp, "http://ns.adobe.com/exif/1.0/" as CFString, "exif" as CFString, nil)
            if CGImageMetadataSetValueWithPath(xmp, nil, "exif:UserComment" as CFString, comment as CFString) {
                destinationOptions[kCGImageDestinationMetadata as String] = xmp
            }
            CGImageDestinationAddImage(destination, image, destinationOptions as CFDictionary)
            return CGImageDestinationFinalize(destination) ? (data as Data) : nil
        }
    }

    private func makeThumbnail(_ image: CGImage) -> UIImage? {
        let maximum: CGFloat = 360
        let scale = min(maximum / CGFloat(image.width), maximum / CGFloat(image.height), 1)
        let width = max(1, Int(CGFloat(image.width) * scale))
        let height = max(1, Int(CGFloat(image.height) * scale))
        let ci = CIImage(cgImage: image).applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        guard let small = context.createCGImage(ci, from: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: colorSpace) else { return nil }
        return UIImage(cgImage: small)
    }
}
