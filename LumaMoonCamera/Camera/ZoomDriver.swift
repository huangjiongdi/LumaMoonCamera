import Foundation
import QuartzCore
import SwiftUI

/// 变焦交互的显示通道，刻意与 SwiftUI 的状态图脱钩。
///
/// 5× 卡死的真正原因是：拖动时每一帧都写 `CameraController.displayZoom`（@Published），
/// 整个 `CameraRootView` 包括取景框、九宫格、状态行、轮盘全部重建一次，主线程被 SwiftUI
/// 的 diff + UIViewRepresentable 更新吃掉，只剩系统自己渲染的取景框还在动。
///
/// 现在拖动过程里唯一的 SwiftUI 更新是这里的读数文本（10Hz 节流、且只在字符串真的变化时发布），
/// 而且只有 `ZoomCapsuleView` 订阅它，重建范围被压到一个小视图上。
final class ZoomDriver: ObservableObject {
    @Published private(set) var readout = "1.0×"
    @Published private(set) var isExpanded = false

    private var lastReadoutTime: CFTimeInterval = 0

    func updateReadout(_ value: CGFloat) {
        let now = CACurrentMediaTime()
        guard now - lastReadoutTime >= 0.1 else { return }
        lastReadoutTime = now
        let text = ZoomDriver.format(value)
        if text != readout { readout = text }
    }

    func forceReadout(_ value: CGFloat) {
        let text = ZoomDriver.format(value)
        if text != readout { readout = text }
    }

    func setExpanded(_ expanded: Bool) {
        if isExpanded != expanded { isExpanded = expanded }
    }

    static func format(_ value: CGFloat) -> String {
        value < 10 ? String(format: "%.1f×", value) : String(format: "%.0f×", value)
    }
}
