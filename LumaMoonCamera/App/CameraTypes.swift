import Foundation
import CoreGraphics

enum CaptureMode: Int, CaseIterable, Identifiable {
    case moon = 0
    case photo = 1
    case superPixel = 2

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .moon: return "超级月亮"
        case .photo: return "拍照"
        case .superPixel: return "超级像素"
        }
    }

    var zoomStops: [CGFloat] {
        switch self {
        case .moon: return [5, 10, 20, 50, 100, 200]
        case .superPixel: return [0.5, 1, 5]
        case .photo: return [0.5, 1, 2, 5, 10, 30, 50, 100, 150, 200, 250, 300]
        }
    }

    var models: [SuperResolutionModelDefinition] {
        SuperResolutionModelDefinition.all.filter { $0.supportedModes.contains(self) }
    }

    var defaultModel: SuperResolutionModelDefinition {
        switch self {
        case .moon: return .moonModel
        case .photo, .superPixel: return .default
        }
    }
}

enum OutputResolution: Int, CaseIterable, Identifiable {
    case mp12 = 12
    case mp24 = 24
    case mp48 = 48
    case mp50 = 50
    case mp64 = 64
    case mp100 = 100
    case mp200 = 200

    var id: Int { rawValue }
    var title: String { "\(rawValue)MP" }
    var pixelCount: Int { rawValue * 1_000_000 }

    /// 主界面一次排开：12 / 24 / 48 在最前，50 / 64 紧随其后，100MP 也并进同一行。
    static let standard: [OutputResolution] = [.mp12, .mp24, .mp48, .mp50, .mp64, .mp100]
    /// 高像素（超级像素）只保留 200MP 一档。
    static let superPixel: [OutputResolution] = [.mp200]
}

enum FlashSetting: String, CaseIterable, Identifiable {
    case auto = "自动"
    case on = "打开"
    case off = "关闭"
    var id: String { rawValue }

    mutating func cycle() {
        switch self {
        case .auto: self = .on
        case .on: self = .off
        case .off: self = .auto
        }
    }
}

struct SuperResolutionModelDefinition: Identifiable, Hashable {
    let id: String
    let displayName: String
    let family: String
    let scale: Int
    let summary: String
    let supportedModes: [CaptureMode]
    let isGenerative: Bool

    private static let sharedModes: [CaptureMode] = [.photo, .superPixel, .moon]
    private static let photoOnly: [CaptureMode] = [.photo]

    private static let baseModels: [SuperResolutionModelDefinition] = [
        .init(id: "RFDN_AIM", displayName: "RFDN", family: "轻量残差蒸馏", scale: 4, summary: "轻量高倍率细节重建", supportedModes: sharedModes, isGenerative: false),
        .init(id: "BSRNet_x4", displayName: "BSRNet", family: "真实退化非生成复原", scale: 4, summary: "减少生成纹理，偏向保真", supportedModes: sharedModes, isGenerative: false),
        .init(id: "RealESRGAN_Compact", displayName: "Real-ESRGAN Compact", family: "真实场景复原", scale: 4, summary: "默认真实照片增强", supportedModes: sharedModes, isGenerative: true),
        .init(id: "RealESRGAN_x4plus", displayName: "Real-ESRGAN RRDB", family: "生成式真实超分", scale: 4, summary: "纹理较强，耗时较长", supportedModes: sharedModes, isGenerative: true),
        .init(id: "RealESRNet_x4plus", displayName: "Real-ESRNet", family: "非生成式真实超分", scale: 4, summary: "保守重建，较少虚构纹理", supportedModes: sharedModes, isGenerative: false),
        .init(id: "SwinIR_Lightweight_x2", displayName: "SwinIR Lightweight", family: "轻量 Transformer", scale: 2, summary: "规则纹理与文字", supportedModes: sharedModes, isGenerative: false),
        .init(id: "SwinIR_Real_x2", displayName: "SwinIR Real", family: "真实场景 Transformer", scale: 2, summary: "FLOAT32 稳定路径，自然细节", supportedModes: sharedModes, isGenerative: true),
        .init(id: "Swin2SR_Lightweight_x2", displayName: "Swin2SR", family: "二代 Swin Transformer", scale: 2, summary: "压缩伪影与细节修复", supportedModes: sharedModes, isGenerative: false),
        .init(id: "BSRGANx2", displayName: "BSRGAN", family: "真实退化复原", scale: 2, summary: "真实噪点与模糊照片", supportedModes: sharedModes, isGenerative: true),
        .init(id: "SwiftSRGAN_x2", displayName: "Swift-SRGAN", family: "轻量生成式超分", scale: 2, summary: "端侧快速细节增强", supportedModes: sharedModes, isGenerative: true)
    ]

