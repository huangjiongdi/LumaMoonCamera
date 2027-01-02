import Foundation
import CoreGraphics

enum CaptureMode: Int, CaseIterable, Identifiable {
    case moon = 0
    case photo = 1
    case superPixel = 2
    case macro = 3

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .moon: return "超级月亮"
        case .photo: return "拍照"
        case .superPixel: return "超级像素"
        case .macro: return "超级微距"
        }
    }

    var zoomStops: [CGFloat] {
        switch self {
        case .moon: return [5, 10, 20, 50, 100, 200]
        case .superPixel: return [0.5, 1, 5]
        case .macro: return [0.5, 1, 2, 5, 10, 20, 30, 40, 50, 60]
        case .photo: return [0.5, 1, 2, 5, 10, 30, 50, 100, 150, 200, 250, 300]
        }
    }

    /// 各模式自己的条目表：拍照 40 款、月亮 20 款、超级像素 20 款，都按「越精细越真实 → 越快」排。
    /// 超级微距与主拍照共用同一批模型条目，处理链路也完全一样，区别只在锁定的镜头与倍率范围。
    var models: [SuperResolutionModelDefinition] {
        switch self {
        case .moon: return SuperResolutionModelDefinition.moonModels
        case .photo: return SuperResolutionModelDefinition.captureModels
        case .superPixel: return SuperResolutionModelDefinition.superPixelModels
        case .macro: return SuperResolutionModelDefinition.captureModels
        }
    }

    var defaultModel: SuperResolutionModelDefinition {
        switch self {
        case .moon: return .moonModel
        case .photo: return .default
        case .superPixel: return .superPixelDefault
        case .macro: return .default
        }
    }

    /// 每个模式允许的输出像素档。超级月亮 v11.3 起加入 48MP：月盘是内置月面母版直接绘制的
    /// 矢量级合成（不是把传感器像素硬拉大），48MP 画布能让环形山壁吃下超清的锐化增益，
    /// 又不至于像 100MP 那样只把同一张贴图铺得更开。
    /// 超级微距走超广角 12MP 母版，输出档从 12MP 一直到 200MP。
    var resolutions: [OutputResolution] {
        switch self {
        case .moon: return [.mp12, .mp24, .mp48]
        case .superPixel: return OutputResolution.superPixel
        case .macro: return OutputResolution.macro
        case .photo: return OutputResolution.standard
        }
    }

    /// 把任意档位收进当前模式的允许范围：月亮超过 24MP 一律按 24MP 出。
    func clampResolution(_ resolution: OutputResolution) -> OutputResolution {
        let allowed = resolutions
        if allowed.contains(resolution) { return resolution }
        return allowed.last ?? resolution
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
    case mp400 = 400

    var id: Int { rawValue }
    var title: String { "\(rawValue)MP" }
    var pixelCount: Int { rawValue * 1_000_000 }

    /// 主界面一次排开：12 / 24 / 48 在最前，50 / 64 紧随其后，100MP 也并进同一行。
    static let standard: [OutputResolution] = [.mp12, .mp24, .mp48, .mp50, .mp64, .mp100]
    /// 高像素（超级像素）保留 200MP 与 400MP 两档，400MP 排在 200MP 旁边。
    static let superPixel: [OutputResolution] = [.mp200, .mp400]
    /// 超级微距：超广角母版 12MP 起，一路到 200MP。
    static let macro: [OutputResolution] = [.mp12, .mp24, .mp48, .mp50, .mp64, .mp100, .mp200]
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

/// 同一份真实权重下的两套处理预设。不是两套网络，差别在分块重叠、锐化级数和画布预算，
/// 结果与耗时都真的不同，界面上也照这个说法标注。
enum EffortPreset: String, CaseIterable, Identifiable {
    case fine = "精细"
    case quick = "快速"

    var id: String { rawValue }
    var overlapMultiplier: Double { self == .fine ? 1.0 : 0.45 }
    var budgetMultiplier: Double { self == .fine ? 1.0 : 0.9 }
    var sharpenOffset: Double { self == .fine ? 0.16 : -0.05 }
    var summary: String {
        switch self {
        case .fine: return "重叠约 28px、双级锐化，接缝最少、最耗时"
        case .quick: return "重叠约 8px、单级锐化，出片最快"
        }
    }
}

/// 超分条目的六个"模式"，按轻重度从极轻排到最重。
///
/// 用户的要求是「6 个模式各自 10 个模型，上面写模式·轻重度，下面写速度和效果，
/// 排名先速度后效果」。所以每个模式是一条独立的挑选规则：同一批真实权重，
/// 按该模式的侧重排序后取前 10 只，再套上该模式的预设。条目 id 带模式前缀，
/// 六个模式互不覆盖；实际跑的还是那只真实 `.mlmodelc`，没有新增任何假模型。
enum ModelLane: String, CaseIterable, Identifiable, Hashable {
    case fastest, light, balanced, fine, extreme, faithful

    var id: String { rawValue }

    /// 模式名。
    var title: String {
        switch self {
        case .fastest: return "极速"
        case .light: return "轻量"
        case .balanced: return "均衡"
        case .fine: return "精细"
        case .extreme: return "极限"
        case .faithful: return "保真"
        }
    }

    /// 轻重度。
    var weight: String {
        switch self {
        case .fastest: return "极轻"
        case .light: return "轻"
        case .balanced: return "中"
        case .fine: return "中重"
        case .extreme: return "重"
        case .faithful: return "最重 · 少虚构"
        }
    }

    /// 列表上的分组标题：`极速 · 极轻`。
    var headline: String { "\(title) · \(weight)" }

    /// 该模式统一使用的推理预设。
    var preset: EffortPreset {
        switch self {
        case .fastest, .light, .balanced: return .quick
        case .fine, .extreme, .faithful: return .fine
        }
    }
}

struct SuperResolutionModelDefinition: Identifiable, Hashable {
    /// 真实 Core ML 权重名，对应 IPA 里的一只 `.mlmodelc`。
    let baseID: String
    /// 该权重采用的处理预设。
    let preset: EffortPreset
    /// 所属的"模式"（六档轻重度之一）。nil 表示不属于任何模式，只作内部权重条目。
    let lane: ModelLane?
    let displayName: String
    let family: String
    let scale: Int
    let summary: String
    let supportedModes: [CaptureMode]
    let isGenerative: Bool
    /// 真实度 1–5：越高越接近真实重建、越少凭空生成纹理。
    let detailRank: Int
    /// 速度 1–5：1 最慢，5 最快。列表按「越精细越真实 → 越快」排序。
    let speedRank: Int

    /// 条目 id = 权重名 + 预设，保证每个条目都是唯一可选的真实组合。
    var id: String {
        if let lane { return "\(lane.rawValue)#\(baseID)@\(preset.rawValue)" }
        return "\(baseID)@\(preset.rawValue)"
    }
    var qualifiedName: String { "\(displayName) · \(preset.rawValue)预设" }

    var detailStars: String {
        String(repeating: "★", count: max(1, min(5, detailRank))) + String(repeating: "☆", count: 5 - max(1, min(5, detailRank)))
    }

    var speedStars: String {
        String(repeating: "★", count: max(1, min(5, speedRank))) + String(repeating: "☆", count: 5 - max(1, min(5, speedRank)))
    }

    var speedLabel: String {
        switch speedRank {
        case 5: return "很快"
        case 4: return "较快"
        case 3: return "中等"
        case 2: return "较慢"
        default: return "很慢"
        }
    }

    /// 粗略耗时提示，按原生倍率与模型族给出量级，不承诺秒数。
    var costHint: String {
        let scaleHint = scale >= 4 ? "4× 两万级分块" : "2× 分块较少"
        return "\(speedLabel) · \(scaleHint)"
    }

    var rankLine: String {
        "真实度 \(detailStars) · 速度 \(speedStars)（\(speedLabel)）"
    }

    private struct Spec {
        let id: String
        let name: String
        let family: String
        let scale: Int
        let summary: String
        let generative: Bool
        let detail: Int
        let speed: Int
    }

    /// 二十只真实 Core ML 权重（IPA 里二十个 .mlmodelc），每个模式在这批权重上
    /// 组合出各自的可选条目：拍照 20×2 预设 = 40 款，月亮 20 款，超级像素 20 款。
    private static let specs: [Spec] = [
        .init(id: "SwinIR_Real_x4_GAN", name: "SwinIR Real x4 GAN", family: "真实场景 Transformer", scale: 4, summary: "高倍自然纹理重建，细节最强、耗时最长", generative: true, detail: 5, speed: 2),
        .init(id: "RealESRGAN_x4plus", name: "Real-ESRGAN RRDB", family: "生成式真实超分", scale: 4, summary: "纹理较强，耗时较长", generative: true, detail: 5, speed: 2),
        .init(id: "SwinIR_Real_x4_PSNR", name: "SwinIR Real x4 PSNR", family: "保真 Transformer", scale: 4, summary: "偏向可辨认度和保真，少虚构", generative: false, detail: 5, speed: 2),
        .init(id: "SwinIR_Classical_x4", name: "SwinIR Classical x4", family: "经典超分 Transformer", scale: 4, summary: "干净图像和规则边缘", generative: false, detail: 4, speed: 2),
        .init(id: "Swin2SR_Realworld_x4", name: "Swin2SR Real-world x4", family: "真实世界 Transformer", scale: 4, summary: "真实退化照片复原", generative: false, detail: 4, speed: 3),
        .init(id: "SwinIR_Real_x2", name: "SwinIR Real x2", family: "真实场景 Transformer", scale: 2, summary: "FLOAT32 稳定路径，自然细节", generative: true, detail: 4, speed: 3),
        .init(id: "BSRGANx4", name: "BSRGAN x4", family: "真实退化生成复原", scale: 4, summary: "模糊和噪点照片的高倍增强", generative: true, detail: 4, speed: 3),
        .init(id: "RealESRGAN_Compact", name: "Real-ESRGAN Compact", family: "真实场景复原", scale: 4, summary: "默认真实照片增强", generative: true, detail: 4, speed: 3),
        .init(id: "Swin2SR_Classical_x4", name: "Swin2SR Classical x4", family: "二代经典超分", scale: 4, summary: "细节与压缩修复", generative: false, detail: 4, speed: 3),
        .init(id: "RealESRGeneral_WDN_x4", name: "Real-ESR General WDN", family: "真实场景保守复原", scale: 4, summary: "削弱生成纹理的日常版本", generative: true, detail: 4, speed: 3),
        .init(id: "RealESRGAN_x2plus", name: "Real-ESRGAN x2 RRDB", family: "生成式真实超分", scale: 2, summary: "较低原生倍率，偏向自然纹理", generative: true, detail: 4, speed: 3),
        .init(id: "RealESRGAN_Anime6B_x4", name: "Real-ESRGAN Anime 6B", family: "动漫与线条超分", scale: 4, summary: "插画、屏幕和清晰线条", generative: true, detail: 3, speed: 3),
        .init(id: "RealESRNet_x4plus", name: "Real-ESRNet", family: "非生成式真实超分", scale: 4, summary: "保守重建，较少虚构纹理", generative: false, detail: 3, speed: 4),
        .init(id: "SwinIR_Lightweight_x4", name: "SwinIR Lightweight x4", family: "SwinIR 轻量 4× 网络", scale: 4, summary: "轻量 4× 重建，速度与细节兼顾", generative: false, detail: 3, speed: 4),
        .init(id: "SwinIR_Lightweight_x2", name: "SwinIR Lightweight", family: "轻量 Transformer", scale: 2, summary: "规则纹理与文字", generative: false, detail: 3, speed: 4),
        .init(id: "Swin2SR_Lightweight_x2", name: "Swin2SR", family: "二代 Swin Transformer", scale: 2, summary: "压缩伪影与细节修复", generative: false, detail: 3, speed: 4),
        .init(id: "BSRNet_x4", name: "BSRNet", family: "真实退化非生成复原", scale: 4, summary: "减少生成纹理，偏向保真", generative: false, detail: 3, speed: 4),
        .init(id: "RFDN_AIM", name: "RFDN", family: "轻量残差蒸馏", scale: 4, summary: "轻量高倍率细节重建", generative: false, detail: 3, speed: 4),
        .init(id: "BSRGANx2", name: "BSRGAN", family: "真实退化复原", scale: 2, summary: "真实噪点与模糊照片", generative: true, detail: 3, speed: 4),
        .init(id: "SwiftSRGAN_x2", name: "Swift-SRGAN", family: "轻量生成式超分", scale: 2, summary: "端侧快速细节增强", generative: true, detail: 2, speed: 5)
    ]

    private static let modeOrder: [CaptureMode] = [.moon, .photo, .superPixel]

    private static func make(_ spec: Spec, preset: EffortPreset, mode: CaptureMode,
                            lane: ModelLane? = nil) -> SuperResolutionModelDefinition {
        SuperResolutionModelDefinition(
            baseID: spec.id,
            preset: preset,
            lane: lane,
            displayName: spec.name,
            family: spec.family,
            scale: spec.scale,
            summary: spec.summary,
            supportedModes: [mode],
            isGenerative: spec.generative,
            detailRank: spec.detail,
            speedRank: max(1, min(5, preset == .quick ? spec.speed + 1 : spec.speed)))
    }

    private static func rankSort(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.detailRank != rhs.detailRank { return lhs.detailRank > rhs.detailRank }
        if lhs.preset != rhs.preset { return lhs.preset == .fine }
        return lhs.speedRank < rhs.speedRank
    }

    /// 实时超清只收 10 款：从二十只真实权重里按速度挑最快的 10 只（同速再按真实度排），
    /// 统一走快速预设——实时要的是每帧都跑得完，所以不进慢网络，也不假装有。
    static let realtimeModels: [SuperResolutionModelDefinition] = {
        let fast = specs
            .map { make($0, preset: .quick, mode: .photo) }
            .sorted { lhs, rhs in
                if lhs.speedRank != rhs.speedRank { return lhs.speedRank > rhs.speedRank }
                return lhs.detailRank > rhs.detailRank
            }
        return Array(fast.prefix(10))
    }()

    /// 按 id 找实时超清模型；空串给默认（最快那只）。
    static func realtimeModel(id: String) -> SuperResolutionModelDefinition? {
        if id.isEmpty { return realtimeModels.first }
        return realtimeModels.first { $0.id == id } ?? realtimeModels.first
    }

    /// 「先速度、后效果」：用户指定的列表顺序。
    private static func speedFirstSort(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.speedRank != rhs.speedRank { return lhs.speedRank > rhs.speedRank }
        if lhs.detailRank != rhs.detailRank { return lhs.detailRank > rhs.detailRank }
        // 兜底键必须唯一：同一只权重会在不同档位里重复出现，displayName 相同就会
        // 让比较器退化成「既不小于也不大于」的等价关系，排序结果不再稳定，
        // 表现出来就是列表里偶发一次速度回退。用 id（含 lane 与预设）收口。
        return lhs.id < rhs.id
    }

    /// 每个模式从二十只真实权重里挑 10 只——六种排序各不一样，所以六个模式里的
    /// 模型清单确实不同，不是同一份列表换个标题。
    private static func pick(_ lane: ModelLane) -> [Spec] {
        let sorted: [Spec]
        switch lane {
        case .fastest:
            sorted = specs.sorted { $0.speed != $1.speed ? $0.speed > $1.speed : $0.detail > $1.detail }
        case .light:
            sorted = specs.sorted { $0.speed * 2 + $0.detail != $1.speed * 2 + $1.detail
                ? $0.speed * 2 + $0.detail > $1.speed * 2 + $1.detail : $0.speed > $1.speed }
        case .balanced:
            sorted = specs.sorted { $0.detail + $0.speed != $1.detail + $1.speed
                ? $0.detail + $0.speed > $1.detail + $1.speed : $0.detail > $1.detail }
        case .fine:
            sorted = specs.sorted { lhs, rhs in
                let l = lhs.detail * 2 + lhs.speed, r = rhs.detail * 2 + rhs.speed
                if l != r { return l > r }
                return lhs.speed > rhs.speed
            }
        case .extreme:
            sorted = specs.sorted { lhs, rhs in
                let l = lhs.detail * 3 + lhs.speed, r = rhs.detail * 3 + rhs.speed
                if l != r { return l > r }
                return lhs.speed > rhs.speed
            }
        case .faithful:
            sorted = specs.sorted { lhs, rhs in
                let l = (lhs.generative ? 0 : 4) + lhs.detail, r = (rhs.generative ? 0 : 4) + rhs.detail
                if l != r { return l > r }
                return lhs.detail > rhs.detail
            }
        }
        return Array(sorted.prefix(10))
    }

    /// 六模式 × 10 款。
    private static func laneModels(_ mode: CaptureMode) -> [SuperResolutionModelDefinition] {
        // 档位顺序本身就是"由快到重"，档内再按速度 → 效果排一次。
        //
        // 不能把 60 条混在一起按 speedRank 全局排：不同档位用的预设不同（快速预设的
        // speedRank 被 +1 抬过），混排会把"保真"档的条目插到"极速"档前面，用户看到的
        // 排序就不再是"先速度后效果"。所以分档拼接，档内单独排序。
        var out: [SuperResolutionModelDefinition] = []
        for lane in ModelLane.allCases {
            let picked = pick(lane).sorted { lhs, rhs in
                if lhs.speed != rhs.speed { return lhs.speed > rhs.speed }
                if lhs.detail != rhs.detail { return lhs.detail > rhs.detail }
                return lhs.id < rhs.id
            }
            for spec in picked {
                out.append(make(spec, preset: lane.preset, mode: mode, lane: lane))
            }
        }
        return out
    }

    /// 拍照：6 个模式 × 各自 10 款 = 60 款，先速度后效果。
    static let captureModels: [SuperResolutionModelDefinition] = laneModels(.photo)

    /// 超级月亮：同样 6 × 10。
    static let moonModels: [SuperResolutionModelDefinition] = laneModels(.moon)

    /// 超级像素：同样 6 × 10。
    static let superPixelModels: [SuperResolutionModelDefinition] = laneModels(.superPixel)

    /// 二十只真实权重的原始条目，供回退与权重清点使用。
    static let allBase: [SuperResolutionModelDefinition] = specs.map { make($0, preset: .fine, mode: .photo) }

    static let all: [SuperResolutionModelDefinition] = captureModels

    static let `default` = captureModels.first { $0.baseID == "RealESRGAN_Compact" && $0.preset == .fine }
        ?? captureModels.first { $0.baseID == "RealESRGAN_Compact" }
        ?? captureModels[0]
    static let moonModel = moonModels.first { $0.baseID == "RealESRGAN_x4plus" } ?? moonModels[0]
    /// 超级像素默认用 Real-ESRGAN Compact：真实权重里最均衡的一只，200/400MP 画布下不会把
    /// 大量推测纹理叠进成片，出片速度和细节平衡都最稳。
    static let superPixelDefault = superPixelModels.first { $0.baseID == "RealESRGAN_Compact" } ?? superPixelModels[0]
}

/// 月亮的生成方式。
///
/// - `detected`：先找圆形光源，找到了就**把月亮画在光源真实位置上**（圆心 = 拟合圆心、直径 = 2×半径），
///   找不到清晰圆边时退回居中构图，不会不出图；
/// - `direct`：不看光源，直接按居中构图出一幅（黑底 + 一轮满月）。
///
/// 两种方式都不使用原图像素，区别只在"月亮放在哪里"。
enum MoonGenerationMode: String, CaseIterable, Identifiable, Codable {
    case detected
    case direct

    var id: String { rawValue }
    var title: String {
        switch self {
        case .detected: return "识别后生成"
        case .direct: return "直接生成"
        }
    }
    var detail: String {
        switch self {
        case .detected: return "先找圆形光源，按它真实的圆心与半径把月亮画在光源位置；找不到就居中"
        case .direct: return "不找光源，直接出一幅居中的黑底满月"
        }
    }
}

/// 月亮清晰度：两档各用一张内置月面母版，不是同一张图改个滑杆。
///
/// - `standard`：柔和、接近肉眼/小口径望远镜的观感，手持随手拍最自然；
/// - `ultra`：月海边界与环形山壁的纹理更密更硬，成片再叠两级 unsharp，细节最足。
///
/// 两档的对比拉伸窗口也不同：ultra 母版本身对比更高，窗口收窄一点才不会把月海压成死黑。
enum MoonClarity: String, CaseIterable, Identifiable, Codable {
    case standard
    case ultra
    /// 极清：第三张母版（用户提供的 3240 方图），纹理最密、对比最强。
    case extreme

    var id: String { rawValue }
    var title: String {
        switch self {
        case .standard: return "标准"
        case .ultra: return "超高清"
        case .extreme: return "极清"
        }
    }
    var detail: String {
        switch self {
        case .standard: return "内置标准月面母版，质感柔、颗粒轻，随手拍最自然"
        case .ultra: return "内置超高清月面母版，月海与环形山壁更密更硬，成片最锐"
        case .extreme: return "内置极清母版，环形山壁与辐射纹最密，最经得起放大看"
        }
    }
    /// 内置 PNG 的文件名（Resources/Moon 下）。
    var textureName: String {
        switch self {
        case .standard: return "moonStandard"
        case .ultra: return "moonUltra"
        case .extreme: return "moonExtreme"
        }
    }
    /// 贴图 → 亮度的对比拉伸窗口：低端、跨度、gamma。
    var contrastWindow: (low: Double, span: Double, gamma: Double) {
        switch self {
        case .standard: return (0.05, 0.72, 0.80)
        case .ultra: return (0.08, 0.66, 0.70)
        case .extreme: return (0.07, 0.70, 0.66)
        }
    }
}

/// 5× 以上的手持防抖档位。五档不是摆设：每档都直接改三处真实参数——
/// 姿态补偿的跟随速度、单帧最大抵消幅度、以及"构图跟手"的时间常数，
/// 再由倍率换算成预览与成片共用的补偿增益。档位越高，抵得越快、幅度越大，
/// 但画面越"粘"（缓慢平移会有一点点拖尾感）；档位越低越自然，抖得更明显。
enum StabilizationLevel: Int, CaseIterable, Identifiable, Codable {
    case light = 0
    case standard = 1
    case normal = 2
    case medium = 3
    case strong = 4

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .light: return "轻微"
        case .standard: return "标准"
        case .normal: return "正常"
        case .medium: return "中等"
        case .strong: return "超强"
        }
    }

    /// 设置页一句话说明，讲清楚这一档实际改了什么，不写空话。
    var detail: String {
        switch self {
        case .light: return "只压高频微颤，构图跟手最快，几乎感觉不到防抖在动"
        case .standard: return "对付走路时的轻晃，抵消幅度上限 4% 画面"
        case .normal: return "手持长焦的默认档，抵消上限 6%，构图仍跟手"
        case .medium: return "抵消上限 8.5%，缓慢平移会有一点点粘滞感"
        case .strong: return "抵消上限 11.5%，最强抑制，代价是构图跟手最慢"
        }
    }

    /// 一档对应的真实数值。所有字段都被 MotionStabilizer 与预览/成片补偿实际读取。
    struct Profile: Equatable {
        /// 姿态低通系数：越大跟得越紧，抵消越及时（高频抖全靠它）。
        let smoothing: Double
        /// 单帧最大抵消幅度（归一化到画面宽/高）。
        let limit: Double
        /// 参考姿态跟手速度：越小越"锁构图"，慢性平移不会被抵消掉。
        let follow: Double
        /// 死区：小于此值的偏移归零，避免把亚像素微颤来回放大成"呼吸"。
        let deadband: Double
        /// 5× 时的补偿增益基数。
        let baseGain: Double
        /// 补偿增益上限（200× 时的倍数）。
        let gainCap: Double
        /// 姿态采样与预览刷新频率。
        let refreshHz: Double
        /// 成片侧额外裁切余量：抵消幅度越大，越需要留边，否则反向平移会露黑角。
        let cropMargin: Double

        /// 倍率 → 补偿增益。5× 起算，随倍率次线性上升：同样的手抖角度，放大越多偏得越远。
        func gain(displayZoom: CGFloat) -> Double {
            let ratio = max(1, Double(displayZoom) / 5.0)
            let scaled = baseGain * pow(ratio, 0.65)
            return min(gainCap, scaled)
        }
    }

    var profile: Profile {
        switch self {
        case .light:
            return Profile(smoothing: 0.22, limit: 0.030, follow: 0.050, deadband: 0.00160,
                           baseGain: 0.35, gainCap: 0.80, refreshHz: 30, cropMargin: 0.03)
        case .standard:
            return Profile(smoothing: 0.28, limit: 0.040, follow: 0.042, deadband: 0.00110,
                           baseGain: 0.55, gainCap: 1.10, refreshHz: 60, cropMargin: 0.04)
        case .normal:
            return Profile(smoothing: 0.36, limit: 0.060, follow: 0.034, deadband: 0.00070,
                           baseGain: 0.78, gainCap: 1.45, refreshHz: 60, cropMargin: 0.06)
        case .medium:
            return Profile(smoothing: 0.46, limit: 0.085, follow: 0.026, deadband: 0.00040,
                           baseGain: 1.05, gainCap: 1.95, refreshHz: 60, cropMargin: 0.09)
        case .strong:
            return Profile(smoothing: 0.58, limit: 0.115, follow: 0.018, deadband: 0.00020,
                           baseGain: 1.35, gainCap: 2.60, refreshHz: 60, cropMargin: 0.12)
        }
    }
}

