import CoreGraphics
import Foundation

/// 一次变焦决策的结果。
struct ZoomBandPlan: Equatable {
    /// 要写进 `device.videoZoomFactor` 的值；nil 表示这次完全不碰设备。
    let deviceWrite: CGFloat?
    /// 预览层额外放大的倍数，1 表示不需要补。
    let previewScale: CGFloat
    /// 目标是否已经跨到另一颗物理镜头所在的区段。
    let crossesSegment: Bool
}

/// 虚拟多摄的倍率分段。
///
/// `AVCaptureDevice.virtualDeviceSwitchOverVideoZoomFactors` 给出真实存在的镜头交接点
/// （设备倍率）。每一段对应一颗物理镜头，段与段之间就是 5× 这种 switch-over 点。
///
/// 5× 卡死的机制：拖动时每一帧都往 `videoZoomFactor` 写一个跨越交接点的值，虚拟多摄
/// 内部就要反复拆装 pipeline，session 忙不过来，主线程上等 session 的 UI 刷新一起被拖死。
/// 所以拖动阶段只在"当前已就位的那一段"里写设备倍率，跨段一律推迟到手指抬起，
/// 一次拖动最多触发一次镜头切换。这不是靠调参规避，而是从写入逻辑上不让它发生。
struct ZoomBands {
    /// 真实交接点，设备倍率升序。
    let switchOvers: [CGFloat]
    /// 1.0 设备倍率对应的显示倍率（虚拟多摄是否以超广角打头）。
    let unit: CGFloat

    /// 切换点两侧的保护带：落在 ±band 内的写入直接视为跨段。
    static let band: CGFloat = 0.08

    init(switchOvers: [CGFloat], unit: CGFloat) {
        self.switchOvers = switchOvers.filter { $0.isFinite && $0 > 0 }.sorted()
        self.unit = max(0.5, unit)
    }

    /// 每段的显示倍率下界，首段是 0。
    var displayBoundaries: [CGFloat] {
        ([0] + switchOvers.map { $0 / unit }).map { max(0, $0) }
    }

    /// 显示倍率落在第几段。段号越大越靠长焦端。
    func segmentIndex(forDisplay display: CGFloat) -> Int {
        let points = displayBoundaries
        var index = 0
        for (offset, boundary) in points.enumerated() where display >= boundary * (1 + Self.band) {
            index = offset
        }
        return index
    }

    func isCrossing(fromDisplay: CGFloat, toDisplay: CGFloat) -> Bool {
        segmentIndex(forDisplay: fromDisplay) != segmentIndex(forDisplay: toDisplay)
    }

    /// 决策入口。
    /// - Parameters:
    ///   - targetDisplay: 手指要到的显示倍率。
    ///   - currentDevice: 设备当前 `videoZoomFactor`。
    ///   - isDragging: 是否还在拖动。
    func plan(targetDisplay: CGFloat, currentDevice: CGFloat, isDragging: Bool) -> ZoomBandPlan {
        let target = max(0.01, targetDisplay)
        let currentDisplay = max(0.01, currentDevice / unit)
        let crosses = isCrossing(fromDisplay: currentDisplay, toDisplay: target)

        if !isDragging || !crosses {
            // 松手：一次性落到目标，镜头该切就切一次。
            // 拖动中且同一段：正常跟随，画面和手指一致。
            return ZoomBandPlan(deviceWrite: target * unit, previewScale: 1, crossesSegment: crosses)
        }

        // 拖动中且跨段：设备保持不动，靠预览放大补差，最多补到 2×。
        // 超过 2× 画面会明显变糊，所以读到 2× 就不再放大，等松手落设备。
        let scale = min(2, max(1, target / currentDisplay))
        return ZoomBandPlan(deviceWrite: nil, previewScale: scale, crossesSegment: true)
    }
}
