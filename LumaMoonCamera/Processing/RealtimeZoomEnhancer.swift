import Foundation
import AVFoundation
import CoreImage
import UIKit

/// 10× 以上的实时超清望远。
///
/// 取景框来自视频流：每帧整幅取一次，长边收到约 1080，做一次 Lanczos 放大 + 降噪 +
/// 大半径低强度 unsharp，再整帧铺满取景框。v10.1 起预览**不再跑神经网络**——
/// v10.0 的逐块模型推理每帧要算几十次，GPU 打满、视频管线堵死，点开胶囊就卡死整台机器。
/// 真实模型只在成片与相册路径上跑，角标也不假装模型在跑。
final class RealtimeZoomEnhancer {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let queue = DispatchQueue(label: "camera.realtime-enhancer", qos: .userInitiated)
    private var lastFrameTime: CFTimeInterval = 0
    private var isBusy = false
    private var frameCount = 0
    private var windowStart: CFTimeInterval = 0

    /// 回调在主线程：OnImage 为最终贴图，note 是给角标的说明。
    var onResult: ((UIImage?, String, Double) -> Void)?

    /// 设置里挑的快速权重档位。v10.1 起只做记录：预览固定走 Core Image 快速通道，
    /// 每帧跑模型会把 GPU 打满、视频管线堵死（v10.0 点开胶囊即卡死的根因）。
    var selectedModelID: String = ""

    /// 拖动变焦期间由 CameraController 置 true：整帧增强与变焦写入抢算力，
    /// 让路之后变焦才能按 60 帧连续推。抬手 0.45 秒后自动放开。
    var isPaused = false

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
        guard !isPaused, !isBusy else { return }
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
            // v10.1 回退：前版把整帧切成 128px 块逐块过神经网络，一帧要跑几十次推理，
            // 算力直接打满、视频管线堵死，点开胶囊就整个界面卡住。现在回到纯 Core Image
            // 的快速通道：整帧 Lanczos 1.6× + 降噪 + 大半径低强度 unsharp，一帧一次计算。
            // 真实模型只在成片（拍照/相册）路径上跑，预览不再假装过模型。
            let improved = Self.fastEnhance(base, context: self.context) ?? base
            let image = UIImage(cgImage: improved)
            DispatchQueue.main.async {
                self.onResult?(image, "实时超清 · 全屏", fps)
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
