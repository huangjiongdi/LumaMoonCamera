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
    /// 本次月亮成片的元信息：EXIF 在同一个 actor 里编码，读这里即可。
    private struct MoonShotMeta {
        var whiteBalanceShift: Double = 0
        var clarityScale: Double = 2.0
        var attempts = 0
        var placedAtSource = false
        var alignmentScore: Double = 0
    }
    private var moonMeta = MoonShotMeta()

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
                try decode(data, maximumDimension: options.mode == .moon ? 4032 : nil)
            }
        }
        var warning: String?
        var synthesizedMoonTexture = false
        var moonPhaseNote: String?
        var fusedZoomFrames = 0

        if options.mode == .moon {
            progress(0.08)
            let frames = Array(decoded.prefix(3))
            // 每次拍月亮的两处随机：整盘白平衡 ±10（偏暖/偏冷），以及清晰度 75%–200%。
            // 两个开关默认都关——关掉就是中性 + 200%，只有用户自己打开才会随机。
            // 基础色偏由 MoonProcessor 从实拍圆光源上读出来（discTintShift），
            // 这里的随机只做 ±4 的轻微抖动，不再用 ±10 把颜色甩开。
            let wbShift = options.tuning.moonRandomWhiteBalance ? Double.random(in: -4...4) : 0
            let clarityScale = options.tuning.moonRandomClarity ? Double.random(in: 0.75...2.0) : 1.0
            moonMeta = MoonShotMeta(whiteBalanceShift: wbShift, clarityScale: clarityScale)
            if let moon = moonProcessor.process(images: frames, priority: options.moonPhasePriority,
                                                clarity: options.tuning.moonClarity,
                                                generationMode: options.tuning.moonGenerationMode,
                                                whiteBalanceShift: wbShift,
                                                clarityScale: clarityScale,
                                                sensitivity: options.tuning.moonRecognitionSensitivity) {
                decoded = [moon.image]
                synthesizedMoonTexture = moon.textureSynthesized
                moonPhaseNote = moon.phase.summary
                moonMeta.attempts = moon.discAttempts
                // EXIF 里记的是真正用掉的总白平衡（随机抖动 + 从实拍圆光源读到的色偏）。
                moonMeta.whiteBalanceShift = moon.whiteBalanceUsed
                moonMeta.placedAtSource = moon.placedAtLightSource
                moonMeta.alignmentScore = moon.alignmentScore
                let clarityTitle = options.tuning.moonClarity.title
                if moon.placedAtLightSource {
                    warning = "已对准光源（对齐分 \(String(format: "%.2f", moon.alignmentScore))，试了 \(moon.discAttempts) 次），月亮画在光源位置"
                } else if options.tuning.moonGenerationMode == .detected {
                    warning = "两次重来仍未对准光源，已退成居中的黑底满月（\(clarityTitle)母版）"
                } else {
                    warning = "直接生成：居中的黑底满月（\(clarityTitle)母版）"
                }
                if moon.framesFused > 1, moon.discRegistered {
                    warning = [warning, "已按圆心与半径对齐融合 \(moon.framesFused) 帧"].compactMap { $0 }.joined(separator: "；")
                }
            } else if options.tuning.moonGenerationMode == .detected {
                warning = "没有识别到白色圆光源（识别强度 \(options.tuning.moonRecognitionSensitivity) 档），已按普通照片出片"
            } else {
                warning = "月面合成失败，已用单帧继续处理"
            }
            if synthesizedMoonTexture {
                var notes = ["月面纹理取自内置\(options.tuning.moonClarity.title)母版（模拟效果，不是相机记录的真实月面），超分封顶 2 倍"]
                if options.tuning.moonRandomWhiteBalance {
                    notes.append(String(format: "本次白平衡偏移 %+.1f", wbShift))
                }
                if options.tuning.moonRandomClarity {
                    notes.append(String(format: "本次清晰度 %.0f%%", clarityScale * 100))
                }
                warning = ([warning] + notes).compactMap { $0 }.joined(separator: "；")
            }
        } else if options.frameCount > 1 {
            // 只有设置里打开「多帧合成（5 帧）」才会走到这里；默认单帧，一段都不执行。
            // 用户明确要求「拍照模式不要多帧合成」，所以默认必须一张出片。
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
        // 画幅跟持机方向走：横拍就是横幅、竖拍就是竖幅。系统连接那条路已经按角度出片，
        // 这里再按捕获角度核一次纵横比——万一某台机器的连接没吃下角度（历史机型会这样），
        // 就把源图转 90° 补正，避免"明明横着拿，存出来还是一张竖图"。
        var orientationNote: String?
        let wantsPortrait = options.captureAngle % 180 != 0
        let isPortraitPhoto = source.height > source.width
        if wantsPortrait != isPortraitPhoto,
           source.width * source.height <= 24_000_000,
           let rotated = Self.rotateQuarterTurn(source, portrait: wantsPortrait) {
            source = rotated
            orientationNote = "画幅已按持机方向补正为\(wantsPortrait ? "竖幅" : "横幅")"
        }
        // 极致防抖收尾：预览里已经按传感器读数反向抵消过，成片再补同一份量，
        // 让"取景框里看到的稳定"和"存下来的那张"完全一致。轻微放大 6% 是为了不留黑边。
        if abs(options.motionCorrection.x) > 0.0008 || abs(options.motionCorrection.y) > 0.0008
            || abs(options.motionRoll) > 0.0006 {
            source = Self.applyMotionCorrection(source,
                                                offset: options.motionCorrection,
                                                roll: options.motionRoll,
                                                captureAngle: options.captureAngle)
        }
        var cropNote: String?
        // 月亮模式的构图由识别到的圆心/半径决定，再叠一层成片裁切会把贴图切掉一角，
        // 所以这一档不参与软件裁切（它的高倍全部在长焦的数字变焦里完成）。
        if options.extraDigitalCrop > 1.001, options.mode != .moon {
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
                // 软件裁切本身就是"放大现有噪点"，去噪量按裁切倍数与滑杆一起算。
                source = try denoiseSensorGrain(
                    source,
                    amount: Self.noiseAmount(digitalReach: Double(effectiveCrop),
                                             noiseReduction: options.tuning.noiseReduction))
            }
        }
        // 锁定物理镜头之后，5× 以上的"裁切"由设备自己的数字变焦完成，extraDigitalCrop 恒为 1，
        // 于是高倍率的传感器噪点根本没有被预处理就直接进了超分网络——噪点被 4× 放大成斑点，
        // 再叠上后处理锐化，成片就是一层涂抹。这里按真实设备变焦倍数补上这一步去噪。
        let digitalReach = max(1, options.nativeZoom)
        // 30× 以上的"平滑档"：这一段真实像素极少，设备数字变焦把噪点放大成一粒粒芝麻，
        // 再被 4× 超分描边就成了满屏颗粒。开关（设置里单独一条）打开时改走"先抹平再超清"，
        // 并压低这一档的锐化与细节回注，目标是和 30× 一样干净，而不是更"锐"。
        let ultraTeleSmooth = options.tuning.ultraTeleSmoothEnabled
            && options.displayZoom >= 30
            && options.mode != .moon
        if options.tuning.sharpDenoiseEnabled {
            if digitalReach >= 2 {
                progress(0.1)
                if ultraTeleSmooth {
                    source = try smoothUltraTele(
                        source,
                        amount: Self.ultraSmoothAmount(displayZoom: Double(options.displayZoom),
                                                       noiseReduction: options.tuning.noiseReduction),
                        level: options.tuning.ultraTeleSmoothLevel)
                } else {
                    source = try denoiseSensorGrain(
                        source,
                        amount: Self.noiseAmount(digitalReach: Double(digitalReach),
                                                 noiseReduction: options.tuning.noiseReduction))
                }
            }
            // 顺序固定为：先把噪点压掉 → 再把边缘锐化出棱角 → 最后才交给 AI 超清。
            // 反过来（先超分再锐化）等于先把噪点放大再描边，超长焦永远是一片糊。
            progress(0.11)
            var edge = Self.edgeAmount(edgeSharpenLevel: options.tuning.edgeSharpenLevel,
                                       digitalReach: Double(digitalReach),
                                       boost: options.tuning.highZoomEdgeBoost)
            if ultraTeleSmooth {
                // 平滑档下把棱角收一半：源图已经被柔化过，再按满强度描边只会把残余颗粒
                // 描成一圈硬点，正是用户说的"好多颗粒"。
                edge = 0
            }
            if edge > 0.02 {
                source = try edgeSharpen(source, amount: edge)
            }
        }
        progress(0.12)

        let model = options.model
        var processingTuning = options.tuning
        if options.mode == .moon {
            processingTuning.noiseReduction = max(processingTuning.noiseReduction, 0.5)
            processingTuning.sharpening = max(processingTuning.sharpening, 0.55)
        } else if max(options.extraDigitalCrop, options.nativeZoom) > 4 {
            // 超长焦：降噪抬一个下限，但**不压上限**——用户把滑条拉到 100% 就该真的跑 100%，
            // 之前 `min(0.9, …)` 会把用户的选择吞掉。锐化同理，边缘强度只抬下限。
            processingTuning.noiseReduction = max(processingTuning.noiseReduction, 0.62)
            processingTuning.edgeSharpenLevel = max(processingTuning.edgeSharpenLevel, 0.6)
            processingTuning.sharpening = max(processingTuning.sharpening, 0.4)
        } else if options.nativeZoom >= 2 {
            processingTuning.noiseReduction = max(processingTuning.noiseReduction, 0.5)
            processingTuning.edgeSharpenLevel = max(processingTuning.edgeSharpenLevel, 0.5)
        }
        if ultraTeleSmooth {
            // 平滑档：引擎内部那一段预降噪与前锐化也一起调档，否则前面抹干净、
            // 后面又被 makeInputBuffer 的预锐化描回去。
            processingTuning.noiseReduction = max(processingTuning.noiseReduction, 0.88)
            processingTuning.edgeSharpenLevel = min(processingTuning.edgeSharpenLevel, 0.22)
            processingTuning.sharpening = min(processingTuning.sharpening, 0.12)
        }
        // 两个滑块推导真实参数；高倍率与月亮再额外加一档，保证纹理在高倍裁切后仍可辨认。
        var effort = ProcessingEffort.make(tuning: processingTuning, displayZoom: options.displayZoom)
        if options.mode == .moon || options.displayZoom >= 30 {
            // 超长焦只补"精修"和细节回注，锐化强度不再打折：小半径锐化在降噪后的干净输入上
            // 只会让轮廓更立，不会把噪点描成油。
            // 例外是 30× 以上的平滑档：这时候输入被抹平过，锐化要往回压、细节回注也要减半，
            // 否则刚抹掉的颗粒会被超分后的小半径锐化重新描出来。
            effort = ProcessingEffort(overlap: effort.overlap,
                                      budgetScale: effort.budgetScale,
                                      sharpenGain: ultraTeleSmooth
                                        ? max(0.15, min(0.92, effort.sharpenGain * 0.42))
                                        : min(0.92, effort.sharpenGain + 0.06),
                                      dualStageSharpen: false,
                                      highZoomPolish: true,
                                      detailMix: ultraTeleSmooth ? 0 : min(0.92, effort.detailMix + 0.04),
                                      ultraTeleSmooth: ultraTeleSmooth)
        }
        // 模型条目自带的预设：精细 = 更密的分块重叠 + 双级锐化，快速 = 更少分块。两者都真实生效。
        effort = effort.adjusted(for: options.model.preset)
        let sharpDenoise = processingTuning.sharpDenoiseEnabled
        // v11.4：月亮模式的超分在引擎这一层就封顶 2 倍（按边长）。
        // 月盘来自内置母版，把 3024 的画布硬拉到 48MP 只是把同一张贴图铺得更开、更糊，
        // 用户要求"只需要超清 2 倍"，所以直接把目标像素档压到"边长 ≤ 2× 源图"的最大一档。
        let engineResolution = options.mode == .moon
            ? Self.cappedMoonResolution(source: source, requested: options.resolution)
            : options.resolution
        let output: CGImage
        var didUseModel = false
        if options.mode == .moon, synthesizedMoonTexture, !options.tuning.moonSuperResolution {
            // v20.1：月亮要不要超清改成设置里的开关。
            //   关（默认）：黑底 + 内置母版的合成图本身就是成品，按拍摄分辨率直接出片；
            //   开：继续下面的超分引擎（仍按 2 倍边长封顶）。
            // v12.2 曾经无条件跳过，用户要的是一个可开可关的开关。
            // 黑底 + 内置母版画出来的月盘本身就是成品，再进一次超分只会把 1024 的母版
            // 摊薄成更糊的一层；所以月亮合成成功后**整段跳过超分引擎**，直接原分辨率出片。
            output = source
            progress(0.90)
        } else if !options.tuning.aiSuperResolutionEnabled {
            // v20.0 总开关：AI 超清关掉时不做任何放大、不进任何模型，
            // 直接把这一次实拍融合出来的传感器原图当成品存下去。
            output = source
            progress(0.90)
            warning = [warning, String(format: "AI 超清总开关已关闭，本次保存的是传感器原图（%d×%d）",
                                       source.width, source.height)].compactMap { $0 }.joined(separator: "；")
        } else {
        do {
            output = try engine.process(source, resolution: engineResolution, model: model,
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
                if let image = try? engine.process(source, resolution: engineResolution,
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
        }

        progress(0.92)
        var finalImage = output
        if ultraTeleSmooth && options.displayZoom >= 60 && options.tuning.ultraTeleSmoothLevel > 0.9 {
            // 超清之后的第二道：AI 超分本身会在平坦区"造"出一层高频颗粒，
            // 所以 30× 以上在超清之后再按边缘掩膜做一次「只糊平坦区、轮廓不动」的混合。
            // 这是"30× 以下很润、30× 以上像砂纸"的直接对症点：颗粒在平坦区被抹掉，
            // 而线条、轮廓仍然保留原有锐度。失败就跳过，不阻断出片。
            progress(0.925)
            if let flattened = try? smoothFlatRegions(
                finalImage,
                level: options.tuning.ultraTeleSmoothLevel,
                amount: Self.ultraSmoothAmount(displayZoom: Double(options.displayZoom),
                                               noiseReduction: options.tuning.noiseReduction)
            ) {
                finalImage = flattened
            }
        }
        if (options.displayZoom >= 25 || options.extraDigitalCrop >= 10) && !ultraTeleSmooth {
            // 高倍率下的"边缘抗拒"：超分把轮廓凭空抬成 8 位台阶，锐化再把这些台阶描成硬边，
            // 于是轮廓像被啃掉一口。这里用极小半径高斯把台阶抹圆，再用低强度反锐化找回来，
            // 只削台阶，不制造白晕和双轮廓。
            progress(0.928)
            if let softened = try? antiAliasStairSteps(finalImage) {
                finalImage = softened
            }
        }
        // v11.4：超级月亮的超分只做 2 倍（按边长），不再把月盘往目标像素硬拉。
        // 月盘本来就是内置母版画出来的，往上继续放大只是把同一张贴图铺得更开、更糊，
        // 用户的原话是"月亮超清拉太大了，不要拉太满，只需要超清 2 倍"。
        let requestedPixels: Int
        if options.mode == .moon {
            // 月亮模式不再做二次上采样：引擎已经按 2 倍边长封顶出图，再拉一次只会更糊。
            requestedPixels = output.width * output.height
        } else if !options.tuning.aiSuperResolutionEnabled {
            // 关掉总开关就不放大：输出就是原图本身的像素数。
            requestedPixels = output.width * output.height
        } else {
            requestedPixels = options.resolution.pixelCount
        }
        if requestedPixels > output.width * output.height {
            progress(0.93)
            // 400MP is a 1.6 GB canvas; CoreGraphics or the allocator can refuse it on device. Walk
            // down until a canvas is actually granted instead of failing the whole capture.
            var target = requestedPixels
            var upscaled: CGImage?
            var attempts = 0
            while upscaled == nil, attempts < 4 {
                upscaled = try? resample(finalImage, pixelCount: target)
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
                    let capNote = options.mode == .moon ? "（月亮模式超分封顶 2 倍）" : ""
                    warning = [warning, String(format: "%dMP 输出由 %.0fMP 超分母版上采样得到%@",
                                               requestedPixels / 1_000_000, srPixels, capNote)]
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
                                      syntheticMoon: synthesizedMoonTexture, moonPhase: moonPhaseNote)
        } catch {
            // A very large canvas can be granted and then fail inside the encoder. Retry once at a
            // smaller pixel count so the capture is still delivered.
            let shrinkTarget = min(200_000_000, max(48_000_000, requestedPixels / 2))
            guard let shrunk = try? resample(finalImage, pixelCount: shrinkTarget),
                  let retried = try? encode(shrunk, jpeg: true, options: options, usedModel: didUseModel,
                                            syntheticMoon: synthesizedMoonTexture, moonPhase: moonPhaseNote) else { throw error }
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
        if let orientationNote {
            warning = [orientationNote, warning].compactMap { $0 }.joined(separator: "；")
        }
        if let cropNote {
            warning = [cropNote, warning].compactMap { $0 }.joined(separator: "；")
        }
        if sharpDenoise {
            warning = [warning, "锐化去噪已执行：中值+双级降噪 → 边缘掩膜锐化（只锐轮廓，平坦区不动）→ \(model.displayName) 超分 → 小半径收尾 → 真实边缘回注 → Lanczos 上采样（\(effort.summaryLine)）"]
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

    /// 极端裁切/设备数字变焦的噪点抑制量：倍率项 × 设置里那条"降噪强度"滑块。
    /// 抽成 static 是为了能被单元测试直接核验——用户反复说"滑条没用"，这一条必须可验。
    /// 5× 默认约 0.68、20× 以上基本拉满；滑条仍是主控，同倍率下拉高一定更狠。
    static func noiseAmount(digitalReach: Double, noiseReduction: Double) -> Double {
        let reach = max(1, digitalReach)
        let slider = max(0, min(1, noiseReduction))
        let base = 0.26 + log2(reach) * 0.24
        return min(1, base * (0.50 + slider * 0.75))
    }

    /// 边缘锐化（棱角）强度：滑杆 × 5× 以上自动加强，封顶 1。
    static func edgeAmount(edgeSharpenLevel: Double, digitalReach: Double, boost: Bool) -> Double {
        let slider = max(0, min(1, edgeSharpenLevel))
        let reach = max(1, digitalReach)
        let gain = boost ? min(1.35, 1 + max(0, log2(reach)) * 0.16) : 1
        return min(1, slider * gain)
    }

    /// 30× 以上的平滑强度：起点 0.78，倍率每翻一倍加 0.06，封顶 1；滑条仍是主控。
    /// 抽成 static 便于核验"开到 30× 就该像 30× 一样干净"。
    static func ultraSmoothAmount(displayZoom: Double, noiseReduction: Double) -> Double {
        let zoom = max(30, displayZoom)
        let slider = max(0, min(1, noiseReduction))
        let base = 0.78 + log2(zoom / 30) * 0.06
        return min(1, base * (0.85 + slider * 0.3))
    }

    /// 超长焦（30× 以上）专用：先把颗粒整体抹平，再交回超分。
    /// 与 denoiseSensorGrain 的区别是它多了"轻微柔化"这一步——30× 以上真实像素本来就少，
    /// 保下来的所谓"细节"几乎全是噪点，柔化换来干净画面才是要的效果。
    /// v2.8 起强度由 `level`（设置里的平滑强度 0.3–1）真实参与，不再只是摆设：
    /// 中值滤波跑两遍、降噪两轮都压到 sharpness 0、柔化半径随 level 走到约 1.9px。
    private func smoothUltraTele(_ image: CGImage, amount: Double, level: Double = 0.85) throws -> CGImage {
        let a = max(0, min(1, amount))
        let l = max(0.3, min(1, level))
        let s = min(1, a * (0.62 + 0.45 * l))
        guard s > 0.01 else { return image }
        let extent = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var ci = CIImage(cgImage: image)
        // 先拔孤立极值点（那一粒粒"芝麻"）。强档跑两遍：单个 3×3 中值对成片颗粒只剩一半效果，
        // 两遍才能把"芝麻"连成的暗斑也一并拔掉。
        ci = ci.applyingFilter("CIMedianFilter")
        if s > 0.55 {
            ci = ci.applyingFilter("CIMedianFilter")
        }
        // 两轮亮度降噪，sharpness 全压到 0（宁可少一点结构，也不把噪点当细节保住）。
        ci = ci.applyingFilter("CINoiseReduction", parameters: [
            "inputNoiseLevel": 0.1,
            "inputSharpness": 0.0
        ])
        ci = ci.applyingFilter("CINoiseReduction", parameters: [
            "inputNoiseLevel": 0.1,
            "inputSharpness": 0.0
        ])
        // 柔化把残余颗粒糊到一起；半径随强度与 level 走，最大约 2.9px（源图空间）。
        ci = ci.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 0.4 + 0.8 * s])
        // 柔化后很轻地立一次结构，避免整幅发灰。
        ci = ci.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.18 + 0.22 * s])
        guard let output = context.createCGImage(ci.cropped(to: extent), from: extent) else { return image }
        return output
    }

    /// 超清之后的第二道降噪：按 `CIEdges` 生成的轮廓掩膜做混合——轮廓带保持超分后的锐度，
    /// 平坦区（天空、墙面、纸面、虚化背景）换成高斯模糊版，颗粒直接消失。
    /// 这是"高倍率颗粒多"最有效的一步：AI 超分在平坦区自己造出来的高频颗粒，只有超清后才能拿到。
    /// 抗锯齿收边（高倍率专用）。
    /// 半径按输出画布取 0.5–0.75px：正好是一级台阶的宽度，再大就开始糊轮廓；
    /// 后面的反锐化半径比它略大、强度压到 0.26，把被抹掉的边缘重新立起来。
    private func antiAliasStairSteps(_ image: CGImage) throws -> CGImage {
        let extent = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var ci = CIImage(cgImage: image)
        ci = ci.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 0.55])
        // 反锐化改成"大半径 + 极低强度"：0.75px/0.26 会在窗框、栏杆这种高对比边上
        // 直接刷出一圈白边（用户说的"边缘抗拒"）。1.3px/0.09 只把台阶抹圆，不描亮边。
        ci = ci.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 1.3,
            kCIInputIntensityKey: 0.09
        ])
        guard let output = context.createCGImage(ci.cropped(to: extent), from: extent) else { return image }
        return output
    }

    private func smoothFlatRegions(_ image: CGImage, level: Double, amount: Double) throws -> CGImage {
        let l = max(0.3, min(1, level))
        let a = max(0, min(1, amount))
        let s = min(1, a * (0.62 + 0.45 * l))
        guard s > 0.05 else { return image }
        let extent = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let base = CIImage(cgImage: image)
        // 平坦区用的模糊半径：输出画布空间，随强度 2.2–6.0px。只作用在没有轮廓的地方，
        // 所以模糊半径可以比"全域柔化"更大而不会把线条糊掉。
        let blurred = base.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.2 + 1.2 * s])
        // 轮廓掩膜：CIEdges → 去色 → 提对比 → 微膨胀 → 转成 alpha 掩膜。
        var mask = base.applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 1.8])
        mask = mask.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 0,
            kCIInputContrastKey: 1.9
        ])
        mask = mask.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 2.4])
        mask = mask.applyingFilter("CIColorClamp")
        mask = mask.applyingFilter("CIMaskToAlpha")
        let blended = base.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: blurred,
            kCIInputMaskImageKey: mask
        ])
        guard let output = context.createCGImage(blended.cropped(to: extent), from: extent) else { return image }
        return output
    }

    /// 先降噪：中值滤波拔孤立彩噪/斑点 → 亮度降噪（压 sharpness，别把噪点当细节保住）
    /// → 强度高时再来一轮。数字变焦把单像素噪点放大成"芝麻"，只跑一次 CINoiseReduction
    /// 压不掉，随后超分再 4× 放大就成了成片上一层颗粒。
    private func denoiseSensorGrain(_ image: CGImage, amount: Double) throws -> CGImage {
        let a = max(0, min(1, amount))
        guard a > 0.01 else { return image }
        let extent = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var ci = CIImage(cgImage: image)
        // 中值滤波只在强度过线时上：它对孤立极值点最有效，对细密纹理也最"狠"，不能常态全开。
        if a > 0.3 {
            ci = ci.applyingFilter("CIMedianFilter")
        }
        // 第一轮保留一点结构信息（sharpness 0.1），避免整幅变蜡。
        ci = ci.applyingFilter("CINoiseReduction", parameters: [
            "inputNoiseLevel": min(0.1, 0.02 + 0.08 * a),
            "inputSharpness": 0.1
        ])
        // 第二轮几乎不留 sharpness：这是"宁可少一点细节，也不要颗粒被放大"的那一档。
        if a > 0.55 {
            ci = ci.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": min(0.1, 0.055 + 0.045 * a),
                "inputSharpness": 0.03
            ])
        }
        guard let output = context.createCGImage(ci.cropped(to: extent), from: extent) else { return image }
        return output
    }

    /// 边缘掩膜锐化：超分之前做的"棱角"增强。
    ///
    /// 关键在掩膜——只有真有边缘的像素才被锐化，平坦区（天空、墙面、虚化背景、暗部）
    /// 原样保留。这正是"要棱角、但绝对不要涂抹感"同时成立的唯一做法：全局 unsharp 会把
    /// 平坦区的噪点描成一圈硬边（砂纸感），而全图平均又会把边缘泡软（涂抹感）。
    private func edgeSharpen(_ image: CGImage, amount: Double) throws -> CGImage {
        let a = max(0.001, min(1, amount))
        let extent = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let source = CIImage(cgImage: image)
        // 锐化版：亮度通道先立边（不放大彩噪），再小半径 unsharp 把轮廓压实，最后一点点对比。
        // v5.0：这一步原来 intensity 能到 1.0、半径能到 1.4px、再叠 2.4 的 SharpenLuminance，
        // 高对比边上必然刷出一圈白边 + 内侧暗线（用户说的"边缘抗拒、不是正常边缘"）。
        // 现在封在"小半径、低强度、不放大彩噪"的范围内：棱角靠掩膜压实，不靠过冲。
        var sharpened = source.applyingFilter("CISharpenLuminance", parameters: [
            kCIInputSharpnessKey: min(0.95, 0.2 + a * 0.85)
        ])
        sharpened = sharpened.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 0.8,
            kCIInputIntensityKey: min(0.46, 0.16 + a * 0.3)
        ])
        sharpened = sharpened.applyingFilter("CIColorControls", parameters: [
            kCIInputContrastKey: 1 + 0.035 * a
        ])
        // 掩膜：CIEdges 的梯度经过提对比 + 取最大通道当灰度，越靠近边缘越亮。
        let mask = source.applyingFilter("CIEdges", parameters: ["inputIntensity": 1.5 + a * 5.5])
            .applyingFilter("CIMaximumComponent")
            .applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1 + a * 2.4,
                kCIInputBrightnessKey: 0.04 * a
            ])
            .cropped(to: extent)
        let blended = sharpened.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: source,
            kCIInputMaskImageKey: mask
        ])
        guard let output = context.createCGImage(blended.cropped(to: extent), from: extent) else { return image }
        return output
    }

    /// 反向抵消手持抖动：整体放大 6% 后按慌乱量平移/微旋，再裁回原画幅。
    static func applyMotionCorrection(_ image: CGImage, offset: CGPoint,
                                      roll: Double, captureAngle: Int) -> CGImage {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        var ci = CIImage(cgImage: image)
        // 竖拍时传感器坐标被转过 90°，抖动的横纵方向要跟着换轴。
        let quarter = (captureAngle % 360) == 90 || (captureAngle % 360) == 270
        let dx = (quarter ? offset.y : offset.x) * width
        let dy = (quarter ? offset.x : offset.y) * height
        let scale: CGFloat = 1.06
        // 变换顺序：以画面中心为轴 → 放大 6% → 微旋 → 平移到"抵消后的位置"。
        var transform = CGAffineTransform(translationX: width / 2 + dx * 0.35,
                                          y: height / 2 + dy * 0.35)
        transform = transform.rotated(by: CGFloat(roll))
        transform = transform.scaledBy(x: scale, y: scale)
        transform = transform.translatedBy(x: -width / 2, y: -height / 2)
        ci = ci.transformed(by: transform)
        let crop = CGRect(x: (ci.extent.width - width) / 2,
                          y: (ci.extent.height - height) / 2,
                          width: width, height: height)
        ci = ci.cropped(to: crop)
        guard let output = CIContext(options: [.cacheIntermediates: false])
            .createCGImage(ci, from: crop) else { return image }
        return output
    }

    /// 把源图转 90° 到目标画幅方向。只在系统连接没按角度出片时用到，代价是一次小图旋转。
    static func rotateQuarterTurn(_ image: CGImage, portrait: Bool) -> CGImage? {
        let ci = CIImage(cgImage: image)
        // portrait 为目标：当前是横幅，顺时针转 90°；反之逆时针转 90° 回到横幅。
        let oriented = ci.oriented(portrait ? .right : .left)
        let extent = oriented.extent.integral
        guard let output = CIContext(options: [.cacheIntermediates: false])
            .createCGImage(oriented, from: extent) else { return nil }
        return output
    }

    private func centerCrop(_ image: CGImage, factor: CGFloat) throws -> CGImage {        let width = CGFloat(image.width) / factor
        let height = CGFloat(image.height) / factor
        let rect = CGRect(x: (CGFloat(image.width) - width) / 2, y: (CGFloat(image.height) - height) / 2, width: width, height: height).integral
        guard let cropped = image.cropping(to: rect) else { throw ProcessingError.tileFailed }
        return cropped
    }

    /// 月亮模式的超分上限：目标像素档不得让输出边长超过源图的 2 倍。
    /// 12/24/48/50/64/100MP 里挑"面积 ≤ (2×长边)²"的最大一档，再与用户所选档取小。
    private static func cappedMoonResolution(source: CGImage, requested: OutputResolution) -> OutputResolution {
        let sourceLongEdge = Double(max(source.width, source.height))
        let limitEdge = sourceLongEdge * 2
        // 4:3 画布的长边 = sqrt(面积 × 3/4)。按**边长**判，不按面积判，
        // 否则 64MP 这种面积勉强过关、边长却超过 2 倍的档位会被误选进来。
        func longEdge(_ resolution: OutputResolution) -> Double {
            (Double(resolution.pixelCount) * 3.0 / 4.0).squareRoot()
        }
        let ascending = [OutputResolution.mp12, .mp24, .mp48, .mp50, .mp64, .mp100]
            .sorted { $0.pixelCount < $1.pixelCount }
        guard let best = ascending.last(where: { longEdge($0) <= limitEdge }) else {
            return .mp12
        }
        return best.pixelCount < requested.pixelCount ? best : requested
    }

    private func encode(_ image: CGImage, jpeg: Bool, options: ProcessingOptions, usedModel: Bool, syntheticMoon: Bool, moonPhase: String?) throws -> (data: Data, usedJPEGFallback: Bool) {
        if !jpeg, let data = encode(image, type: .heic, quality: 0.94, options: options, usedModel: usedModel, syntheticMoon: syntheticMoon, moonPhase: moonPhase) {
            return (data, false)
        }
        if let data = encode(image, type: .jpeg, quality: 0.95, options: options, usedModel: usedModel, syntheticMoon: syntheticMoon, moonPhase: moonPhase) {
            return (data, true)
        }
        throw ProcessingError.encodingFailed
    }

    private func encode(_ image: CGImage, type: UTType, quality: CGFloat, options: ProcessingOptions, usedModel: Bool, syntheticMoon: Bool, moonPhase: String?) -> Data? {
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
            let comment = "LumaMoonCamera | version=20.0 | mode=\(modeName) | model=\(options.model.id) | engine=\(usedModel ? "coreml" : "compatibility-fallback") | displayZoom=\(String(format: "%.3f", Double(options.displayZoom)))x | nativeZoom=\(String(format: "%.3f", Double(options.nativeZoom)))x | softwareCrop=\(String(format: "%.3f", Double(options.extraDigitalCrop)))x | output=\(image.width)x\(image.height) | frames=\(options.frameCount) | multiFrameFusion=\(options.frameCount > 1 ? (options.mode == .moon ? "moon-alignment-only" : "five-frame-average") : "off") | detail=\(options.model.isGenerative ? "estimated-generative" : "estimated-conservative") | detailLevel=\(Int(options.tuning.detailLevel * 100)) | effortLevel=\(Int(options.tuning.effortLevel * 100)) | sharpDenoise=\(options.tuning.sharpDenoiseEnabled ? "on" : "off") | order=denoise>edgeSharpen(masked)>superres>fineSharpen>detailFusion(edge-masked) | denoiseLevel=\(Int(options.tuning.noiseReduction * 100)) | edgeSharpen=\(Int(options.tuning.edgeSharpenLevel * 100)) | sharpenLevel=\(Int(options.tuning.sharpening * 100)) | detailMix=\(Int(options.tuning.detailMixLevel * 100)) | highZoomEdgeBoost=\(options.tuning.highZoomEdgeBoost ? "on" : "off") | highZoomEIS=\(options.tuning.highZoomEISEnabled ? "on" : "off") | ultraTeleSmooth=\(options.tuning.ultraTeleSmoothEnabled ? "on" : "off")@zoom>=30 | ultraTeleSmoothLevel=\(Int(options.tuning.ultraTeleSmoothLevel * 100)) | postSuperresFlatSmooth=\(options.tuning.ultraTeleSmoothEnabled && options.displayZoom >= 30 ? "edge-masked" : "off") | tileSeamBlend=overlap-crossfade+luma-match | antiAliasStairSteps=blur0.55+unsharp1.3@0.09(@zoom>=25) | autoRotateCapture=\(options.tuning.autoRotatePhotoEnabled ? "device-pose" : "fixed-portrait") | captureAngle=\(options.captureAngle) | frame=\(options.captureAngle % 180 != 0 ? "portrait" : "landscape") | backupRetained=\(options.tuning.keepAlbumCopyEnabled ? "album-copy-final-export" : "false") | moonRelief=\(syntheticMoon ? "library-full-disc-synthesis-not-sensor-data" : "none") | moonClarity=\(options.tuning.moonClarity.rawValue) | moonGen=\(options.tuning.moonGenerationMode.rawValue) | moonPlacedAtSource=\(moonMeta.placedAtSource ? "true" : "false") | moonAlignScore=\(String(format: "%.2f", moonMeta.alignmentScore)) | moonAttempts=\(moonMeta.attempts) | moonWB=\(String(format: "%+.1f", moonMeta.whiteBalanceShift)) | moonClarityScale=\(String(format: "%.2f", moonMeta.clarityScale)) | moonPhase=full-disc | moonBackdrop=black | stabilizationLevel=\(options.stabilizationLevel.title) | stabilizationGain=\(String(format: "%.2f", Double(options.stabilizationLevel.profile.gain(displayZoom: options.displayZoom)))) | moonReliefMode=black-backdrop-full-disc | moonPhasePriority=\(options.moonPhasePriority.rawValue)"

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