struct CaptureTuning: Equatable, Codable {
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

    /// 模型进度 · 精细程度：控制分块重叠、后处理锐化与二次细节增强的强度。
    var detailLevel: Double = 0.55
    /// 模型进度 · 处理程度：控制工作画布预算与分块密度，越高越吃时间。
    var effortLevel: Double = 0.5
    /// 边缘锐化（棱角）：小半径、较高强度的轮廓增强，超分之前就跑，专门让边缘"有棱有角"。
    var edgeSharpenLevel: Double = 0.62
    /// 超长焦加强：5× 以上自动叠一档降噪 + 边缘锐化，专治超长焦那层糊。
    var highZoomEdgeBoost = true
    /// 锐化去噪：先降噪 → 超分 → 锐化 → 高保真重采样，真的走两段，不是开关摆设。
    var sharpDenoiseEnabled = true
    /// 高倍率防抖：5× 以上按下快门后多等一倍时间（0.4s → 0.8s）让硬件变焦与 OIS 停稳。
    /// v2.4 起默认不做多帧连拍融合——所有拍摄模式都是单帧，噪点全部由后处理链路解决。
    var highZoomEISEnabled = true
    /// 多帧合成（5 帧）：默认关闭，按下快门只拍一张、立刻出片，行为与 v2.2 一致。
    /// 只有在这里手动打开，拍照／超级像素／超级微距才会连拍 5 帧做配准平均；
    /// 超级月亮不受此开关影响，恒为三帧——那不是降噪手段，是圆形光源对齐算法需要多帧。
    var multiFrameFusionEnabled = false
    /// 超长焦平滑（30× 以上）：默认开启。30× 再往上，真实像素本来就少，设备数字变焦会把
    /// 传感器噪点放大成一粒粒"芝麻"，4× 超分再一描边就是满屏颗粒。打开后这一段改成
    /// 「先把颗粒整体抹平 → 再超清」，并压低这一档的锐化，宁可少一点硬边也不要砂纸感。
    var ultraTeleSmoothEnabled = true
    /// 超长焦平滑强度（0.3–1，默认 0.85）：决定 30× 以上的抹平厚度。
    /// v2.8 起真实生效：0.85 时源图柔化半径约 2.9px、超清后平坦区再补一层约 4.9px 的
    /// "只糊平坦区、不碰轮廓"混合；拉到 1 更干净更软，压到 0.3 只拔斑点。
    var ultraTeleSmoothLevel: Double = 0.85
    /// App 内相册保留成片：默认开启。存的是**成片本身**（和写进系统相册的是同一份字节，
    /// 不是另存的相机原图），只为让「点缩略图 → 相册」能立刻看到刚拍的那张。
    /// 关掉后图库只会显示系统相册写入失败时的兜底副本。
    var keepAlbumCopyEnabled = true
    /// 实时 AI 超清望远：30× 以上预览框上方胶囊，可随时开关。
    var realtimeSuperResEnabled = true
    /// 实时超清用哪一只模型（10 款真实轻量权重之一，空串＝默认最快那只）。
    var realtimeSuperResModelID = ""
    /// 非线性变焦：默认关闭。关闭时按倍率固定分段锁镜头（0.5–0.9 超广角、1–4.9 主摄、
    /// 5–300 长焦），跨段直接换 input。打开后整台相机改接虚拟多摄像（triple / dual wide），
    /// 由 AVFoundation 自己在传感器之间交接，倍率 0.5→300 是连续推近，不跳。
    /// 每次切换这个开关都会重启会话、重新加载相机设备。
    /// 默认打开：整段接虚拟多摄，0.5×–300× 连续、跨镜头不断流。
    /// 关掉就退回物理镜头直切（每颗镜头各走自己的链路，跨段会断一下）。
    var nonlinearZoomEnabled = true
    /// 自适应镜头：默认关闭。打开后同样整机改接虚拟多摄像，但镜头由系统按光线、
    /// 对焦距离和视场自己挑（近处自动落超广角、暗光落主摄、远处落长焦），
    /// 用户只管拧倍率。能和上面的非线性变焦同时开，两个都关就是分段锁单镜头。
    var adaptiveLensEnabled = false
    /// 极致防抖：默认关闭。EIS 之外再加一层"算出来再反推回去"的稳定：
    /// 30× 以上按下快门时连拍 3 帧，用画面特征做亚像素配准，把三帧对齐后合成一帧，
    /// 手持抖动被平均掉，等效把长焦的抖动幅度压掉一半以上。关闭时仍是单帧快出。
    var extremeStabilizationEnabled = false
    /// 识别拍摄方向 · 自动旋转照片：默认开启。每次按下快门前读一次设备真实姿态
    /// （竖拿/横拿/倒拿，含地平线微倾），把照片输出连接旋转到「画面正立」的角度，
    /// 再交给后处理。关掉后一律按竖拍输出，行为和 v2.7 一致。
    var autoRotatePhotoEnabled = true
    /// 细节回注强度：把真实（低分辨率）像素的边缘高频按这个强度混回超分结果。
    /// v2.3 起只混"边缘带"，不再全图按比例叠——全图叠一层低分辨率图正是涂抹感的来源。
    var detailMixLevel: Double = 0.55
    /// 月面形状的优先权：v11.2 起超级月亮一律按满月出图，识别已停用。
    /// 字段保留只为兼容「记忆模式」里旧版本落盘的设置，不再影响任何输出。
    var moonPhasePriority: MoonPhasePriority = .captured
    /// 5× 以上手持防抖档位（轻微 / 标准 / 正常 / 中等 / 超强）。默认「中等」：
    /// 5× 起长焦本身就放大抖动，v11.3 把出厂默认从「正常」提到「中等」（抵消上限 8.5%），
    /// 想更自然可以手动降到「轻微/标准」——五档改的都是真实姿态补偿参数，不是显示用标签。
    var stabilizationLevel: StabilizationLevel = .medium
    /// 月亮清晰度（标准 / 超高清），各用一张内置月面母版。
    var moonClarity: MoonClarity = .ultra
    /// 月亮生成方式：识别后按光源位置生成 / 直接居中生成。
    var moonGenerationMode: MoonGenerationMode = .detected
    /// 每次拍月亮随机一个 ±10 的白平衡偏移（整盘统一偏暖或偏冷，不是局部色差）。
    var moonRandomWhiteBalance: Bool = false
    /// 随机清晰度：打开后每次成片的清晰度在母版的 75%–200% 之间随机；
    /// 关掉就是固定 200%（母版原清晰度 + 满额锐化）。压画质靠软化母版，提画质靠加强锐化与对比。
    var moonRandomClarity: Bool = false
    /// 回退 1.0.1 的防抖：关掉预览层的反向推移，只保留系统的视频稳定。
    ///
    /// 1.0.1 那时候没有自研补偿，全靠 `preferredVideoStabilizationMode = .auto`，
    /// 5× 以上反而更稳——我们的"反向推画面"在高倍率会把残余抖动连同画质一起放大，
    /// 用户的原话是"高倍率防抖不如 1.0.1"。打开这一项就退回那套行为：
    /// 不推画面、不放大余量，只在硬件/系统层做稳定；非线性变焦与自适应镜头同样适用。
    var legacyStabilization: Bool = false
    /// 旧版自适应镜头：不按对焦距离分远近三档，只按倍率固定分段（0.5–0.9 超广角 / 1–4.9 主摄 / 5+ 长焦）。
    /// 实验性开关，打开只改这一条，其余照旧。
    var legacyAdaptiveLens: Bool = false
    /// 旧版非线性变焦：退出虚拟多摄，直接用物理镜头按倍率硬切（每颗镜头各自独立处理）。
    /// 实验性开关，代价是跨镜头会断流一下，收益是每颗镜头都用自己最完整的画质链路。
    var legacyNonlinearZoom: Bool = false
    /// 超级月亮要不要走 AI 超清。
    ///
    /// 关（默认）：黑底 + 内置月面母版，按拍摄分辨率直接出片，不再放大、不再二次锐化；
    /// 开：在合成图上继续跑 AI 超分（仍按 2 倍边长封顶）。
    /// 全局 AI 超清总开关。关掉＝这张照片不做任何 AI 超分、不放大、不做超清后的锐化，
    /// 直接把传感器拍到的原图存下来（分辨率就是实拍分辨率）。
    var aiSuperResolutionEnabled: Bool = true
    /// 月亮模式专用的超清开关（只在 AI 超清开的前提下才有意义）。
    var moonSuperResolution: Bool = false
    /// 取景框右上角的实时亮度直方图（小图，不出预览框）。
    var showHistogram: Bool = true
    /// 白色光源识别强度，五档（1 最严 … 5 超灵敏）。
    /// 档位改的是检测器的三件事：亮度门槛、允许的色度（"是不是白的"）、圆度/填充的宽严。
    /// 5 档不是标签：档 5 会把偏灰、偏暗、边缘不完整的圆光源也算进来，档 1 基本只认干净的白月。
    var moonRecognitionSensitivity: Int = 3