    private static let photoOnlyModels: [SuperResolutionModelDefinition] = [
        .init(id: "RealESRGAN_x2plus", displayName: "Real-ESRGAN x2 RRDB", family: "生成式真实超分", scale: 2, summary: "较低原生倍率，偏向自然纹理", supportedModes: photoOnly, isGenerative: true),
        .init(id: "RealESRGAN_Anime6B_x4", displayName: "Real-ESRGAN Anime 6B", family: "动漫与线条超分", scale: 4, summary: "插画、屏幕和清晰线条", supportedModes: photoOnly, isGenerative: true),
        .init(id: "RealESRGeneral_WDN_x4", displayName: "Real-ESR General WDN", family: "真实场景保守复原", scale: 4, summary: "削弱生成纹理的日常版本", supportedModes: photoOnly, isGenerative: true),
        .init(id: "SwinIR_Real_x4_GAN", displayName: "SwinIR Real x4 GAN", family: "真实场景 Transformer", scale: 4, summary: "高倍自然纹理重建", supportedModes: photoOnly, isGenerative: true),
        .init(id: "SwinIR_Real_x4_PSNR", displayName: "SwinIR Real x4 PSNR", family: "保真 Transformer", scale: 4, summary: "偏向可辨认度和保真", supportedModes: photoOnly, isGenerative: false),
        .init(id: "SwinIR_Classical_x4", displayName: "SwinIR Classical x4", family: "经典超分 Transformer", scale: 4, summary: "干净图像和规则边缘", supportedModes: photoOnly, isGenerative: false),
        .init(id: "Swin2SR_Classical_x4", displayName: "Swin2SR Classical x4", family: "二代经典超分", scale: 4, summary: "细节与压缩修复", supportedModes: photoOnly, isGenerative: false),
        .init(id: "Swin2SR_Realworld_x4", displayName: "Swin2SR Real-world x4", family: "真实世界 Transformer", scale: 4, summary: "真实退化照片复原", supportedModes: photoOnly, isGenerative: false),
        .init(id: "BSRGANx4", displayName: "BSRGAN x4", family: "真实退化生成复原", scale: 4, summary: "模糊和噪点照片的高倍增强", supportedModes: photoOnly, isGenerative: true),
        .init(id: "SwinIR_Lightweight_x4", displayName: "SwinIR Lightweight x4", family: "SwinIR 轻量 4× 网络", scale: 4, summary: "轻量 4× 重建，速度与细节兼顾", supportedModes: photoOnly, isGenerative: false)
    ]

    static let all: [SuperResolutionModelDefinition] = baseModels + photoOnlyModels
    static let `default` = baseModels[2]
    static let moonModel = baseModels[3]
}

struct CaptureTuning: Equatable {
    var exposureBias: Float = -0.3
    var manualExposureEnabled = false
    var iso: Float = 100
    var shutterSeconds: Double = 1.0 / 120.0
    var whiteBalanceKelvin: Float = 5500
    var manualWhiteBalanceEnabled = false
    var focusPosition: Float = 0.85
    var manualFocusEnabled = false
    var sharpening: Double = 0.35
    var noiseReduction: Double = 0.45
    var jpegInsteadOfHEIF = false
}

struct CameraZoomPlan: Equatable {
    let nativeFactor: CGFloat
    let extraCrop: CGFloat
}

enum CameraZoomMapping {
    static let maximumDisplayZoom: CGFloat = 300

    /// 界面显示的是等效焦距倍率（1× = 广角）。虚拟多摄的 videoZoomFactor 基准因机型而异：
    /// 若 constituentDevices 以超广角打头，则 1.0 = 0.5×，显示倍率要乘 2；
    /// 若以广角打头，则 1.0 = 1×，系数为 1。运行时用 deviceUnit(ultraWideIsBase:) 判定。
    static let deviceFactorPerDisplayUnit: CGFloat = 2
    static let telephotoDisplayZoom: CGFloat = 5
    /// 月亮模式的可变范围：5× 长焦光学底座，之后全靠中心裁切，上限 200×。
    static let moonMaximumDisplayZoom: CGFloat = 200

