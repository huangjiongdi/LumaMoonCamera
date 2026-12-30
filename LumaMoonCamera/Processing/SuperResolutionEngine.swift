import Foundation
import CoreML
import CoreImage
import CoreGraphics
import ImageIO
import UIKit

final class SuperResolutionEngine {
    private let tileSize = 128
    private let overlap = 12
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private lazy var context = CIContext(options: [
        .workingColorSpace: colorSpace,
        .cacheIntermediates: false
    ])
    private var cachedModels: [String: MLModel] = [:]

    func process(
        _ source: CGImage,
        resolution: OutputResolution,
        model definition: SuperResolutionModelDefinition,
        tuning: CaptureTuning,
        progress: @escaping (Double) -> Void
    ) throws -> CGImage {
        let model = try loadModel(definition)
        // Rendering 100–200 MP directly needs a 0.8 GB canvas and 20k+ tiles, which reads as a
        // frozen progress bar on device. Super-resolve on a bounded canvas instead; the caller
        // resamples to the requested pixel count afterwards.
        let rendered = OutputResolution(rawValue: min(resolution.rawValue, 48)) ?? .mp48
        let workingSource = try prepareSource(source, resolution: rendered, modelScale: definition.scale)
        progress(0.02)
        return try renderTiled(source: workingSource, resolution: rendered, tuning: tuning, progress: progress) { [self] input in
            try predict(model: model, input: input)
        }
    }