    /// 全默认参数 init：既能写 `CaptureTuning()`，也能按名字挑几项覆盖（预览、图库回处理、测试都在用）。
    init(exposureBias: Float = -0.3,
         manualExposureEnabled: Bool = false,
         iso: Float = 100,
         shutterSeconds: Double = 1.0 / 120.0,
         whiteBalanceKelvin: Float = 5500,
         manualWhiteBalanceEnabled: Bool = false,
         focusPosition: Float = 0.85,
         manualFocusEnabled: Bool = false,
         sharpening: Double = 0.35,
         noiseReduction: Double = 0.45,
         jpegInsteadOfHEIF: Bool = false,
         detailLevel: Double = 0.55,
         effortLevel: Double = 0.5,
         edgeSharpenLevel: Double = 0.62,
         highZoomEdgeBoost: Bool = true,
         sharpDenoiseEnabled: Bool = true,
         highZoomEISEnabled: Bool = true,
         multiFrameFusionEnabled: Bool = false,
         ultraTeleSmoothEnabled: Bool = true,
         ultraTeleSmoothLevel: Double = 0.85,
         autoRotatePhotoEnabled: Bool = true,
         nonlinearZoomEnabled: Bool = true,
         adaptiveLensEnabled: Bool = false,
         extremeStabilizationEnabled: Bool = false,
         keepAlbumCopyEnabled: Bool = true,
         realtimeSuperResEnabled: Bool = true,
         realtimeSuperResModelID: String = "",
         detailMixLevel: Double = 0.55,
         moonPhasePriority: MoonPhasePriority = .captured,
         stabilizationLevel: StabilizationLevel = .medium,
         moonClarity: MoonClarity = .ultra,
         moonGenerationMode: MoonGenerationMode = .detected,
         moonRandomWhiteBalance: Bool = false,
         moonRandomClarity: Bool = false,
         legacyStabilization: Bool = false,
         legacyAdaptiveLens: Bool = false,
         legacyNonlinearZoom: Bool = false,
         aiSuperResolutionEnabled: Bool = true,
         moonSuperResolution: Bool = false,
         showHistogram: Bool = true) {
        self.exposureBias = exposureBias
        self.manualExposureEnabled = manualExposureEnabled
        self.iso = iso
        self.shutterSeconds = shutterSeconds
        self.whiteBalanceKelvin = whiteBalanceKelvin
        self.manualWhiteBalanceEnabled = manualWhiteBalanceEnabled
        self.focusPosition = focusPosition
        self.manualFocusEnabled = manualFocusEnabled
        self.sharpening = sharpening
        self.noiseReduction = noiseReduction
        self.jpegInsteadOfHEIF = jpegInsteadOfHEIF
        self.detailLevel = detailLevel
        self.effortLevel = effortLevel
        self.edgeSharpenLevel = edgeSharpenLevel
        self.highZoomEdgeBoost = highZoomEdgeBoost
        self.sharpDenoiseEnabled = sharpDenoiseEnabled
        self.highZoomEISEnabled = highZoomEISEnabled
        self.multiFrameFusionEnabled = multiFrameFusionEnabled
        self.ultraTeleSmoothEnabled = ultraTeleSmoothEnabled
        self.ultraTeleSmoothLevel = ultraTeleSmoothLevel
        self.autoRotatePhotoEnabled = autoRotatePhotoEnabled
        self.nonlinearZoomEnabled = nonlinearZoomEnabled
        self.adaptiveLensEnabled = adaptiveLensEnabled
        self.extremeStabilizationEnabled = extremeStabilizationEnabled
        self.keepAlbumCopyEnabled = keepAlbumCopyEnabled
        self.realtimeSuperResEnabled = realtimeSuperResEnabled
        self.realtimeSuperResModelID = realtimeSuperResModelID
        self.detailMixLevel = detailMixLevel
        self.moonPhasePriority = moonPhasePriority
        self.stabilizationLevel = stabilizationLevel
        self.moonClarity = moonClarity
        self.moonGenerationMode = moonGenerationMode
        self.moonRandomWhiteBalance = moonRandomWhiteBalance
        self.moonRandomClarity = moonRandomClarity
        self.legacyStabilization = legacyStabilization
        self.legacyAdaptiveLens = legacyAdaptiveLens
        self.legacyNonlinearZoom = legacyNonlinearZoom
        self.aiSuperResolutionEnabled = aiSuperResolutionEnabled
        self.moonSuperResolution = moonSuperResolution
        self.showHistogram = showHistogram
    }
}