    static func deviceUnit(ultraWideIsBase: Bool) -> CGFloat {
        ultraWideIsBase ? 2 : 1
    }

    static func nearestNativeZoom(to requested: CGFloat) -> CGFloat {
        let stops = CaptureMode.superPixel.zoomStops
        return stops.min { abs(log($0 / requested)) < abs(log($1 / requested)) } ?? 1
    }

    static func plan(requested: CGFloat, mode: CaptureMode, maximumNative: CGFloat, deviceUnit: CGFloat = 2) -> CameraZoomPlan {
        let unit = max(0.5, deviceUnit)
        let maximum = max(0.5, maximumNative)
        let clamped = min(maximumDisplayZoom, max(0.5, requested))
        let display: CGFloat
        switch mode {
        case .moon: display = min(moonMaximumDisplayZoom, max(telephotoDisplayZoom, clamped))
        case .superPixel: display = nearestNativeZoom(to: clamped)
        case .photo: display = clamped
        }
        let desired = display * unit
        // 5× 长焦在设备坐标系里的位置同样是 display(5) × unit，不能写死成 10。
        let telephoto = min(telephotoDisplayZoom * unit, maximum)
        switch mode {
        case .moon:
            return CameraZoomPlan(nativeFactor: telephoto, extraCrop: max(1, desired / telephoto))
        case .superPixel:
            // 高像素模式走 0.5× / 1× / 5× 三颗原生镜头，选哪档就用哪颗，
            // 只有设备变焦上限压不住目标焦距时才让裁切补上。
            let native = min(maximum, max(0.5, desired))
            return CameraZoomPlan(nativeFactor: native, extraCrop: max(1, desired / native))
        case .photo:
            if desired > telephoto {
                return CameraZoomPlan(nativeFactor: telephoto, extraCrop: desired / telephoto)
            }
            return CameraZoomPlan(nativeFactor: min(maximum, max(0.5, desired)), extraCrop: 1)
        }
    }
}

struct ZoomRequestState {
    private(set) var pending: CGFloat?
    private(set) var isScheduled = false

    mutating func enqueue(_ value: CGFloat) -> Bool {
        pending = value
        guard !isScheduled else { return false }
        isScheduled = true
        return true
    }

    mutating func next() -> CGFloat? {
        guard let value = pending else {
            isScheduled = false
            return nil
        }
        pending = nil
        return value
    }

    mutating func reset() {
        pending = nil
        isScheduled = false
    }
}

struct ProcessingOptions {
    let mode: CaptureMode
    let resolution: OutputResolution
    let model: SuperResolutionModelDefinition
    let tuning: CaptureTuning
    let extraDigitalCrop: CGFloat
    let displayZoom: CGFloat
    let nativeZoom: CGFloat
    var frameCount: Int = 1
    var sourceMetadata: [String: Any] = [:]
}

enum GalleryEnhancement: String, CaseIterable, Identifiable {
    case reflection = "消除反光"
    case resuper = "AI 二次超清"
    case macro = "微距增强"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .reflection: return "circle.lefthalf.filled"
        case .resuper: return "wand.and.stars"
        case .macro: return "camera.macro"
        }
    }
}

/// Gallery options are ordered by detail first, then speed, so the picker shows the most
/// detailed choice on top. `algorithmic` options do not load a neural network.
struct GalleryOption: Identifiable, Hashable {
    let id: String
    let name: String
    let detail: Int
    let speed: Int
    let isAlgorithmic: Bool
    let note: String
}

