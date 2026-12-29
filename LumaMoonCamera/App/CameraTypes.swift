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
}

enum OutputResolution: Int, CaseIterable, Identifiable {
    case mp12 = 12
    case mp24 = 24
    case mp48 = 48
    case mp100 = 100
    case mp200 = 200

    var id: Int { rawValue }
    var title: String { "\(rawValue)MP" }
    var pixelCount: Int { rawValue * 1_000_000 }

    static let standard: [OutputResolution] = [.mp12, .mp24, .mp48]
    static let superPixel: [OutputResolution] = [.mp100, .mp200]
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

    static let all: [SuperResolutionModelDefinition] = [
        .init(id: "RFDN_AIM", displayName: "RFDN", family: "轻量残差蒸馏", scale: 4, summary: "轻量高倍率细节重建"),
        .init(id: "BSRNet_x4", displayName: "BSRNet", family: "真实退化非生成复原", scale: 4, summary: "减少生成纹理，偏向保真"),
        .init(id: "RealESRGAN_Compact", displayName: "Real-ESRGAN Compact", family: "真实场景复原", scale: 4, summary: "默认真实照片增强"),
        .init(id: "RealESRGAN_x4plus", displayName: "Real-ESRGAN RRDB", family: "生成式真实超分", scale: 4, summary: "纹理较强，耗时较长"),
        .init(id: "RealESRNet_x4plus", displayName: "Real-ESRNet", family: "非生成式真实超分", scale: 4, summary: "较少虚构纹理"),
        .init(id: "SwinIR_Lightweight_x2", displayName: "SwinIR Lightweight", family: "轻量 Transformer", scale: 2, summary: "规则纹理与文字"),
        .init(id: "SwinIR_Real_x2", displayName: "SwinIR Real", family: "真实场景 Transformer", scale: 2, summary: "高倍率自然细节"),
        .init(id: "Swin2SR_Lightweight_x2", displayName: "Swin2SR", family: "二代 Swin Transformer", scale: 2, summary: "压缩伪影与细节修复"),
        .init(id: "BSRGANx2", displayName: "BSRGAN", family: "真实退化复原", scale: 2, summary: "真实噪点与模糊照片"),
        .init(id: "SwiftSRGAN_x2", displayName: "Swift-SRGAN", family: "轻量生成式超分", scale: 2, summary: "端侧快速细节增强")
    ]

    static let `default` = all[2]
    static let moonModel = all[4]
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
    static func plan(requested: CGFloat, virtualMultiplier: CGFloat, maximumNative: CGFloat) -> CameraZoomPlan {
        let multiplier = max(0.5, virtualMultiplier)
        let native = min(maximumNative, max(0.5, requested * multiplier))
        return CameraZoomPlan(nativeFactor: native, extraCrop: max(1, requested * multiplier / maximumNative))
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
}