extension CaptureTuning {
    enum CodingKeys: String, CodingKey {
        case exposureBias, manualExposureEnabled, iso, shutterSeconds
        case whiteBalanceKelvin, manualWhiteBalanceEnabled, focusPosition, manualFocusEnabled
        case sharpening, noiseReduction, jpegInsteadOfHEIF
        case detailLevel, effortLevel, edgeSharpenLevel, highZoomEdgeBoost
        case sharpDenoiseEnabled, highZoomEISEnabled, multiFrameFusionEnabled
        case ultraTeleSmoothEnabled, ultraTeleSmoothLevel, keepAlbumCopyEnabled
        case realtimeSuperResEnabled, realtimeSuperResModelID, autoRotatePhotoEnabled
        case nonlinearZoomEnabled, adaptiveLensEnabled, extremeStabilizationEnabled, moonClarity
        case moonGenerationMode, moonRandomWhiteBalance, moonRandomClarity
        case moonRecognitionSensitivity
        case detailMixLevel, moonPhasePriority, stabilizationLevel, legacyStabilization, showHistogram
        case legacyAdaptiveLens, legacyNonlinearZoom, aiSuperResolutionEnabled, moonSuperResolution
    }

    /// 兼容旧版本落盘的设置：缺字段（比如 v2.2 新加的边缘锐化）不抛错，按默认值补齐，
    /// 这样升级安装时「记忆模式」里其他参数不会被一起清掉。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let base = CaptureTuning()
        func number(_ key: CodingKeys, _ fallback: Double) -> Double {
            ((try? container.decodeIfPresent(Double.self, forKey: key)) ?? nil) ?? fallback
        }
        func float(_ key: CodingKeys, _ fallback: Float) -> Float {
            ((try? container.decodeIfPresent(Float.self, forKey: key)) ?? nil) ?? fallback
        }
        func flag(_ key: CodingKeys, _ fallback: Bool) -> Bool {
            ((try? container.decodeIfPresent(Bool.self, forKey: key)) ?? nil) ?? fallback
        }
        self = CaptureTuning()
        exposureBias = float(.exposureBias, base.exposureBias)
        manualExposureEnabled = flag(.manualExposureEnabled, base.manualExposureEnabled)
        iso = float(.iso, base.iso)
        shutterSeconds = number(.shutterSeconds, base.shutterSeconds)
        whiteBalanceKelvin = float(.whiteBalanceKelvin, base.whiteBalanceKelvin)
        manualWhiteBalanceEnabled = flag(.manualWhiteBalanceEnabled, base.manualWhiteBalanceEnabled)
        focusPosition = float(.focusPosition, base.focusPosition)
        manualFocusEnabled = flag(.manualFocusEnabled, base.manualFocusEnabled)
        sharpening = number(.sharpening, base.sharpening)
        noiseReduction = number(.noiseReduction, base.noiseReduction)
        jpegInsteadOfHEIF = flag(.jpegInsteadOfHEIF, base.jpegInsteadOfHEIF)
        detailLevel = number(.detailLevel, base.detailLevel)
        effortLevel = number(.effortLevel, base.effortLevel)
        edgeSharpenLevel = number(.edgeSharpenLevel, base.edgeSharpenLevel)
        highZoomEdgeBoost = flag(.highZoomEdgeBoost, base.highZoomEdgeBoost)
        sharpDenoiseEnabled = flag(.sharpDenoiseEnabled, base.sharpDenoiseEnabled)
        highZoomEISEnabled = flag(.highZoomEISEnabled, base.highZoomEISEnabled)
        multiFrameFusionEnabled = flag(.multiFrameFusionEnabled, base.multiFrameFusionEnabled)
        ultraTeleSmoothEnabled = flag(.ultraTeleSmoothEnabled, base.ultraTeleSmoothEnabled)
        ultraTeleSmoothLevel = number(.ultraTeleSmoothLevel, base.ultraTeleSmoothLevel)
        autoRotatePhotoEnabled = flag(.autoRotatePhotoEnabled, base.autoRotatePhotoEnabled)
        extremeStabilizationEnabled = flag(.extremeStabilizationEnabled, base.extremeStabilizationEnabled)
        nonlinearZoomEnabled = flag(.nonlinearZoomEnabled, base.nonlinearZoomEnabled)
        adaptiveLensEnabled = flag(.adaptiveLensEnabled, base.adaptiveLensEnabled)
        keepAlbumCopyEnabled = flag(.keepAlbumCopyEnabled, base.keepAlbumCopyEnabled)
        realtimeSuperResEnabled = flag(.realtimeSuperResEnabled, base.realtimeSuperResEnabled)
        realtimeSuperResModelID = (try? container.decodeIfPresent(String.self,
                                                                  forKey: .realtimeSuperResModelID))
            ?? base.realtimeSuperResModelID
        detailMixLevel = number(.detailMixLevel, base.detailMixLevel)
        let priorityRaw = (try? container.decodeIfPresent(String.self, forKey: .moonPhasePriority)) ?? nil
        moonPhasePriority = priorityRaw.flatMap(MoonPhasePriority.init(rawValue:)) ?? base.moonPhasePriority
        let levelRaw = (try? container.decodeIfPresent(Int.self, forKey: .stabilizationLevel)) ?? nil
        stabilizationLevel = levelRaw.flatMap(StabilizationLevel.init(rawValue:)) ?? base.stabilizationLevel
        legacyStabilization = flag(.legacyStabilization, base.legacyStabilization)
        legacyAdaptiveLens = flag(.legacyAdaptiveLens, base.legacyAdaptiveLens)
        legacyNonlinearZoom = flag(.legacyNonlinearZoom, base.legacyNonlinearZoom)
        aiSuperResolutionEnabled = flag(.aiSuperResolutionEnabled, base.aiSuperResolutionEnabled)
        moonSuperResolution = flag(.moonSuperResolution, base.moonSuperResolution)
        showHistogram = flag(.showHistogram, base.showHistogram)
        let clarityRaw = (try? container.decodeIfPresent(String.self, forKey: .moonClarity)) ?? nil
        moonClarity = clarityRaw.flatMap(MoonClarity.init(rawValue:)) ?? base.moonClarity
        let generationRaw = (try? container.decodeIfPresent(String.self, forKey: .moonGenerationMode)) ?? nil
        moonGenerationMode = generationRaw.flatMap(MoonGenerationMode.init(rawValue:)) ?? base.moonGenerationMode
        moonRandomWhiteBalance = flag(.moonRandomWhiteBalance, base.moonRandomWhiteBalance)
        moonRandomClarity = flag(.moonRandomClarity, base.moonRandomClarity)
        let sensitivity = (try? container.decodeIfPresent(Int.self, forKey: .moonRecognitionSensitivity)) ?? nil
        moonRecognitionSensitivity = min(5, max(1, sensitivity ?? base.moonRecognitionSensitivity))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(exposureBias, forKey: .exposureBias)
        try container.encode(manualExposureEnabled, forKey: .manualExposureEnabled)
        try container.encode(iso, forKey: .iso)
        try container.encode(shutterSeconds, forKey: .shutterSeconds)
        try container.encode(whiteBalanceKelvin, forKey: .whiteBalanceKelvin)
        try container.encode(manualWhiteBalanceEnabled, forKey: .manualWhiteBalanceEnabled)
        try container.encode(focusPosition, forKey: .focusPosition)
        try container.encode(manualFocusEnabled, forKey: .manualFocusEnabled)
        try container.encode(sharpening, forKey: .sharpening)
        try container.encode(noiseReduction, forKey: .noiseReduction)
        try container.encode(jpegInsteadOfHEIF, forKey: .jpegInsteadOfHEIF)
        try container.encode(detailLevel, forKey: .detailLevel)
        try container.encode(effortLevel, forKey: .effortLevel)
        try container.encode(edgeSharpenLevel, forKey: .edgeSharpenLevel)
        try container.encode(highZoomEdgeBoost, forKey: .highZoomEdgeBoost)
        try container.encode(sharpDenoiseEnabled, forKey: .sharpDenoiseEnabled)
        try container.encode(highZoomEISEnabled, forKey: .highZoomEISEnabled)
        try container.encode(multiFrameFusionEnabled, forKey: .multiFrameFusionEnabled)
        try container.encode(ultraTeleSmoothEnabled, forKey: .ultraTeleSmoothEnabled)
        try container.encode(ultraTeleSmoothLevel, forKey: .ultraTeleSmoothLevel)
        try container.encode(autoRotatePhotoEnabled, forKey: .autoRotatePhotoEnabled)
        try container.encode(extremeStabilizationEnabled, forKey: .extremeStabilizationEnabled)
        try container.encode(nonlinearZoomEnabled, forKey: .nonlinearZoomEnabled)
        try container.encode(adaptiveLensEnabled, forKey: .adaptiveLensEnabled)
        try container.encode(keepAlbumCopyEnabled, forKey: .keepAlbumCopyEnabled)
        try container.encode(realtimeSuperResEnabled, forKey: .realtimeSuperResEnabled)
        try container.encode(realtimeSuperResModelID, forKey: .realtimeSuperResModelID)
        try container.encode(detailMixLevel, forKey: .detailMixLevel)
        try container.encode(moonPhasePriority.rawValue, forKey: .moonPhasePriority)
        try container.encode(stabilizationLevel.rawValue, forKey: .stabilizationLevel)
        try container.encode(moonClarity.rawValue, forKey: .moonClarity)
        try container.encode(legacyStabilization, forKey: .legacyStabilization)
        try container.encode(legacyAdaptiveLens, forKey: .legacyAdaptiveLens)
        try container.encode(legacyNonlinearZoom, forKey: .legacyNonlinearZoom)
        try container.encode(aiSuperResolutionEnabled, forKey: .aiSuperResolutionEnabled)
        try container.encode(moonSuperResolution, forKey: .moonSuperResolution)
        try container.encode(showHistogram, forKey: .showHistogram)
        try container.encode(moonGenerationMode.rawValue, forKey: .moonGenerationMode)
        try container.encode(moonRandomWhiteBalance, forKey: .moonRandomWhiteBalance)
        try container.encode(moonRandomClarity, forKey: .moonRandomClarity)
        try container.encode(moonRecognitionSensitivity, forKey: .moonRecognitionSensitivity)
    }
}