enum GalleryCatalog {
    /// Ten real Core ML models shared with the capture pipeline, ordered by detail.
    static let resuper: [GalleryOption] = [
        .init(id: "SwinIR_Real_x4_GAN", name: "SwinIR Real x4 GAN", detail: 5, speed: 2, isAlgorithmic: false, note: "Transformer 纹理重建，细节最强，耗时最长"),
        .init(id: "RealESRGAN_x4plus", name: "Real-ESRGAN RRDB", detail: 5, speed: 2, isAlgorithmic: false, note: "生成式细节强，可能产生推测纹理"),
        .init(id: "SwinIR_Real_x4_PSNR", name: "SwinIR Real x4 PSNR", detail: 5, speed: 2, isAlgorithmic: false, note: "保真优先，少虚构"),
        .init(id: "Swin2SR_Realworld_x4", name: "Swin2SR Real-world x4", detail: 4, speed: 3, isAlgorithmic: false, note: "真实退化场景稳定"),
        .init(id: "RealESRGAN_Compact", name: "Real-ESRGAN Compact", detail: 4, speed: 3, isAlgorithmic: false, note: "均衡默认"),
        .init(id: "BSRGANx4", name: "BSRGAN x4", detail: 4, speed: 3, isAlgorithmic: false, note: "模糊与噪点修复"),
        .init(id: "SwinIR_Real_x2", name: "SwinIR Real x2", detail: 4, speed: 3, isAlgorithmic: false, note: "FLOAT32 稳定路径"),
        .init(id: "RealESRNet_x4plus", name: "Real-ESRNet", detail: 3, speed: 4, isAlgorithmic: false, note: "保守重建"),
        .init(id: "SwinIR_Lightweight_x4", name: "SwinIR Lightweight x4", detail: 3, speed: 4, isAlgorithmic: false, note: "轻量 4× 快速"),
        .init(id: "SwiftSRGAN_x2", name: "Swift-SRGAN", detail: 3, speed: 5, isAlgorithmic: false, note: "端侧最快")
    ]

    /// Macro relies on the same real weights, biased toward edge and small-detail recovery.
    static let macro: [GalleryOption] = [
        .init(id: "SwinIR_Real_x4_GAN", name: "SwinIR Real x4 GAN", detail: 5, speed: 2, isAlgorithmic: false, note: "复眼、翅脉等细小高频结构"),
        .init(id: "SwinIR_Real_x4_PSNR", name: "SwinIR Real x4 PSNR", detail: 5, speed: 2, isAlgorithmic: false, note: "保真纹理，少推测"),
        .init(id: "RealESRGAN_x4plus", name: "Real-ESRGAN RRDB", detail: 5, speed: 2, isAlgorithmic: false, note: "水滴高光与反射细节"),
        .init(id: "BSRGANx4", name: "BSRGAN x4", detail: 4, speed: 3, isAlgorithmic: false, note: "近摄景深模糊修复"),
        .init(id: "Swin2SR_Realworld_x4", name: "Swin2SR Real-world x4", detail: 4, speed: 3, isAlgorithmic: false, note: "真实近摄退化"),
        .init(id: "RealESRGAN_Compact", name: "Real-ESRGAN Compact", detail: 4, speed: 3, isAlgorithmic: false, note: "均衡"),
        .init(id: "SwinIR_Lightweight_x2", name: "SwinIR Lightweight x2", detail: 4, speed: 4, isAlgorithmic: false, note: "规则纹理与绒毛"),
        .init(id: "RFDN_AIM", name: "RFDN", detail: 3, speed: 4, isAlgorithmic: false, note: "轻量细节重建"),
        .init(id: "SwinIR_Lightweight_x4", name: "SwinIR Lightweight x4", detail: 3, speed: 4, isAlgorithmic: false, note: "快速预览"),
        .init(id: "SwiftSRGAN_x2", name: "Swift-SRGAN", detail: 3, speed: 5, isAlgorithmic: false, note: "最快")
    ]

    /// Reflection suppression is a physical/algorithmic pass (specular mask + gradient-domain
    /// inpainting). These are ten strength/preservation presets, not ten trained networks, and
    /// the UI labels them as such instead of implying a learned model.
    static let reflection: [GalleryOption] = {
        let levels: [(String, Int)] = [("极轻", 1), ("很轻", 2), ("轻", 3), ("偏轻", 4), ("标准", 5),
                                       ("偏强", 6), ("强", 7), ("很强", 8), ("极强", 9), ("极限", 10)]
        return levels.map { name, value in
            GalleryOption(
                id: "reflect-\(value)",
                name: "反光抑制 · \(name)",
                detail: value,
                speed: max(1, 6 - value / 2),
                isAlgorithmic: true,
                note: value >= 8 ? "强力抹除，可能削弱玻璃后的真实纹理" : "保留玻璃后真实纹理优先"
            )
        }
    }()

    static func options(for enhancement: GalleryEnhancement) -> [GalleryOption] {
        switch enhancement {
        case .reflection: return reflection
        case .resuper: return resuper
        case .macro: return macro
        }
    }
}
