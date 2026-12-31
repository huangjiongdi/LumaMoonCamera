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
                // 月亮要支持 5×–200× 裁切：工作尺寸放不到 2048，否则 40× 裁切后只剩几十像素。
                // 3024 是 12MP 长边的七成多，三帧解码约 110 MB，仍在安全区内。
                try decode(data, maximumDimension: options.mode == .moon ? 3024 : nil)
            }
        }
        var warning: String?
        var synthesizedMoonTexture = false
        var fusedZoomFrames = 0

        if options.mode == .moon {
            progress(0.08)
            let frames = Array(decoded.prefix(3))
            if let moon = moonProcessor.process(images: frames) {
                decoded = [moon.image]
                synthesizedMoonTexture = moon.textureSynthesized
                if !moon.moonDetected {
                    warning = "未稳定识别月面，已保留原构图并完成增强"
                } else if moon.framesFused > 1, moon.discRegistered {
                    warning = "已按圆形光源圆心与半径对齐融合 \(moon.framesFused) 帧"
                } else if moon.framesFused > 1 {
                    warning = "已平移对齐融合 \(moon.framesFused) 帧"
                } else {
                    warning = "仅单帧可用，未做三帧融合"
                }
            } else {
                warning = "月面融合失败，已用单帧继续处理"
            }
            if synthesizedMoonTexture {
                warning = [warning, "月面环形山与月海纹理由程序化生成（模拟效果，不是相机记录的真实细节）"]
                    .compactMap { $0 }.joined(separator: "；")
            }
        } else if options.frameCount > 1 {
            // 高倍率电子防抖：多帧平移对齐后平均，抖动和随机噪点一起被抵消。
            progress(0.08)
            let frames = Array(decoded.prefix(options.frameCount))
            if frames.count > 1, let fused = FrameAligner.fuse(frames, context: context) {
                decoded = [fused.image]
                fusedZoomFrames = fused.fusedFrames
                if fused.fusedFrames > 1 {
                    warning = String(format: "电子防抖已对齐融合 %d 帧（平均抖动 %.1fpx）",
                                     fused.fusedFrames, Double(fused.averageShiftPixels))
                }
            }
        }
        guard var source = decoded.first else { throw ProcessingError.invalidImage }
        var cropNote: String?
        if options.extraDigitalCrop > 1.001 {
            // Cropping 12 MP by 60x leaves ~0.3 MP, so every output pixel would be invented and the
            // render reads as mush plus grain. Cap the optical-equivalent crop, pre-denoise, and let
            // the super-resolution stage carry the rest of the magnification.
            // 月亮模式按需求开到 200×（5× 长焦 + 40× 裁切），其余模式仍守 12× 上限。
            let cropLimit: CGFloat = options.mode == .moon ? 40 : 12
            let effectiveCrop = min(options.extraDigitalCrop, cropLimit)
            if effectiveCrop < options.extraDigitalCrop {
                cropNote = String(format: "%.0f× 裁切已按 %.0f× 上限处理（更高倍率由超分放大）",
                                  Double(options.extraDigitalCrop), Double(effectiveCrop))
            } else if options.mode == .moon, effectiveCrop > 12.1 {
                cropNote = String(format: "月亮 %.0f× 由 %.0f× 长焦裁切 + 超分重建，超出 12× 的部分属于模型推测",
                                  Double(options.displayZoom), Double(effectiveCrop))
            }
            source = try centerCrop(source, factor: effectiveCrop)
            if options.tuning.sharpDenoiseEnabled {
                source = try denoiseForExtremeCrop(source, amount: min(0.9, 0.35 + effectiveCrop / 24))
            }
        }
        // 锁定物理镜头之后，5× 以上的"裁切"由设备自己的数字变焦完成，extraDigitalCrop 恒为 1，
        // 于是高倍率的传感器噪点根本没有被预处理就直接进了超分网络——噪点被 4× 放大成斑点，
        // 再叠上后处理锐化，成片就是一层涂抹。这里按真实设备变焦倍数补上这一步去噪。
        let digitalReach = max(1, options.nativeZoom)
        if options.tuning.sharpDenoiseEnabled {
            if digitalReach >= 2 {
                progress(0.1)
                // 强度 = 倍率项 × 设置里那条"降噪强度"滑块，滑条真实生效。
                let amount = min(0.98, (0.34 + log2(Double(digitalReach)) * 0.26)
                                 * (0.7 + options.tuning.noiseReduction * 0.6))
                source = try denoiseForExtremeCrop(source, amount: amount)
            }
            // v2.2 顺序固定为：先把噪点压掉 → 再把边缘锐化出棱角 → 最后才交给 AI 超清。
            // 反过来（先超分再锐化）等于先把噪点放大再描边，超长焦永远是一片糊。
            progress(0.11)
            let boost = options.tuning.highZoomEdgeBoost
                ? min(1.35, 1 + max(0, log2(Double(digitalReach))) * 0.16)
                : 1
            let edge = min(1, options.tuning.edgeSharpenLevel * boost)
            if edge > 0.02 {
                source = try edgeSharpen(source, amount: edge)
            }
        }
        progress(0.12)

        let model = options.model
        var processingTuning = options.tuning
        if options.mode == .moon {
            processingTuning.noiseReduction = min(0.75, max(0.3, processingTuning.noiseReduction))
            processingTuning.sharpening = min(0.85, max(0.55, processingTuning.sharpening))
        } else if max(options.extraDigitalCrop, options.nativeZoom) > 4 {
            // 超长焦：降噪必须更狠，但锐化不能再往下压——压低锐化就是糊的直接原因。
            // 边缘强度单独往上抬，半径保持很小，靠"棱角"而不是大半径 unsharp 去撑清晰度。
            processingTuning.noiseReduction = min(0.9, max(0.6, processingTuning.noiseReduction + 0.25))
            processingTuning.edgeSharpenLevel = min(1, max(0.55, processingTuning.edgeSharpenLevel + 0.15))
            processingTuning.sharpening = min(0.7, max(0.35, processingTuning.sharpening))
        } else if options.nativeZoom >= 2 {
            processingTuning.noiseReduction = min(0.85, max(0.5, processingTuning.noiseReduction + 0.15))
            processingTuning.edgeSharpenLevel = min(1, max(0.5, processingTuning.edgeSharpenLevel + 0.08))
        }
        // 两个滑块推导真实参数；高倍率与月亮再额外加一档，保证纹理在高倍裁切后仍可辨认。
        var effort = ProcessingEffort.make(tuning: processingTuning, displayZoom: options.displayZoom)
        if options.mode == .moon || options.displayZoom >= 30 {
            // 超长焦只补"精修"和细节回注，锐化强度不再打折：小半径锐化在降噪后的干净输入上
            // 只会让轮廓更立，不会把噪点描成油。
            effort = ProcessingEffort(overlap: effort.overlap,
                                      budgetScale: effort.budgetScale,
                                      sharpenGain: min(0.92, effort.sharpenGain + 0.06),
                                      dualStageSharpen: false,
                                      highZoomPolish: true,
                                      detailMix: min(0.4, effort.detailMix + 0.04))
        }
        // 模型条目自带的预设：精细 = 更密的分块重叠 + 双级锐化，快速 = 更少分块。两者都真实生效。
        effort = effort.adjusted(for: options.model.preset)
        let sharpDenoise = processingTuning.sharpDenoiseEnabled
        let output: CGImage
        var didUseModel = false
        do {
            output = try engine.process(source, resolution: options.resolution, model: model,
                                        tuning: processingTuning, effort: effort,
                                        preDenoise: sharpDenoise, detailSource: source,
                                        progress: { value in
                progress(0.12 + value * 0.78)
            })
            didUseModel = true
        } catch {
            let modelError = error
            // 模型失败就换模型重试，绝不把“没超分”的原图当成品存下去。
            var recovered: CGImage?
            var recoveredName: String?
            for alternative in [SuperResolutionModelDefinition.default,
                                SuperResolutionModelDefinition.allBase.last].compactMap({ $0 }) {
                guard alternative.id != model.id else { continue }
                if let image = try? engine.process(source, resolution: options.resolution,
                                                   model: alternative, tuning: processingTuning,
                                                   effort: effort, preDenoise: sharpDenoise,
                                                   detailSource: source,
                                                   progress: { value in progress(0.12 + value * 0.78) }) {
                    recovered = image
                    recoveredName = alternative.displayName
                    break
                }
            }
            if let recovered, let recoveredName {
                output = recovered
                didUseModel = true
                warning = [warning, "\(model.displayName) 处理失败（\(modelError.localizedDescription)）；已改用 \(recoveredName) 完成超分"]
                    .compactMap { $0 }.joined(separator: "；")
            } else {
                throw modelError
            }
        }

        progress(0.92)
        var finalImage = output
        let requestedPixels = options.resolution.pixelCount
        if requestedPixels > output.width * output.height {
            progress(0.93)
            // 400MP is a 1.6 GB canvas; CoreGraphics or the allocator can refuse it on device. Walk
            // down until a canvas is actually granted instead of failing the whole capture.
            var target = requestedPixels
            var upscaled: CGImage?
            var attempts = 0
            while upscaled == nil, attempts < 4 {
                upscaled = try? resample(output, pixelCount: target)
                if upscaled == nil {
                    attempts += 1
                    let reduced = max(48_000_000, target / 2)
                    if reduced == target { break }
                    target = reduced
                }
            }
            if let upscaled {
                finalImage = upscaled
                if target < requestedPixels {
                    warning = [warning, String(format: "%dMP 画布超出可分配内存，已按 %dMP 输出（%.0fMP 超分母版上采样）",
                                               requestedPixels / 1_000_000, target / 1_000_000,
                                               Double(output.width * output.height) / 1_000_000)]
                        .compactMap { $0 }.joined(separator: "；")
                } else {
                    let srPixels = Double(output.width * output.height) / 1_000_000
                    warning = [warning, String(format: "%dMP 输出由 %.0fMP 超分母版上采样得到",
                                               requestedPixels / 1_000_000, srPixels)]
                        .compactMap { $0 }.joined(separator: "；")
                }
            } else {
                warning = [warning, "内存不足，已保存 \(Int(Double(output.width * output.height) / 1_000_000))MP 超分母版"]
                    .compactMap { $0 }.joined(separator: "；")
            }
        }
        var encodedPhoto: (data: Data, usedJPEGFallback: Bool)
        var heifSkippedNote: String?
        do {
            let mustUseJPEG = max(finalImage.width, finalImage.height) > 16_384
            if mustUseJPEG, !options.tuning.jpegInsteadOfHEIF {
                heifSkippedNote = "\(finalImage.width)×\(finalImage.height) 超出单帧 HEIF 上限，已直接用 JPEG 保存"
            }
            encodedPhoto = try encode(finalImage, jpeg: options.tuning.jpegInsteadOfHEIF || mustUseJPEG,
                                      options: options, usedModel: didUseModel,
                                      syntheticMoon: synthesizedMoonTexture)
        } catch {
            // A very large canvas can be granted and then fail inside the encoder. Retry once at a
            // smaller pixel count so the capture is still delivered.
            let shrinkTarget = min(200_000_000, max(48_000_000, requestedPixels / 2))
            guard let shrunk = try? resample(output, pixelCount: shrinkTarget),
                  let retried = try? encode(shrunk, jpeg: true, options: options, usedModel: didUseModel,
                                            syntheticMoon: synthesizedMoonTexture) else { throw error }
            finalImage = shrunk
            encodedPhoto = retried
            warning = [warning, "\(requestedPixels / 1_000_000)MP 编码失败，已按 \(shrinkTarget / 1_000_000)MP 保存"]
                .compactMap { $0 }.joined(separator: "；")
        }
        let encoded = encodedPhoto
        if encoded.usedJPEGFallback && !options.tuning.jpegInsteadOfHEIF && heifSkippedNote == nil {
            warning = [warning, "HEIF 编码不可用，已改用 JPEG 保存"].compactMap { $0 }.joined(separator: "；")
        }
        if let heifSkippedNote {
            warning = [warning, heifSkippedNote].compactMap { $0 }.joined(separator: "；")
        }
        if let cropNote {
            warning = [cropNote, warning].compactMap { $0 }.joined(separator: "；")
        }
        if sharpDenoise {
            warning = [warning, "锐化去噪已执行：裁切对齐 → 去噪 → \(model.displayName) 超分 → 温和锐化 → 真实细节回注 → Lanczos 上采样（\(effort.summaryLine)）"]
                .compactMap { $0 }.joined(separator: "；")
        }
        if fusedZoomFrames > 1 {
            warning = [warning, "高倍率电子防抖：\(fusedZoomFrames) 帧对齐平均"].compactMap { $0 }.joined(separator: "；")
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
        guard width <= 32_768, height <= 32_768 else { return nil }
        let byteCount = width * height * 4
        // Half of physical memory is the ceiling a foreground capture may borrow; the caller walks
        // down to a smaller canvas when the allocation is refused.
        let budget = Int(ProcessInfo.processInfo.physicalMemory) / 2
        guard byteCount < budget else { return nil }
        guard width * 4 < Int(Int32.max) else { return nil }
        // 200MP 以内一律 Lanczos：双线性会把超分刚重建出来的边缘再糊一次，成片就有涂抹感。
        // 400MP 这种画布 Lanczos 需要额外中间缓冲，内存吃紧时退回高质量双线性更稳。
        if width * height <= 210_000_000 {
            let scale = CGFloat(width) / CGFloat(image.width)
            let scaled = CIImage(cgImage: image)
                .applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: scale,
                    kCIInputAspectRatioKey: 1
                ])
                .clampedToExtent()
            if let out = context.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: width, height: height),
                                               format: .RGBA8, colorSpace: colorSpace) {
                return out
            }
        }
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

    /// Extreme crops amplify sensor grain; denoise before the model sees it, otherwise the network
    /// upscales the grain into visible speckle.
    private func denoiseForExtremeCrop(_ image: CGImage, amount: Double) throws -> CGImage {
        let source = CIImage(cgImage: image)
        // inputNoiseLevel 顶到 0.1（Core Image 上限）：长焦本来就是小像素高增益，噪点不压干净，
        // 后面无论怎么超分都会把颗粒放大成斑。
        let denoised = CIFilter(name: "CINoiseReduction", parameters: [
            kCIInputImageKey: source,
            "inputNoiseLevel": min(0.1, 0.015 + 0.09 * amount),
            "inputSharpness": 0.2
        ])?.outputImage ?? source
        guard let output = context.createCGImage(denoised, from: source.extent) else { return image }
        return output
    }

    /// 边缘锐化：超分之前做的"棱角"增强。半径压得很小（0.8px），强度可以拉高，
    /// 所以轮廓会立起来但不会出现大半径 unsharp 那种一圈白边；同时只加一点点对比，
    /// 让边缘两侧的明暗差更硬，看起来是"有棱有角"而不是被抹平。
    private func edgeSharpen(_ image: CGImage, amount: Double) throws -> CGImage {
        let source = CIImage(cgImage: image)
        // 第一层走亮度通道（CISharpenLuminance）：只立边，不把色噪一起描出来。
        var ci = source.applyingFilter("CISharpenLuminance", parameters: [
            kCIInputSharpnessKey: min(2.0, 0.2 + amount * 1.7)
        ])
        // 第二层是极小半径 unsharp，radius 控制在 1–1.5px，专治轮廓发虚，
        // 半径一放大就会出现一圈白边，那就是另一种"涂抹"。
        ci = ci.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 1.0 + amount * 0.5,
            kCIInputIntensityKey: min(0.9, 0.2 + amount * 0.65)
        ])
        ci = ci.applyingFilter("CIColorControls", parameters: [
            kCIInputContrastKey: 1 + 0.07 * amount
        ])
        guard let output = context.createCGImage(ci, from: source.extent) else { return image }
        return output
    }

    private func centerCrop(_ image: CGImage, factor: CGFloat) throws -> CGImage {        let width = CGFloat(image.width) / factor
        let height = CGFloat(image.height) / factor
        let rect = CGRect(x: (CGFloat(image.width) - width) / 2, y: (CGFloat(image.height) - height) / 2, width: width, height: height).integral
        guard let cropped = image.cropping(to: rect) else { throw ProcessingError.tileFailed }
        return cropped
    }

    private func encode(_ image: CGImage, jpeg: Bool, options: ProcessingOptions, usedModel: Bool, syntheticMoon: Bool) throws -> (data: Data, usedJPEGFallback: Bool) {
        if !jpeg, let data = encode(image, type: .heic, quality: 0.94, options: options, usedModel: usedModel, syntheticMoon: syntheticMoon) {
            return (data, false)
        }
        if let data = encode(image, type: .jpeg, quality: 0.95, options: options, usedModel: usedModel, syntheticMoon: syntheticMoon) {
            return (data, true)
        }
        throw ProcessingError.encodingFailed
    }

    private func encode(_ image: CGImage, type: UTType, quality: CGFloat, options: ProcessingOptions, usedModel: Bool, syntheticMoon: Bool) -> Data? {
        autoreleasepool { () -> Data? in
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
            let modeName: String
            switch options.mode {
            case .photo: modeName = "photo"
            case .superPixel: modeName = "super-pixel"
            case .macro: modeName = "super-macro"
            case .moon: modeName = "moon"
            }
            let comment = "LumaMoonCamera | mode=\(modeName) | model=\(options.model.id) | engine=\(usedModel ? "coreml" : "compatibility-fallback") | displayZoom=\(String(format: "%.3f", Double(options.displayZoom)))x | nativeZoom=\(String(format: "%.3f", Double(options.nativeZoom)))x | softwareCrop=\(String(format: "%.3f", Double(options.extraDigitalCrop)))x | output=\(image.width)x\(image.height) | frames=\(options.frameCount) | detail=\(options.model.isGenerative ? "estimated-generative" : "estimated-conservative") | detailLevel=\(Int(options.tuning.detailLevel * 100)) | effortLevel=\(Int(options.tuning.effortLevel * 100)) | sharpDenoise=\(options.tuning.sharpDenoiseEnabled ? "on" : "off") | order=denoise>edgeSharpen>superres>detailReinject | edgeSharpen=\(Int(options.tuning.edgeSharpenLevel * 100)) | highZoomEdgeBoost=\(options.tuning.highZoomEdgeBoost ? "on" : "off") | highZoomEIS=\(options.tuning.highZoomEISEnabled ? "on" : "off") | moonRelief=\(syntheticMoon ? "synthetic-procedural-not-sensor-data" : "none")"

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