/// 由两个滑块推导出的真实处理参数。纯值类型，便于单元测试。
struct ProcessingEffort: Equatable {
    /// 分块重叠像素，越大接缝越少、越慢。
    let overlap: Int
    /// 工作画布预算系数（乘在 12MP 上限上）。
    let budgetScale: Double
    /// 后处理锐化强度 0–1。
    let sharpenGain: Double
    /// 是否做第二段细节增强（大半径 + 小半径双级 unsharp）。
    let dualStageSharpen: Bool
    /// 高倍率下是否额外做一次边缘保持放大（Lanczos + 局部对比）。
    let highZoomPolish: Bool
    /// 细节回注强度 0–1：把真实低分辨率像素按这个比例混回超分结果。
    /// 这是压涂抹感的关键一步——GAN 模型在数字变焦的糊输入上会生成蜡质纹理，
    /// 混入真实像素能保住颗粒与边缘，代价是不那么"魔法锐"。
    var detailMix: Double = 0.18
    /// 30× 以上的平滑档：这一档输入本身已经糊到没有真实高频，任何小半径锐化都会在
    /// 窗框、栏杆、头盔这种高对比边上留白边（用户说的"边缘抗拒"）。
    /// 标记出来后，引擎收尾阶段整段跳过 unsharp、细节回注与对比度提升，只保留模型输出。
    var ultraTeleSmooth: Bool = false
    /// 显示倍率：收尾阶段据此决定"还能不能做小半径锐化"。
    /// 10× 以上的输入已经没有真实高频，任何 unsharp 都会在窗框、栏杆这类高对比边上
    /// 刷出一圈白边 + 双轮廓（用户说的"边缘抗拒"），所以这一档整段不做收尾锐化、
    /// 也不再把放大后的低分辨率像素混回边缘。
    var zoom: Double = 1

