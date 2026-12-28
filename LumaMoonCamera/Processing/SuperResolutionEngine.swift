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

    func process(_ source: CGImage, resolution: OutputResolution, model definition: SuperResolutionModelDefinition, tuning: CaptureTuning, progress: @escaping (Double) -> Void) throws -> CGImage {
        guard source.width > 0, source.height > 0 else { throw ProcessingError.invalidImage }
        let target = try targetDimensions(source: source, pixelCount: resolution.pixelCount)
        let bytes = target.width * target.height * 4
        guard target.width <= 16_384, target.height <= 16_384, bytes <= 850_000_000 else {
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

        let scaleX = CGFloat(target.width) / CGFloat(source.width)
        let scaleY = CGFloat(target.height) / CGFloat(source.height)
        canvas.interpolationQuality = .high
        canvas.setFillColor(UIColor.black.cgColor)
        canvas.fill(CGRect(x: 0, y: 0, width: target.width, height: target.height))
        canvas.translateBy(x: 0, y: CGFloat(target.height))
        canvas.scaleBy(x: 1, y: -1)

        let model = try loadModel(definition)
        let step = tileSize - overlap * 2
        let xs = positions(length: source.width, step: step)
        let ys = positions(length: source.height, step: step)
        let total = xs.count * ys.count
        var completed = 0

        for y in ys {
            for x in xs {
                try Task.checkCancellation()
                let tileWidth = min(tileSize, source.width - x)
                let tileHeight = min(tileSize, source.height - y)
                let tileRect = CGRect(x: x, y: y, width: tileWidth, height: tileHeight)
                guard let tile = source.cropping(to: tileRect) else { throw ProcessingError.tileFailed }
                let left = x == 0 ? 0 : min(overlap, tileWidth / 4)
                let top = y == 0 ? 0 : min(overlap, tileHeight / 4)
                let right = x + tileWidth >= source.width ? 0 : min(overlap, tileWidth / 4)
                let bottom = y + tileHeight >= source.height ? 0 : min(overlap, tileHeight / 4)
                let core = CGRect(x: x + left, y: y + top, width: tileWidth - left - right, height: tileHeight - top - bottom)

                try autoreleasepool {
                    let input = try makeInputBuffer(tile: tile, tuning: tuning)
                    let output = try predict(model: model, input: input)
                    let modelScale = output.width / tileSize
                    guard modelScale > 0 else { throw ProcessingError.modelOutputInvalid }
                    let keep = CGRect(x: left * modelScale, y: top * modelScale, width: core.width * modelScale, height: core.height * modelScale).integral
                    guard let useful = output.cropping(to: keep) else { throw ProcessingError.modelOutputInvalid }
                    let destination = CGRect(x: core.origin.x * scaleX, y: core.origin.y * scaleY, width: core.width * scaleX, height: core.height * scaleY)
                    canvas.draw(useful, in: destination)
                }
                completed += 1
                if completed == 1 || completed % 4 == 0 || completed == total {
                    progress(Double(completed) / Double(total) * 0.92)
                }
            }
        }
        guard let image = canvas.makeImage() else { throw ProcessingError.encodingFailed }
        progress(0.96)
        return image
    }

    func fallbackProcess(_ source: CGImage, resolution: OutputResolution, tuning: CaptureTuning) throws -> CGImage {
        let target = try targetDimensions(source: source, pixelCount: resolution.pixelCount)
        var image = CIImage(cgImage: source)
        let scaleX = CGFloat(target.width) / CGFloat(source.width)
        let scaleY = CGFloat(target.height) / CGFloat(source.height)
        image = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scaleX, kCIInputAspectRatioKey: scaleY / scaleX])
        image = image.applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 1.4, kCIInputIntensityKey: min(0.8, tuning.sharpening)])
        let rect = CGRect(x: 0, y: 0, width: target.width, height: target.height)
        guard let result = context.createCGImage(image, from: rect, format: .RGBA8, colorSpace: colorSpace) else { throw ProcessingError.encodingFailed }
        return result
    }

    private func loadModel(_ definition: SuperResolutionModelDefinition) throws -> MLModel {
        if let cached = cachedModels[definition.id] { return cached }
        cachedModels.removeAll()
        autoreleasepool {}
        guard let url = Bundle.main.url(forResource: definition.id, withExtension: "mlmodelc") else {
            throw ProcessingError.modelUnavailable(definition.displayName)
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        configuration.allowLowPrecisionAccumulationOnGPU = true
        let model = try MLModel(contentsOf: url, configuration: configuration)
        cachedModels[definition.id] = model
        return model
    }

    private func makeInputBuffer(tile: CGImage, tuning: CaptureTuning) throws -> CVPixelBuffer {
        let buffer = try pixelBuffer(width: tileSize, height: tileSize)
        var image = CIImage(cgImage: tile)
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: tileSize, height: tileSize))
        image = image.composited(over: black)
        if tuning.noiseReduction > 0.05 {
            image = image.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": 0.006 + tuning.noiseReduction * 0.018,
                "inputSharpness": 0.35 + tuning.sharpening * 0.4
            ])
        }
        context.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: tileSize, height: tileSize), colorSpace: colorSpace)
        return buffer
    }

    private func predict(model: MLModel, input: CVPixelBuffer) throws -> CGImage {
        guard let inputName = model.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .image })?.key ?? model.modelDescription.inputDescriptionsByName.first?.key else {
            throw ProcessingError.modelOutputInvalid
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: input)])
        let prediction = try model.prediction(from: provider)
        if let feature = prediction.featureNames.lazy.compactMap({ prediction.featureValue(for: $0) }).first(where: { $0.type == .image }), let buffer = feature.imageBufferValue {
            let ci = CIImage(cvPixelBuffer: buffer)
            guard let image = context.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: colorSpace) else { throw ProcessingError.modelOutputInvalid }
            return image
        }
        if let feature = prediction.featureNames.lazy.compactMap({ prediction.featureValue(for: $0) }).first(where: { $0.type == .multiArray }), let array = feature.multiArrayValue {
            return try image(from: array)
        }
        throw ProcessingError.modelOutputInvalid
    }

    private func image(from array: MLMultiArray) throws -> CGImage {
        let shape = array.shape.map(\.intValue)
        guard shape.count == 4, shape[0] == 1 else { throw ProcessingError.modelOutputInvalid }
        let channelsFirst = shape[1] == 3 || shape[1] == 4
        let channels = channelsFirst ? shape[1] : shape[3]
        let height = channelsFirst ? shape[2] : shape[1]
        let width = channelsFirst ? shape[3] : shape[2]
        guard channels >= 3, width > 0, height > 0 else { throw ProcessingError.modelOutputInvalid }
        let buffer = try pixelBuffer(width: width, height: height)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { throw ProcessingError.modelOutputInvalid }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let pointer = array.dataPointer
        let strides = array.strides.map(\.intValue)

        func value(_ channel: Int, _ y: Int, _ x: Int) -> Float {
            let offset: Int
            if channelsFirst {
                offset = channel * strides[1] + y * strides[2] + x * strides[3]
            } else {
                offset = y * strides[1] + x * strides[2] + channel * strides[3]
            }
            switch array.dataType {
            case .float32: return pointer.advanced(by: offset * 4).assumingMemoryBound(to: Float.self).pointee
            case .float16: return Float(pointer.advanced(by: offset * 2).assumingMemoryBound(to: UInt16.self).pointee.float16Value)
            case .double: return Float(pointer.advanced(by: offset * 8).assumingMemoryBound(to: Double.self).pointee)
            default: return 0
            }
        }
        for y in 0..<height {
            for x in 0..<width {
                let r = UInt8(max(0, min(255, value(0, y, x) * 255)))
                let g = UInt8(max(0, min(255, value(1, y, x) * 255)))
                let b = UInt8(max(0, min(255, value(2, y, x) * 255)))
                let p = base + y * bytesPerRow + x * 4
                p[0] = b; p[1] = g; p[2] = r; p[3] = 255
            }
        }
        let ci = CIImage(cvPixelBuffer: buffer)
        guard let image = context.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: colorSpace) else { throw ProcessingError.modelOutputInvalid }
        return image
    }

    private func pixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let result = buffer else { throw ProcessingError.insufficientMemory }
        return result
    }

    private func targetDimensions(source: CGImage, pixelCount: Int) throws -> (width: Int, height: Int) {
        let sourcePixels = Double(source.width * source.height)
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

    private func positions(length: Int, step: Int) -> [Int] {
        guard length > tileSize else { return [0] }
        var values = Array(stride(from: 0, to: length - tileSize + 1, by: step))
        if values.last != length - tileSize { values.append(length - tileSize) }
        return values
    }
}

private extension UInt16 {
    var float16Value: Float {
        let sign: Float = (self & 0x8000) == 0 ? 1 : -1
        let exponent = Int((self & 0x7C00) >> 10)
        let fraction = self & 0x03FF
        if exponent == 0 { return sign * powf(2, -14) * (Float(fraction) / 1024) }
        if exponent == 31 { return fraction == 0 ? sign * Float.infinity : Float.nan }
        return sign * powf(2, Float(exponent - 15)) * (1 + Float(fraction) / 1024)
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
