import Foundation
import AVFoundation
import CoreImage
import UIKit

/// 30× 以上的实时超清望远。
///
/// 取景框来自视频流：每约 0.5 秒取一帧，中心裁一块四面 384px 的方形，先试一次真实 Core ML
/// 推理（轻量权重、单块 3×3），成功就贴回取景框中央；模型不接受这个输入尺寸或推理失败时，
/// 退回 Core Image 的 Lanczos + 双级锐化 + 局部对比，并在角标上如实写明走的是哪条路径。
/// 所以这个胶囊不是一个滤镜名字：推理成功时画面是真的过了一遍模型。
final class RealtimeZoomEnhancer {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let queue = DispatchQueue(label: "camera.realtime-enhancer", qos: .userInitiated)
    private let engine = SuperResolutionEngine()

    /// 实时路径优先用最轻的权重：全卷积、单块预测开销最小。
    private static let preferredModels = ["SwiftSRGAN_x2", "SwinIR_Lightweight_x2", "RFDN_AIM"]

    private var lastFrameTime: CFTimeInterval = 0
    private var isBusy = false
    private var frameCount = 0
    private var windowStart: CFTimeInterval = 0

    /// 回调在主线程：OnImage 为最终贴图，note 是给角标的说明。
    var onResult: ((UIImage?, String, Double) -> Void)?

    /// 用户在设置里挑的实时超清模型（10 款快速权重之一）。空串表示默认最轻的那只。
    var selectedModelID: String = ""

    var realtimeModel: SuperResolutionModelDefinition? {
        SuperResolutionModelDefinition.realtimeModel(id: selectedModelID)
    }

    func reset() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isBusy = false
            self.lastFrameTime = 0
            self.frameCount = 0
            self.windowStart = 0
            DispatchQueue.main.async { self.onResult?(nil, "", 0) }
        }
    }

    /// 目标帧率：实时超清要铺满整个取景框，所以每一帧都要过一遍完整画面，
    /// 处理不过来就丢帧（`isBusy` 直接返回），绝不降成"每 0.5 秒一张小窗贴图"。
    static let targetFPS: Double = 30

    func handle(pixelBuffer: CVPixelBuffer) {
        guard !isBusy else { return }
        let now = CACurrentMediaTime()
        // 只做节流上限（略高于 30fps），不是以前那种 2fps 的取样。
        guard now - lastFrameTime >= 1.0 / (Self.targetFPS * 1.6) else { return }
        lastFrameTime = now
        isBusy = true

        if windowStart == 0 { windowStart = now }
        frameCount += 1
        let elapsed = max(0.5, now - windowStart)
        let fps = Double(frameCount) / elapsed
        if elapsed > 6 {
            frameCount = 0
            windowStart = now
        }

        queue.async { [weak self] in
            guard let self else { return }
            defer { self.isBusy = false }
            let source = CIImage(cvPixelBuffer: pixelBuffer)
            let extent = source.extent
            // 整帧处理：先按长边约 1080 收一次工作尺寸（预览本身也不到 1080 宽），
            // 再整幅做 2× 重建，所以贴图覆盖的是整个取景框，而不是中间那块小方窗。
            let longest = max(1, max(extent.width, extent.height))
            var working = source
            if longest > 1080 {
                let scale = 1080 / longest
                working = source.applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: scale,
                    kCIInputAspectRatioKey: 1.0
                ])
            }
            guard let base = self.context.createCGImage(working, from: working.extent) else { return }
            // 首选：把整帧切成 128px 块逐块过一遍真实模型（选中的 10 款之一），
            // 再按 2× 画布贴回去——覆盖的是整个取景框，不是中间小窗。
            // 模型不接受输入或推理失败时才退回 Core Image 快速路径。
            if let model = self.realtimeModel,
               let enhanced = try? self.engine.enhancedPreview(base, model: model) {
                let image = UIImage(cgImage: enhanced)
                DispatchQueue.main.async {
                    self.onResult?(image, "实时超清 · 全屏 · \(model.displayName)", fps)
                }
            } else {
                let improved = Self.fastEnhance(base, context: self.context) ?? base
                let image = UIImage(cgImage: improved)
                DispatchQueue.main.async {
                    self.onResult?(image, "实时增强 · 全屏（模型未就绪）", fps)
                }
            }
        }
    }

    /// 模型路径不可用时的保守增强：Lanczos 2× + 两级 unsharp + 轻微降噪，纯 Core Image 计算。
    private static func fastEnhance(_ image: CGImage, context: CIContext) -> CGImage? {
        var ci = CIImage(cgImage: image)
            .applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: 1.6,
                kCIInputAspectRatioKey: 1.0
            ])
        // 实时画面同样不许描边：先降噪，再用"大半径 + 低强度"找回一点轮廓清晰度，
        // 0 白边的那种。以前 1.0px/0.45 的 unsharp 会在栏杆、窗框上刷一圈白光。
        ci = ci.applyingFilter("CINoiseReduction", parameters: [
            "inputNoiseLevel": 0.02,
            "inputSharpness": 0.25
        ])
        ci = ci.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 1.8,
            kCIInputIntensityKey: 0.12
        ])
        ci = ci.applyingFilter("CIColorControls", parameters: [
            kCIInputContrastKey: 1.02,
            kCIInputSaturationKey: 1.02
        ])
        return context.createCGImage(ci, from: ci.extent)
    }
}