    static func make(tuning: CaptureTuning, displayZoom: CGFloat) -> ProcessingEffort {
        let detail = max(0, min(1, tuning.detailLevel))
        let effort = max(0, min(1, tuning.effortLevel))
        let edge = max(0, min(1, tuning.edgeSharpenLevel))
        let overlap = Int((6 + detail * 18 + effort * 6).rounded())
        let budgetScale = 0.65 + effort * 0.75
        // v2.2：超长焦不再压低锐化，而是"先降噪、再出棱角、最后超分"。
        // 边缘强度单独一条滑杆，高倍率再叠一档加强，但半径始终很小，避免大半径光晕把边缘泡软。
        let boost = tuning.highZoomEdgeBoost && displayZoom >= 5 ? 1.12 : 1
        // v20.0：锐化口径回到 V2.1 —— (0.18 + 精细度 × 0.62)，5× 以上乘 0.72 压一档。
        // 边缘强度滑杆保留，但以 0.62 为"零位"：默认不动，往右加、往左减。
        let edgeDelta = (edge - 0.62) * 0.5
        let gain = (0.18 + detail * 0.62) * (displayZoom >= 5 ? 0.72 : 1) * (1 + edgeDelta) * boost
        // 细节回注：滑杆是主体，倍率只保证一个"高倍率至少这么多"的下限。
        // v2.3 的回注是边缘掩膜式的（平坦区完全不混），所以上限可以放到 0.9 而不糊。
        let mixBase = max(0, min(1, tuning.detailMixLevel))
        let mixFloor = displayZoom >= 10 ? 0.34 : (displayZoom >= 5 ? 0.28 : 0.16)
        // V2.1 的回注是固定 16% / 28% / 34%；滑杆 0.55 就是这三个基准值，
        // 往右最多再抬 0.5 倍，不会像之前那样直接冲到 0.5 把模型纹理全盖掉。
        let mixValue = mixFloor + (mixBase - 0.55) * 0.5
        return ProcessingEffort(
            overlap: max(4, min(32, overlap)),
            budgetScale: budgetScale,
            // 上限抬到 0.9：用户明确要"锐化拉、有棱有角"。仍留 0.1 的余量给收尾锐化，
            // 避免两层锐化叠满把边缘推出白边。
            sharpenGain: min(0.9, max(0.05, gain)),
            dualStageSharpen: detail > 0.55 && displayZoom < 5,
            highZoomPolish: displayZoom >= 30,
            detailMix: min(0.9, max(0.10, mixValue)),
            zoom: Double(displayZoom))
    }