    func fallbackProcess(
        _ source: CGImage,
        resolution: OutputResolution,
        tuning: CaptureTuning
    ) throws -> CGImage {
        try renderTiled(source: source, resolution: resolution, tuning: tuning, progress: { _ in }) { [self] input in
            let image = CIImage(cvPixelBuffer: input)
            guard let output = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colorSpace) else {
                throw ProcessingError.encodingFailed
            }
            return output
        }
    }

    func removeCachedModels() {
        cachedModels.removeAll()
    }

    private func renderTiled(
        source: CGImage,
        resolution: OutputResolution,
        tuning: CaptureTuning,
        progress: @escaping (Double) -> Void,
        inference: (CVPixelBuffer) throws -> CGImage
    ) throws -> CGImage {
        guard source.width > 0, source.height > 0 else { throw ProcessingError.invalidImage }
        let target = try targetDimensions(source: source, pixelCount: resolution.pixelCount)
        let byteCount = target.width * target.height * 4
        guard target.width <= 16_384, target.height <= 16_384, byteCount <= 850_000_000 else {
            throw ProcessingError.insufficientMemory
        }
        guard let canvas = CGContext(
            data: nil,
            width: target.width,
            height: target.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw ProcessingError.insufficientMemory }

        canvas.interpolationQuality = .high
        canvas.setFillColor(UIColor.black.cgColor)
        canvas.fill(CGRect(x: 0, y: 0, width: target.width, height: target.height))

        let scaleX = CGFloat(target.width) / CGFloat(source.width)
        let scaleY = CGFloat(target.height) / CGFloat(source.height)
        let coreStep = tileSize - overlap * 2
        let columns = Int(ceil(Double(source.width) / Double(coreStep)))
        let rows = Int(ceil(Double(source.height) / Double(coreStep)))
        let total = columns * rows
        var completed = 0
        let imageBounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)

        for coreY in stride(from: 0, to: source.height, by: coreStep) {
            for coreX in stride(from: 0, to: source.width, by: coreStep) {
                try Task.checkCancellation()
                let core = CGRect(
                    x: coreX,
                    y: coreY,
                    width: min(coreStep, source.width - coreX),
                    height: min(coreStep, source.height - coreY)
                )
                let tileRect = core.insetBy(dx: CGFloat(-overlap), dy: CGFloat(-overlap)).intersection(imageBounds).integral
                guard !tileRect.isNull, !tileRect.isEmpty, let tile = source.cropping(to: tileRect) else {
                    throw ProcessingError.tileFailed
                }

                try autoreleasepool {
                    let input = try makeInputBuffer(tile: tile, tuning: tuning)
                    let output = try inference(input)
                    let modelScaleX = CGFloat(output.width) / CGFloat(tileSize)
                    let modelScaleY = CGFloat(output.height) / CGFloat(tileSize)
                    guard modelScaleX > 0, modelScaleY > 0 else { throw ProcessingError.modelOutputInvalid }
                    let offsetX = core.minX - tileRect.minX
                    let offsetY = core.minY - tileRect.minY
                    let keep = CGRect(
                        x: offsetX * modelScaleX,
                        y: offsetY * modelScaleY,
                        width: core.width * modelScaleX,
                        height: core.height * modelScaleY
                    ).integral
                    guard let useful = output.cropping(to: keep) else { throw ProcessingError.modelOutputInvalid }

                    // Computing both edges independently makes neighboring destinations meet exactly.
                    let left = (core.minX * scaleX).rounded()
                    let right = (core.maxX * scaleX).rounded()
                    let top = (core.minY * scaleY).rounded()
                    let bottom = (core.maxY * scaleY).rounded()
                    let destinationY = CGFloat(target.height) - bottom
                    canvas.draw(useful, in: CGRect(x: left, y: destinationY, width: right - left, height: bottom - top))
                }

                completed += 1
                if completed == 1 || completed % 4 == 0 || completed == total {
                    progress(Double(completed) / Double(max(1, total)) * 0.92)
                }
            }
        }
        guard let image = canvas.makeImage() else { throw ProcessingError.encodingFailed }
        progress(0.96)
        return image
    }

    private func loadModel(_ definition: SuperResolutionModelDefinition) throws -> MLModel {
        if let cached = cachedModels[definition.id] { return cached }
        cachedModels.removeAll()
        guard let url = Bundle.main.url(forResource: definition.id, withExtension: "mlmodelc") else {
            throw ProcessingError.modelUnavailable(definition.displayName)
        }
        let configuration = MLModelConfiguration()
        if definition.id.hasPrefix("SwinIR_Real") || definition.id == "SwinIR_Classical_x4" {
            // These GAN/classical transformers can emit non-finite values through low-precision
            // GPU/ANE accumulation. Keep them on the CPU/GPU path with full-precision accumulation.
            configuration.computeUnits = .cpuAndGPU
            configuration.allowLowPrecisionAccumulationOnGPU = false
        } else {
            configuration.computeUnits = .all
            configuration.allowLowPrecisionAccumulationOnGPU = true
        }
        let model = try MLModel(contentsOf: url, configuration: configuration)
        cachedModels[definition.id] = model
        return model
    }

    private func makeInputBuffer(tile: CGImage, tuning: CaptureTuning) throws -> CVPixelBuffer {
        let buffer = try pixelBuffer(width: tileSize, height: tileSize)
        var image = CIImage(cgImage: tile)
        let canvas = CGRect(x: 0, y: 0, width: tileSize, height: tileSize)
        // CIImage uses a bottom-left origin, while CGImage cropping uses top-left pixels.
        // Place partial tiles at the top and extend real edge pixels instead of adding a black
        // border, which can destabilize transformer/GAN models on tiny high-zoom crops.
        image = image.transformed(by: CGAffineTransform(translationX: 0, y: CGFloat(tileSize - tile.height)))
        image = image.clampedToExtent().cropped(to: canvas)
        if tuning.noiseReduction > 0.05 {
            image = image.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": 0.006 + tuning.noiseReduction * 0.018,
                "inputSharpness": 0.35 + tuning.sharpening * 0.4
            ])
        }
        if tuning.sharpening > 0.02 {
            image = image.applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: 0.65,
                kCIInputIntensityKey: min(0.35, tuning.sharpening * 0.35)
            ])
        }
        context.render(image.cropped(to: canvas), to: buffer, bounds: canvas, colorSpace: colorSpace)
        return buffer
    }

    private func predict(model: MLModel, input: CVPixelBuffer) throws -> CGImage {
        guard let inputName = model.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .image })?.key
            ?? model.modelDescription.inputDescriptionsByName.first?.key else {
            throw ProcessingError.modelOutputInvalid
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: input)])
        let prediction = try model.prediction(from: provider)
        let features = prediction.featureNames.lazy.compactMap { prediction.featureValue(for: $0) }
        if let feature = features.first(where: { $0.type == .image }), let buffer = feature.imageBufferValue {
            return try cgImage(from: buffer)
        }
        if let feature = features.first(where: { $0.type == .multiArray }), let array = feature.multiArrayValue {
            return try image(from: array)
        }
        throw ProcessingError.modelOutputInvalid
    }

    private func cgImage(from buffer: CVPixelBuffer) throws -> CGImage {
        let image = CIImage(cvPixelBuffer: buffer)
        guard let output = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colorSpace) else {
            throw ProcessingError.modelOutputInvalid
        }
        return output
    }

    private func image(from array: MLMultiArray) throws -> CGImage {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        let width: Int
        let height: Int
        let channels: Int
        let channelsFirst: Bool
        let channelStride: Int
        let yStride: Int
        let xStride: Int

        if shape.count == 4, shape[0] == 1 {
            channelsFirst = shape[1] == 3 || shape[1] == 4
            channels = channelsFirst ? shape[1] : shape[3]
            height = channelsFirst ? shape[2] : shape[1]
            width = channelsFirst ? shape[3] : shape[2]
            channelStride = channelsFirst ? strides[1] : strides[3]
            yStride = strides[channelsFirst ? 2 : 1]
            xStride = strides[channelsFirst ? 3 : 2]
        } else if shape.count == 3 {
            channelsFirst = shape[0] == 3 || shape[0] == 4
            channels = channelsFirst ? shape[0] : shape[2]
            height = channelsFirst ? shape[1] : shape[0]
            width = channelsFirst ? shape[2] : shape[1]
            channelStride = strides[channelsFirst ? 0 : 2]
            yStride = strides[channelsFirst ? 1 : 0]
            xStride = strides[channelsFirst ? 2 : 1]
        } else {
            throw ProcessingError.modelOutputInvalid
        }
        guard channels >= 3, width > 0, height > 0, width <= 4096, height <= 4096 else {
            throw ProcessingError.modelOutputInvalid
        }

        let buffer = try pixelBuffer(width: width, height: height)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
            throw ProcessingError.modelOutputInvalid
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let pointer = array.dataPointer

        func value(_ channel: Int, _ y: Int, _ x: Int) -> Float {
            let offset = channel * channelStride + y * yStride + x * xStride
            switch array.dataType {
            case .float32:
                return pointer.advanced(by: offset * 4).assumingMemoryBound(to: Float.self).pointee
            case .float16:
                let bits = pointer.advanced(by: offset * 2).assumingMemoryBound(to: UInt16.self).pointee
                return Float(Float16(bitPattern: bits))
            case .double:
                return Float(pointer.advanced(by: offset * 8).assumingMemoryBound(to: Double.self).pointee)
            default:
                return 0
            }
        }

        for y in 0..<height {
            for x in 0..<width {
                let red = value(0, y, x)
                let green = value(1, y, x)
                let blue = value(2, y, x)
                guard red.isFinite, green.isFinite, blue.isFinite else {
                    throw ProcessingError.modelOutputInvalid
                }
                let r = UInt8(clamping: Int((max(0, min(1, red)) * 255).rounded()))
                let g = UInt8(clamping: Int((max(0, min(1, green)) * 255).rounded()))
                let b = UInt8(clamping: Int((max(0, min(1, blue)) * 255).rounded()))
                let pixel = base + y * bytesPerRow + x * 4
                pixel[0] = b
                pixel[1] = g
                pixel[2] = r
                pixel[3] = 255
            }
        }
        return try cgImage(from: buffer)
    }

    private func pixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let result = buffer else { throw ProcessingError.insufficientMemory }
        return result
    }

    static func workingDimensions(
        sourceWidth: Int,
        sourceHeight: Int,
        targetPixels: Int,
        modelScale: Int
    ) -> (width: Int, height: Int) {
        let sourcePixels = Double(sourceWidth * sourceHeight)
        let scaleSquared = Double(max(1, modelScale * modelScale))
        let budget = min(12_000_000, Double(targetPixels) / scaleSquared)
        guard sourcePixels > budget, budget > 0 else { return (sourceWidth, sourceHeight) }
        let factor = sqrt(budget / sourcePixels)
        return (
            max(2, Int((Double(sourceWidth) * factor).rounded()) & ~1),
            max(2, Int((Double(sourceHeight) * factor).rounded()) & ~1)
        )
    }

    private func prepareSource(_ source: CGImage, resolution: OutputResolution, modelScale: Int) throws -> CGImage {
        let dimensions = Self.workingDimensions(
            sourceWidth: source.width,
            sourceHeight: source.height,
            targetPixels: resolution.pixelCount,
            modelScale: modelScale
        )
        guard dimensions.width != source.width || dimensions.height != source.height else { return source }
        let image = CIImage(cgImage: source).applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: CGFloat(dimensions.width) / CGFloat(source.width),
            kCIInputAspectRatioKey: 1
        ])
        guard let resized = context.createCGImage(
            image,
            from: CGRect(x: 0, y: 0, width: dimensions.width, height: dimensions.height),
            format: .RGBA8,
            colorSpace: colorSpace
        ) else { throw ProcessingError.insufficientMemory }
        return resized
    }

    private func targetDimensions(source: CGImage, pixelCount: Int) throws -> (width: Int, height: Int) {
        let sourcePixels = Double(source.width) * Double(source.height)
        let factor = sqrt(Double(pixelCount) / sourcePixels)
        var width = max(2, Int((Double(source.width) * factor).rounded()) & ~1)
        var height = max(2, Int((Double(source.height) * factor).rounded()) & ~1)
        if max(width, height) > 16_384 {
            let reduction = 16_384.0 / Double(max(width, height))
            width = max(2, Int(Double(width) * reduction) & ~1)
            height = max(2, Int(Double(height) * reduction) & ~1)
        }
        guard width > 0, height > 0 else { throw ProcessingError.invalidImage }
        return (width, height)
    }
}

enum ProcessingError: LocalizedError {
    case invalidImage
    case insufficientMemory
    case tileFailed
    case modelUnavailable(String)
    case modelOutputInvalid
    case encodingFailed
    case photoLibraryDenied

    var errorDescription: String? {
        switch self {
        case .invalidImage: return "照片数据无效，请重新拍摄"
        case .insufficientMemory: return "可用内存不足，请关闭后台应用或改用较低像素"
        case .tileFailed: return "照片分块读取失败，请重新拍摄"
        case .modelUnavailable(let name): return "\(name) 模型未能加载"
        case .modelOutputInvalid: return "模型输出格式异常，请切换模型重试"
        case .encodingFailed: return "照片编码失败，请改用 JPEG 或较低像素"
        case .photoLibraryDenied: return "未获得相册写入权限"
        }
    }
}
