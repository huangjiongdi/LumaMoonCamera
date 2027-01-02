import Foundation
import CoreGraphics

/// 变焦插值的纯数学：拖动时的目标倍率与已经落进设备的值之间按预览帧率等比例收拢。
///
/// 之前是「16ms 合并窗口 + 直接把目标值写进设备」：写入时刻和 30fps 的预览帧对不齐，
/// 于是有的预览帧跨了两步变焦、下一帧一步都不动，观感就是一卡一抽。
/// 现在推进频率跟着预览帧率走，每帧推进剩余差值的固定比例，画面每帧的变化量才均匀。
enum ZoomInterpolation {
    /// 时间常数：约 55ms 收拢到目标。60fps 下每帧推进约 27%，跟手且连续；
    /// 90ms 时手感偏"追不上"，120ms 以上每帧变化过大反而发跳。
    static let timeConstant: TimeInterval = 0.055
    /// 镜头交接 / 大跳变的过渡时长：30fps 恰好 15 帧、60fps 恰好 30 帧，
    /// 两端都落在用户要求的"15–30 帧过渡"里。
    static let handoffDuration: TimeInterval = 0.50

    /// 过渡时长在给定预览帧率下覆盖多少帧（用于自检与测试）。
    static func handoffFrames(maxFrameRate: Double) -> Int {
        Int((handoffDuration * (maxFrameRate >= 55 ? 60 : 30)).rounded())
    }

    /// 认为已经到位的阈值（显示倍率单位）。
    static let settleEpsilon: CGFloat = 0.0015

    /// 预览帧率对应的推进间隔：60fps 格式每 1/60 秒推一次，30fps 格式每 1/30 秒推一次。
    static func frameInterval(maxFrameRate: Double) -> TimeInterval {
        maxFrameRate >= 55 ? 1.0 / 60.0 : 1.0 / 30.0
    }

    /// 走一步。返回推进后的值与是否已经到位。
    static func step(from current: CGFloat, to target: CGFloat, interval: TimeInterval) -> (value: CGFloat, settled: Bool) {
        let alpha = CGFloat(1 - exp(-max(0.0005, interval) / timeConstant))
        let next = current + (target - current) * alpha
        if abs(target - next) < settleEpsilon { return (target, true) }
        return (next, false)
    }
}