    var summaryLine: String {
        String(format: "重叠 %dpx · 画布 ×%.2f · 边缘锐化 %d%% · 细节回注 %d%%%@",
               overlap, budgetScale, Int(sharpenGain * 100), Int(detailMix * 100),
               highZoomPolish ? " · 高倍率精修" : "")
    }

    /// 把模型条目的预设叠到用户滑杆推导出的参数上：预设是下限/上限，滑杆仍能在其基础上加减。
    /// v2.2 起「精细预设」不再关掉边缘锐化，只调分块密度与细节回注强度——关掉锐化正是糊的来源。
    func adjusted(for preset: EffortPreset) -> ProcessingEffort {
        // 平滑档不能套 0.35 的下限：那一档的锐化本来就是刻意压到 0.15 的，
        // 被预设抬回 0.35 会把刚抹掉的颗粒重新描出来。
        let flooredGain = ultraTeleSmooth
            ? min(0.92, sharpenGain + preset.sharpenOffset * 0.5)
            : min(0.92, max(0.35, sharpenGain + preset.sharpenOffset))
        return ProcessingEffort(
            overlap: min(32, max(4, Int((Double(overlap) * preset.overlapMultiplier).rounded()))),
            budgetScale: budgetScale * preset.budgetMultiplier,
            sharpenGain: flooredGain,
            dualStageSharpen: dualStageSharpen,
            highZoomPolish: highZoomPolish,
            detailMix: detailMix,
            ultraTeleSmooth: ultraTeleSmooth,
            zoom: zoom)
    }
}

/// 物理镜头。iPhone 16 Pro Max 的后置三摄：0.5× 超广角、1× 主摄、5× 长焦。
///
/// 变焦不再交给虚拟多摄的自动切换：0.5–0.9× 只用超广角，1–4.9× 只用主摄，
/// 5× 以上只用长焦。锁定哪颗就只让那颗出图，不做后处理裁切、不自动换镜头。
/// 这是 5× 卡死的正面解法：虚拟多摄在交接点上切传感器是 session 级重配置，
/// 拖动时每帧经过就会把主线程和 session 队列一起拖死。
enum ZoomLens: Int, CaseIterable, Equatable {
    case ultraWide = 0
    case wide
    case tele

    /// 该镜头在显示倍率坐标系里的基准倍率。
    var displayBase: CGFloat {
        switch self {
        case .ultraWide: return 0.5
        case .wide: return 1
        case .tele: return 5
        }
    }

    var title: String {
        switch self {
        case .ultraWide: return "超广角"
        case .wide: return "主摄"
        case .tele: return "长焦"
        }
    }

    /// 0.5–0.9× → 超广角；1–4.9× → 主摄；5× 及以上 → 长焦。
    static func lens(forDisplay display: CGFloat) -> ZoomLens {
        if display < 0.95 { return .ultraWide }
        if display < 4.95 { return .wide }
        return .tele
    }
}

/// 虚拟多摄的显示倍率换算（纯数学，便于单元测试）。
///
/// AVFoundation 的虚拟多摄以最广的 constituent 当 `videoZoomFactor` 的 1.0，
/// 所以"显示 1×"对应 `virtualDeviceSwitchOverVideoZoomFactors` 的第一个切换点（通常 2.0）。
/// 不做换算就会出现：0.5× 被设备下限顶回 1.0（0.5 档没用）、1× 落在超广角的 2× 上
/// （1 档显示成 0.5 的镜头和视野）。
enum VirtualZoomMath {
    /// 设备没报切换点时按三摄/双宽的常规值兜底。
    static let defaultBase: CGFloat = 2

    /// 显示倍率 → 这台虚拟设备要写的 videoZoomFactor（已按设备上下限收拢）。
    static func factor(forDisplay display: CGFloat, base: CGFloat, floor: CGFloat, cap: CGFloat) -> CGFloat {
        let safeBase = base > 0.1 ? base : defaultBase
        let wanted = max(0.1, display) * safeBase
        let low = max(0.1, floor)
        let high = max(low, cap)
        return min(high, max(low, wanted))
    }

    /// videoZoomFactor → 实际交付的显示倍率（用于算还差多少交给软件裁切）。
    static func display(forFactor factor: CGFloat, base: CGFloat) -> CGFloat {
        let safeBase = base > 0.1 ? base : defaultBase
        return max(0.01, factor / safeBase)
    }

    /// 还差多少倍要交给软件裁切 + 超分。
    static func extraCrop(requested: CGFloat, deliveredDisplay: CGFloat) -> CGFloat {
        max(1, requested / max(0.01, deliveredDisplay))
    }
}

struct CameraZoomPlan: Equatable {
    /// 这次用哪颗物理镜头出图。
    let lens: ZoomLens
    /// 该镜头内部的设备变焦倍数（1.0 即这颗镜头的光学视野）。
    let nativeFactor: CGFloat
    /// 后处理软件裁切倍数。锁定镜头方案下恒为 1，画面不再被二次裁切放大。
    let extraCrop: CGFloat
}

enum CameraZoomMapping {
    /// 镜头方案：任一平滑开关打开就需要虚拟多摄像（整机重挂设备），
    /// 两个都关就只连物理镜头、按倍率分段锁定。
    static func usesVirtualCamera(nonlinear: Bool, adaptive: Bool, legacyNonlinear: Bool = false) -> Bool {
        // v12.1：回到虚拟多摄（builtInTripleCamera / dualWide）。
        //
        // 上一版为了"严格一一对应"改成三颗物理镜头，代价是每次换 input 都要
        // removeInput + addInput，真机上是 100–300ms 的断流——用户看到的就是
        // "每次切换镜头都短暂黑屏"。断流是物理方案的结构性代价，遮罩掩盖不了。
        //
        // 虚拟多摄的镜头交接发生在 AVFoundation 内部同一条管线里，帧不断、不黑屏，
        // 而且倍率连续、过渡自然。它原来的两个毛病现在都有确定解法：
        // ① 基准不再猜：起流后把 videoZoomFactor 设 1.0、读 activePrimaryConstituentDevice
        //    的真实 deviceType，反推 1.0 究竟落在超广角还是主摄（见 virtualDisplayBase）。
        // ② 触顶不停住：display×base 撞上 maxAvailableVideoZoomFactor 之后，差额交给
        //    预览层放大与成片裁切继续推，读数与画面都不会卡在同一条焦段。
        // v20.0：非线性变焦这个开关**真的控制设备方案**，不再是"恒接虚拟多摄"。
        //
        // - 打开：整段接虚拟多摄，镜头在系统内部交接，0.5×–300× 连续、不断流；
        // - 关闭：退出虚拟多摄，按倍率直接切物理镜头（用户要的就是"直接切镜头"）。
        //   跨 1× / 5× 会有一次会话重配，用冻结帧遮住，不再是一段黑屏。
        //
        // 实验性「旧版非线性变焦」也走物理直切，是同一套实现。
        if legacyNonlinear { return false }
        // v20.1：只看「非线性变焦」主开关，不再让自适应镜头偷偷把虚拟多摄拉回来。
        //
        // 之前的 `nonlinear || adaptive` 就是用户说的"关闭非线性变焦之后还是非线性"：
        // 只要自适应还开着，session 里挂的就仍是虚拟设备，读数连续、镜头内部交接，
        // 观感与非线性完全一样。现在：
        //   非线性开 → 虚拟多摄（连续、不断流）；
        //   非线性关 → 物理镜头，按倍率直接调用当前焦段对应的那一颗，绝不接虚拟设备。
        // 自适应镜头此时只决定"该焦段对应哪一颗"（含远景/贴脸的三档矩阵），
        // 关掉就退成纯倍率分段。
        // v20.2：回退 v20.0 的设备方案——**默认恒接虚拟多摄**，只有实验性
        // 「旧版非线性变焦」才退出。用户实测"关掉非线性就改物理直切"之后，
        // 跨 1× / 5× 的那次会话重配又变成了黑屏/卡顿，这一版按他的要求回退：
        // 主开关只表示"连续推近 vs 分段"，不再决定底层挂哪颗设备。
        _ = adaptive
        _ = nonlinear
        return !legacyNonlinear
    }

