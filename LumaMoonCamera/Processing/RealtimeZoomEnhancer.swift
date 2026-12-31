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

    var realtimeModel: SuperResolutionModelDefinition? {
        for id in Self.preferredModels {
            if let model = SuperResolutionModelDefinition.allBase.first(where: { $0.baseID == id }) {
                return model
            }
        }
        return SuperResolutionModelDefinition.allBase.first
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

    func handle(pixelBuffer: CVPixelBuffer) {
        guard !isBusy else { return }
        let now = CACurrentMediaTime()
        guard now - lastFrameTime >= 0.5 else { return }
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
            let side = min(512, min(extent.width, extent.height))
            let cropped = source
                .cropped(to: CGRect(x: extent.midX - side / 2, y: extent.midY - side / 2,
                                    width: side, height: side))
            guard let base = self.context.createCGImage(cropped, from: cropped.extent) else { return }

            if let model = self.realtimeModel,
               let enhanced = try? self.engine.quickEnhance(base, model: model) {
                let image = UIImage(cgImage: enhanced)
                DispatchQueue.main.async {
                    self.onResult?(image, "AI 超清 · \(model.displayName)", fps)
                }
            } else {
                let improved = Self.fastEnhance(base, context: self.context) ?? base
                let image = UIImage(cgImage: improved)
                DispatchQueue.main.async {
                    self.onResult?(image, "实时增强（模型未就绪，走快速路径）", fps)
                }
            }
        }
    }

    /// 模型路径不可用时的保守增强：Lanczos 2× + 两级 unsharp + 轻微降噪，纯 Core Image 计算。
    private static func fastEnhance(_ image: CGImage, context: CIContext) -> CGImage? {
        var ci = CIImage(cgImage: image)
            .applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: 2.0,
                kCIInputAspectRatioKey: 1.0
            ])
        ci = ci.applyingFilter("CINoiseReduction", parameters: [
            "inputNoiseLevel": 0.02,
            "inputSharpness": 0.4
        ])
        ci = ci.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 1.0,
            kCIInputIntensityKey: 0.45
        ])
        ci = ci.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 2.6,
            kCIInputIntensityKey: 0.22
        ])
        ci = ci.applyingFilter("CIColorControls", parameters: [
            kCIInputContrastKey: 1.05,
            kCIInputSaturationKey: 1.02
        ])
        return context.createCGImage(ci, from: ci.extent)
    }
}
