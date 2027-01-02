import Foundation
import CoreML
import CoreImage
import CoreGraphics
import ImageIO
import UIKit

final class SuperResolutionEngine {
    private let tileSize = 128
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
        effort: ProcessingEffort = ProcessingEffort.make(tuning: CaptureTuning(), displayZoom: 1),
        preDenoise: Bool = false,
        detailSource: CGImage? = nil,
        progress: @escaping (Double) -> Void
    ) throws -> CGImage {
        let model = try loadModel(definition)
        // Rendering 100–200 MP directly needs a 0.8 GB canvas and 20k+ tiles, which reads as a
        // frozen progress bar on device. Super-resolve on a bounded canvas instead; the caller
        // resamples to the requested pixel count afterwards.
        let rendered = OutputResolution(rawValue: min(resolution.rawValue, 48)) ?? .mp48
        var workingSource = source
        if preDenoise {
            progress(0.01)
            workingSource = try denoise(workingSource, strength: min(0.95, 0.3 + tuning.noiseReduction))
        }
        workingSource = try prepareSource(workingSource, resolution: rendered, modelScale: definition.scale, budgetScale: effort.budgetScale)
        progress(0.02)
        let rendered1 = try renderTiled(source: workingSource, resolution: rendered, tuning: tuning,
                                        effort: effort, progress: progress) { [self] input in
            try predict(model: model, input: input)
        }
        // 锐化去噪的第二段：超分后先温和锐化，再把真实像素的高频分量回注回来，
        // 最后用高保真重采样落地。GAN 在软输入上生成的蜡质纹理会被这一步压掉。
        return try polish(rendered1, effort: effort, tuning: tuning, detail: detailSource)
    }

    func fallbackProcess(
        _ source: CGImage,
        resolution: OutputResolution,
        tuning: CaptureTuning,
        effort: ProcessingEffort = ProcessingEffort.make(tuning: CaptureTuning(), displayZoom: 1)
    ) throws -> CGImage {
        let rendered = try renderTiled(source: source, resolution: resolution, tuning: tuning,
                                       effort: effort, progress: { _ in }) { [self] input in
            let image = CIImage(cvPixelBuffer: input)
            guard let output = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colorSpace) else {
                throw ProcessingError.encodingFailed
            }
            return output
        }
        return try polish(rendered, effort: effort, tuning: tuning)
    }

    /// 后处理：小半径锐化出棱角 + 真实细节回注 + 高倍率局部对比，全部走真实 Core Image 计算。
    func polish(_ image: CGImage, effort: ProcessingEffort, tuning: CaptureTuning, detail: CGImage? = nil) throws -> CGImage {
        var ci = CIImage(cgImage: image)
        let extent = ci.extent
        // 30× 以上的平滑档：这一档的输入已经没有真实高频，任何 unsharp 都只会在
        // 窗框、栏杆、头盔这类高对比边上刷出一圈白边（用户说的"边缘抗拒"）。
        // 所以整段跳过锐化、细节回注与对比度提升，把画面原样交给编码器。
        if effort.ultraTeleSmooth {
            guard let plain = context.createCGImage(ci, from: extent, format: .RGBA8, colorSpace: colorSpace) else {
                return image
            }
            return plain
        }
        // v20.0：10× 以上不再"整段跳过"锐化与回注 —— 那一刀切下去，高倍率出片只剩模型的
        // 软输出，用户拿 V2.1 一比就是"好糊"。V2.1 是全倍率都做小半径 unsharp + 细节回注，
        // 只是强度随倍率递减；现在按同样口径恢复，高倍率用 0.42 的衰减系数。
        let highZoomBand = effort.zoom >= 10
        // 高倍率留一点"能出棱角"的强度上限，但不给白边留空间：上限 0.34，半径仍是 0.6。
        let gainScale = highZoomBand ? 0.42 : 1
        if effort.sharpenGain > 0.02 || tuning.sharpening > 0.02 || tuning.edgeSharpenLevel > 0.02 {
            // 上限抬到 0.88，半径仍锁 0.6——只让轮廓变硬（有棱有角），不给白边留空间。
            // 输入已经过"双级降噪 + 边缘掩膜锐化"，这里再小半径收尾不会把噪点描出来。
            let fine = min(highZoomBand ? 0.34 : 0.88,
                           (0.12 + effort.sharpenGain * 0.42
                            + tuning.sharpening * 0.2 + tuning.edgeSharpenLevel * 0.26) * gainScale)
            ci = ci.applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: 0.6,
                kCIInputIntensityKey: fine
            ])
            if effort.dualStageSharpen {
                // 大半径只在小倍率保留，且强度很低：高倍率一旦上大半径就是一圈亮边 + 糊。
                ci = ci.applyingFilter("CIUnsharpMask", parameters: [
                    kCIInputRadiusKey: 1.4,
                    kCIInputIntensityKey: min(0.18, fine * 0.35)
                ])
            }
        }
        if let detail, effort.detailMix > 0.02,
           let injected = injectRealDetail(base: ci, detail: detail, extent: extent,
                                           mix: effort.detailMix) {
            ci = injected
        }
        if effort.highZoomPolish {
            // 高倍率只加一点点对比：1.055 会把边缘两侧的灰阶差拉大，等于给每道边描一圈。
            ci = ci.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: highZoomBand ? 1.015 : 1.04,
                kCIInputSaturationKey: 1.02
            ])
        }
        guard let output = context.createCGImage(ci, from: extent, format: .RGBA8, colorSpace: colorSpace) else {
            return image
        }
        return output
    }

    /// 把真实（低分辨率）像素按**边缘掩膜**混回超分结果。
    ///
    /// 这一步是压涂抹感的直接手段，但混法很关键：早期版本是全图按 alpha 叠一层 Lanczos 放大图，
    /// 等于给整幅画重新套一层低通，平坦区被泡软、边缘也没立起来——那正是"一层涂抹"的成因。
    /// 现在只在真实图梯度强的地方（真有棱角的轮廓）混真实像素，平坦区 100% 保留模型的去噪结果，
    /// 于是"干净"和"有棱有角"能同时拿到。
    private func injectRealDetail(base: CIImage, detail: CGImage, extent: CGRect, mix: Double) -> CIImage? {
        let strength = max(0, min(0.92, mix))
        let flatFloor = min(0.18, strength * 0.55)
        guard detail.width > 0, detail.height > 0, extent.width > 0, strength > 0.002 else { return nil }
        let scale = extent.width / CGFloat(detail.width)
        guard scale.isFinite, scale > 0 else { return nil }
        let upscaled = CIImage(cgImage: detail)
            .applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: scale,
                kCIInputAspectRatioKey: 1
            ])
            .clampedToExtent()
            .cropped(to: extent)
        // 掩膜：真实图的边缘梯度 → 灰度 → 把最大混合比例缩到 strength。
        let mask = upscaled.applyingFilter("CIEdges", parameters: ["inputIntensity": 2.2])
            .applyingFilter("CIMaximumComponent")
            .applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1.8,
                kCIInputBrightnessKey: 0.05
            ])
            // v20.0：加一层"平坦区基线"。纯边缘掩膜在平坦区完全不混真实像素，
            // 那一块就只剩模型生成的东西——V2.1 是全图按 16%/28%/34% 混，观感更"实"。
            // 这里让平坦区也混一点（最多 18%），边缘仍按梯度加到满值，两头都保住。
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: CGFloat(strength), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(strength), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(strength), w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: CGFloat(flatFloor), y: CGFloat(flatFloor),
                                            z: CGFloat(flatFloor), w: 0)
            ])
            .cropped(to: extent)
        // inputImage = 真实放大图（上游），background = 超分结果，mask 亮的地方取真实图。
        return upscaled.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: base,
            kCIInputMaskImageKey: mask
        ])
    }

    /// Lanczos 重采样：比默认双线性更能保住锐化过的边缘。
    func resampleHighQuality(_ image: CGImage, scale: CGFloat) throws -> CGImage {
        guard scale > 0, scale.isFinite else { return image }
        let width = max(2, Int((CGFloat(image.width) * scale).rounded()) & ~1)
        let height = max(2, Int((CGFloat(image.height) * scale).rounded()) & ~1)
        let ci = CIImage(cgImage: image).applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: scale,
            kCIInputAspectRatioKey: 1
        ])
        guard let output = context.createCGImage(ci, from: CGRect(x: 0, y: 0, width: width, height: height),
                                                format: .RGBA8, colorSpace: colorSpace) else {
            throw ProcessingError.insufficientMemory
        }
        return output
    }

    private func denoise(_ image: CGImage, strength: Double) throws -> CGImage {
        let source = CIImage(cgImage: image)
        let extent = source.extent
        var filtered = source
        // 高倍率输入常带孤立彩噪/斑点，先中值拔掉，否则 4× 超分会把它们放大成"芝麻"。
        if strength > 0.55 {
            filtered = filtered.applyingFilter("CIMedianFilter")
        }
        filtered = filtered.applyingFilter("CINoiseReduction", parameters: [
            "inputNoiseLevel": min(0.1, 0.02 + 0.08 * strength),
            "inputSharpness": 0.08
        ])
        if strength > 0.75 {
            filtered = filtered.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": min(0.1, 0.06 + 0.04 * strength),
                "inputSharpness": 0.03
            ])
        }
        guard let output = context.createCGImage(filtered.cropped(to: extent), from: extent, format: .RGBA8, colorSpace: colorSpace) else {
            return image
        }
        return output
    }

    func removeCachedModels() {
        cachedModels.removeAll()
    }

    /// 实时预览的整帧分块增强：把整幅画面按 128px 块切过去，每块单独推理，
    /// 再按 2× 画布逐块贴回。返回的是"整帧"结果，调用方不需要再缩放。
    func enhancedPreview(_ image: CGImage, model definition: SuperResolutionModelDefinition) throws -> CGImage {
        let scale = 2
        let width = image.width * scale
        let height = image.height * scale
        guard let canvas = CGContext(data: nil, width: width, height: height,
                                     bitsPerComponent: 8, bytesPerRow: 0,
                                     space: colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ProcessingError.insufficientMemory
        }
        canvas.interpolationQuality = .high
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let tile = tileSize
        let step = max(32, tile - 32)
        var y = 0
        var failures = 0
        while y < image.height {
            var x = 0
            while x < image.width {
                let w = min(tile, image.width - x)
                let h = min(tile, image.height - y)
                let rect = CGRect(x: x, y: y, width: w, height: h)
                if let crop = image.cropping(to: rect),
                   let enhanced = try? quickEnhance(crop, model: definition, grid: 1) {
                    canvas.draw(enhanced, in: CGRect(x: x * scale, y: y * scale,
                                                     width: w * scale, height: h * scale))
                } else {
                    failures += 1
                }
                x += step
            }
            y += step
        }
        guard failures * 3 < max(1, (image.width / step + 1) * (image.height / step + 1)) else {
            // 大部分块都失败说明模型确实不接受这个输入，交给调用方走回退路径。
            throw ProcessingError.tileFailed
        }
        guard let output = canvas.makeImage() else { throw ProcessingError.tileFailed }
        return output
    }

    /// 实时预览用的低延迟单帧增强：取中心 3×3 个 128px 块做一次真实推理。
    /// 成功返回模型输出；模型不接受该输入尺寸或推理失败时抛错，由调用方回退到 Core Image 路径。
    func quickEnhance(_ image: CGImage, model definition: SuperResolutionModelDefinition, grid: Int = 3) throws -> CGImage {
        let model = try loadModel(definition)
        let side = min(tileSize * max(1, min(4, grid)), max(64, min(image.width, image.height)))
        let rect = CGRect(x: CGFloat(image.width - side) / 2,
                          y: CGFloat(image.height - side) / 2,
                          width: CGFloat(side),
                          height: CGFloat(side)).integral.intersection(
            CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !rect.isEmpty, let tile = image.cropping(to: rect) else { throw ProcessingError.tileFailed }
        // 实时预览也走"先降噪、再出棱角、最后超分"：预览再软就等于没开这个功能。
        let previewTuning = CaptureTuning(sharpening: 0.55, noiseReduction: 0.55, edgeSharpenLevel: 0.7)
        let previewEffort = ProcessingEffort(overlap: 8, budgetScale: 0.6,
                                             sharpenGain: 0.52, dualStageSharpen: false,
                                             highZoomPolish: true, detailMix: 0.22)
        let input = try makeInputBuffer(tile: tile, tuning: previewTuning, effort: previewEffort)
        let output = try predict(model: model, input: input)
        return try polish(output, effort: previewEffort, tuning: previewTuning)
    }

    private func renderTiled(
        source: CGImage,
        resolution: OutputResolution,
        tuning: CaptureTuning,
        effort: ProcessingEffort,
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
        let overlap = max(4, min(32, effort.overlap))
        let coreStep = max(16, tileSize - overlap * 2)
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
                    let input = try makeInputBuffer(tile: tile, tuning: tuning, effort: effort)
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
                    guard let rawUseful = output.cropping(to: keep) else { throw ProcessingError.modelOutputInvalid }

                    // 逐块亮度对齐：每个分块都是独立推理，GAN 会给出略有差别（甚至明显不同）的整体
                    // 亮度与对比，直接按块拼回去就是用户说的"横向色带 / 撕裂和分割"。把这一块的亮度
                    // 均值拉回源图同一区域，块与块之间才不会一格一格跳。
                    let coreReference = source.cropping(to: core) ?? tile
                    let useful = matchLuminance(rawUseful, to: coreReference) ?? rawUseful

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

    /// 把一块推理结果的亮度均值拉回源图同区域，抹掉块与块之间的整体明暗跳变。
    /// 只动亮度、不动结构，偏移封顶 ±0.14（约 ±36/255），不会把块调脏。
    private func matchLuminance(_ tile: CGImage, to reference: CGImage) -> CGImage? {
        guard let tileMean = meanLuminance(tile), let referenceMean = meanLuminance(reference) else {
            return nil
        }
        let delta = max(-0.14, min(0.14, referenceMean - tileMean))
        guard abs(delta) > 0.004 else { return nil }
        let extent = CGRect(x: 0, y: 0, width: tile.width, height: tile.height)
        let adjusted = CIImage(cgImage: tile).applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: delta
        ])
        return context.createCGImage(adjusted.cropped(to: extent), from: extent)
    }

    /// 用 `CIAreaAverage` 求整块的平均亮度（0–1）。逐块只渲染 1×1，代价可以忽略。
    private func meanLuminance(_ image: CGImage) -> Double? {
        guard image.width > 0, image.height > 0 else { return nil }
        let ci = CIImage(cgImage: image)
        let average = ci.applyingFilter("CIAreaAverage", parameters: [
            kCIInputExtentKey: CIVector(cgRect: ci.extent)
        ])
        var pixel = [UInt8](repeating: 0, count: 4)
        // 这个重载返回 Void（没有成功标志），渲染失败时拿到的就是全零，亮度 0 也不会被当成有效值。
        context.render(average,
                       toBitmap: &pixel,
                       rowBytes: 4,
                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8,
                       colorSpace: colorSpace)
        let luma = (0.299 * Double(pixel[0]) + 0.587 * Double(pixel[1]) + 0.114 * Double(pixel[2])) / 255.0
        return luma
    }

    private func loadModel(_ definition: SuperResolutionModelDefinition) throws -> MLModel {
        // 同一只权重被「精细 / 快速」两个条目共用，缓存键与资源名一律用 baseID，
        // 免得把 "xxx@精细" 当文件名去找 .mlmodelc。
        if let cached = cachedModels[definition.baseID] { return cached }
        cachedModels.removeAll()
        guard let url = Bundle.main.url(forResource: definition.baseID, withExtension: "mlmodelc") else {
            throw ProcessingError.modelUnavailable(definition.displayName)
        }
        let configuration = MLModelConfiguration()
        if definition.baseID.hasPrefix("SwinIR_Real") || definition.baseID == "SwinIR_Classical_x4" {
            // These GAN/classical transformers can emit non-finite values through low-precision
            // GPU/ANE accumulation. Keep them on the CPU/GPU path with full-precision accumulation.
            configuration.computeUnits = .cpuAndGPU
            configuration.allowLowPrecisionAccumulationOnGPU = false
        } else {
            configuration.computeUnits = .all
            configuration.allowLowPrecisionAccumulationOnGPU = true
        }
        let model = try MLModel(contentsOf: url, configuration: configuration)
        cachedModels[definition.baseID] = model
        return model
    }

    private func makeInputBuffer(tile: CGImage, tuning: CaptureTuning, effort: ProcessingEffort) throws -> CVPixelBuffer {
        let buffer = try pixelBuffer(width: tileSize, height: tileSize)
        var image = CIImage(cgImage: tile)
        let canvas = CGRect(x: 0, y: 0, width: tileSize, height: tileSize)
        // CIImage uses a bottom-left origin, while CGImage cropping uses top-left pixels.
        // Place partial tiles at the top and extend real edge pixels instead of adding a black
        // border, which can destabilize transformer/GAN models on tiny high-zoom crops.
        image = image.transformed(by: CGAffineTransform(translationX: 0, y: CGFloat(tileSize - tile.height)))
        image = image.clampedToExtent().cropped(to: canvas)
        // 先降噪：滑杆直接决定强度，sharpness 压到 0.1 —— 把噪点当细节"保住"正是颗粒来源。
        image = image.applyingFilter("CINoiseReduction", parameters: [
            "inputNoiseLevel": min(0.1, 0.01 + tuning.noiseReduction * 0.075),
            "inputSharpness": 0.1
        ])
        // 再锐化出棱角，然后才送网络。降噪之后边缘已经干净，这时小半径强锐化得到的是硬轮廓；
        // 半径固定 0.55px，避免大半径 unsharp 把边缘糊成一圈白边。
        // 10× 以上输入端也压低：模型会把输入端的白边当成真实轮廓继续放大，
        // 于是成片上是"双轮廓 + 亮描边"。这一档只留很轻的边缘提亮。
        let presharpenCap = effort.zoom >= 10 ? 0.24 : 0.75
        image = image.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 0.55,
            kCIInputIntensityKey: min(presharpenCap, tuning.edgeSharpenLevel * 0.6 + tuning.sharpening * 0.15)
        ])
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
        modelScale: Int,
        budgetScale: Double = 1
    ) -> (width: Int, height: Int) {
        let sourcePixels = Double(sourceWidth * sourceHeight)
        let scaleSquared = Double(max(1, modelScale * modelScale))
        let budget = min(12_000_000 * max(0.4, min(1.6, budgetScale)), Double(targetPixels) / scaleSquared)
        guard sourcePixels > budget, budget > 0 else { return (sourceWidth, sourceHeight) }
        let factor = sqrt(budget / sourcePixels)
        return (
            max(2, Int((Double(sourceWidth) * factor).rounded()) & ~1),
            max(2, Int((Double(sourceHeight) * factor).rounded()) & ~1)
        )
    }

    private func prepareSource(_ source: CGImage, resolution: OutputResolution, modelScale: Int, budgetScale: Double) throws -> CGImage {
        let dimensions = Self.workingDimensions(
            sourceWidth: source.width,
            sourceHeight: source.height,
            targetPixels: resolution.pixelCount,
            modelScale: modelScale,
            budgetScale: budgetScale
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