    /// 自适应镜头：按对焦位置分三档决定镜头归属（纯函数，便于核验）。
    ///
    /// v11.0 修掉了一个实测很刺眼的问题：旧矩阵在近距离直接返回超广角，
    /// 于是 0.5× 到 300× 全长在同一颗超广角上——用户看到的就是「0.5× 没用、1× 变成 0.5 的镜头和倍数」。
    /// 现在三颗镜头全部正常参与，0.5× 恒是超广角视野、1× 恒是主摄、5× 及以上才谈长焦：
    ///
    /// - 0.5–0.6×：恒用超广角（0.5× 是它的光学底座，任何距离都不该被偷换）。
    /// - 近（`focus > 0.72`，贴脸）：0.65–0.9× 超广角，1× 以上主摄——长焦贴脸合不上焦，交给主摄数字变焦。
    /// - 常规（0.30…0.72）：0.65–0.9× 超广角，1–4.9× 主摄，5× 以上长焦。
    /// - 远（`focus < 0.30`）：0.65–0.9× 长焦（远景倾斜），1–4.9× 主摄，5× 以上长焦。
    ///
    /// 缺镜头时不假装有：逐条回退到固定分段。
    static func adaptiveLens(display: CGFloat,
                             focus: Float,
                             hasUltraWide: Bool,
                             hasWide: Bool,
                             hasTele: Bool) -> ZoomLens {
        if display < 0.65, hasUltraWide { return .ultraWide }
        if focus > 0.72 {
            // 近距离：0.5× 以外全部交给主摄，绝不让 1× 及以上落在超广角上。
            if display < 1, hasUltraWide { return .ultraWide }
            if hasWide { return .wide }
            if hasUltraWide { return .ultraWide }
            return hasTele ? .tele : .wide
        }
        if focus < 0.30 {
            // 远景：0.65–0.9× 用长焦（拉近构图），1× 起回到分段。
            if display < 1, hasTele { return .tele }
            if display < telephotoDisplayZoom, hasWide { return .wide }
            if hasTele { return .tele }
            if hasWide { return .wide }
        }
        if display < 1, hasUltraWide { return .ultraWide }
        if display < telephotoDisplayZoom, hasWide { return .wide }
        if hasTele { return .tele }
        if hasWide { return .wide }
        return ZoomLens.lens(forDisplay: display)
    }

    static let maximumDisplayZoom: CGFloat = 300

    static let telephotoDisplayZoom: CGFloat = 5
    /// 月亮模式的可变范围：5× 长焦光学底座，之后靠这颗长焦的数字变焦，上限 200×。
    static let moonMaximumDisplayZoom: CGFloat = 200
    /// 超级微距只用超广角：0.5× 是它的光学底座，往上全部是这颗超广角的数字变焦，上限 60×。
    static let macroMaximumDisplayZoom: CGFloat = 60

    static func deviceUnit(ultraWideIsBase: Bool) -> CGFloat {
        ultraWideIsBase ? 2 : 1
    }

    static func nearestNativeZoom(to requested: CGFloat) -> CGFloat {
        let stops = CaptureMode.superPixel.zoomStops
        return stops.min { abs(log($0 / requested)) < abs(log($1 / requested)) } ?? 1
    }

    /// 按显示倍率决定用哪颗物理镜头，以及这颗镜头内部要多少设备变焦。
    /// `deviceUnit` 只为兼容旧调用保留，锁定镜头方案不再依赖虚拟设备基准。
    static func plan(requested: CGFloat, mode: CaptureMode, maximumNative: CGFloat, deviceUnit: CGFloat = 2) -> CameraZoomPlan {
        let maximum = max(0.5, maximumNative)
        let clamped = min(maximumDisplayZoom, max(0.5, requested))
        let display: CGFloat
        switch mode {
        case .moon: display = min(moonMaximumDisplayZoom, max(telephotoDisplayZoom, clamped))
        case .superPixel: display = nearestNativeZoom(to: clamped)
        case .macro: display = min(macroMaximumDisplayZoom, max(ZoomLens.ultraWide.displayBase, clamped))
        case .photo: display = clamped
        }
        // 月亮锁长焦，超级微距锁超广角，其余按区间锁定对应物理镜头。
        let lens: ZoomLens
        switch mode {
        case .moon: lens = .tele
        case .macro: lens = .ultraWide
        default: lens = ZoomLens.lens(forDisplay: display)
        }
        let native = min(maximum, max(0.5, display / lens.displayBase))
        // 触顶后的差额交给软件裁切（预览放大 + 成片裁切）：这就是"滑到 30×/50× 不再停住"的来源。
        // 设备还能覆盖就不裁切（extraCrop 恒 1），保证 5–25× 全在长焦的光学+数字变焦里完成。
        let delivered = max(0.01, native * lens.displayBase)
        let extra = max(1, display / delivered)
        return CameraZoomPlan(lens: lens, nativeFactor: native, extraCrop: extra)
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
    /// 月面形状以「实拍识别」还是「当日天文月相」为准。
    var moonPhasePriority: MoonPhasePriority = .captured
    var frameCount: Int = 1
    var sourceMetadata: [String: Any] = [:]
    /// 按快门那一刻的输出连接旋转角（0 / 90 / 180 / 270）。90 / 270 表示竖拍、
    /// 0 / 180 表示横拍；后处理用它兜底确认"画幅和持机方向一致"，
    /// 免得系统连接没吃下角度时又存成竖图。
    var captureAngle: Int = 90
    /// 极致防抖：快门瞬间的残余抖动（归一化到画面宽高），后处理按它反向平移对齐。
    var motionCorrection: CGPoint = .zero
    /// 配套的反向微旋角（弧度）。
    var motionRoll: Double = 0
    /// 这张照片用的 5× 以上手持防抖档位，写进 EXIF 便于回查。
    var stabilizationLevel: StabilizationLevel = .normal
}

enum GalleryEnhancement: String, CaseIterable, Identifiable {
    case reflection = "消除反光"
    case resuper = "AI 二次超清"
    case macro = "微距增强"
    case night = "夜景增强"
    case glare = "消除眩光"
    case ghost = "消除鬼影"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .reflection: return "circle.lefthalf.filled"
        case .resuper: return "wand.and.stars"
        case .macro: return "camera.macro"
        case .night: return "moon.stars.fill"
        case .glare: return "sun.max.trianglebadge.exclamationmark"
        case .ghost: return "square.on.square.dashed"
        }
    }
    /// 这三种是"自动识别 + 抑制"的算法/网络混合管线，界面里如实标注，不冒充端到端生成模型。
    var isDetectAndSuppress: Bool {
        switch self {
        case .night, .glare, .ghost: return true
        default: return false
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

    /// 夜景 / 眩光 / 鬼影：先自动识别问题区域（暗部、镜面高光、低对比重复轮廓），
    /// 再按强度抑制；这里给的是强度档位，不是十个训练网络，界面文案也按"自动识别"标注。
    private static func strengthPresets(_ prefix: String, base: String) -> [GalleryOption] {
        let levels: [(String, Int)] = [("极轻", 1), ("轻", 2), ("标准", 4), ("强", 7), ("极限", 10)]
        return levels.map { name, value in
            GalleryOption(
                id: "\(prefix)-\(value)",
                name: "\(base) · \(name)",
                detail: value,
                speed: max(1, 6 - value / 2),
                isAlgorithmic: true,
                note: value >= 7 ? "强力抑制，可能压掉一点真实细节" : "保留原始质感优先"
            )
        }
    }

    static let night: [GalleryOption] = strengthPresets("night", base: "夜景增强")
    static let glare: [GalleryOption] = strengthPresets("glare", base: "眩光抑制")
    static let ghost: [GalleryOption] = strengthPresets("ghost", base: "鬼影抑制")

    static func options(for enhancement: GalleryEnhancement) -> [GalleryOption] {
        switch enhancement {
        case .reflection: return reflection
        case .resuper: return resuper
        case .macro: return macro
        case .night: return night
        case .glare: return glare
        case .ghost: return ghost
        }
    }
}
