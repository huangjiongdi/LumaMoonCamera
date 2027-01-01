import SwiftUI

/// 变焦胶囊：按住展开半圆轮盘，拖动滑弧线，松手收起。
///
/// 这个视图是整条变焦链路里唯一会随拖动刷新的 SwiftUI 节点。倍率读数走 `ZoomDriver`
/// （10Hz 节流、只在字符串变化时发布），相机状态一律通过闭包直接交给 controller，
/// 拖动过程不写任何 @Published，所以整棵拍摄界面在拖动里一次都不重建。
struct ZoomCapsuleView: View {
    @ObservedObject var driver: ZoomDriver
    let minimum: CGFloat
    let maximum: CGFloat
    let isExpanded: Bool
    let readBase: () -> CGFloat
    let onExpand: (Bool) -> Void
    /// 长按拖动期间为 true：轮盘只负责显示，不接受手势。
    var onHoldActive: (Bool) -> Void = { _ in }
    let onDrag: (CGFloat) -> Void
    let onCommit: (CGFloat) -> Void

    @State private var expandedByHold = false
    @State private var holdStartZoom: CGFloat?

    private var span: CGFloat { max(0.01, maximum / max(0.01, minimum)) }

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            ZStack {
                Capsule()
                    .fill(Color.black.opacity(0.55))
                    .overlay(Capsule().stroke(Color.white.opacity(expandedByHold ? 0.42 : 0.22), lineWidth: 1))
                HStack(spacing: 6) {
                    Text(driver.readout)
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text(expandedByHold ? "左右滑动变焦" : "按住左右滑动 · 轻点开轮盘")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.62))
                }
                .foregroundStyle(.white)
            }
            .contentShape(Capsule())
            .gesture(
                LongPressGesture(minimumDuration: 0.16, maximumDistance: 16)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .onChanged { value in
                        switch value {
                        case .first(true):
                            guard !expandedByHold else { return }
                            expandedByHold = true
                            holdStartZoom = readBase()
                            driver.forceReadout(readBase())
                            // 长按：轮盘只显示当前倍率，变焦靠左右滑动。
                            onExpand(true)
                            onHoldActive(true)
                        case .second(true, let drag):
                            guard let drag else { return }
                            if !expandedByHold {
                                expandedByHold = true
                                holdStartZoom = readBase()
                                onExpand(true)
                                onHoldActive(true)
                            }
                            // 竖拿手机时手指在快门上方左右滑动：位移走对数比例，
                            // 滑过半屏就是一整个 0.5×–300× 的行程。
                            let base = holdStartZoom ?? readBase()
                            let ratio = Double(base / minimum)
                            let total = Double(span)
                            let fractionSpan = total > 1 ? min(1, max(0, CGFloat(log(ratio) / log(total)))) : 0
                            let fraction = min(1, max(0, fractionSpan + drag.translation.width / width * 0.9))
                            apply(fraction: fraction)
                        default:
                            break
                        }
                    }
                    .onEnded { _ in
                        guard expandedByHold else { return }
                        let value = currentZoom
                        onCommit(value)
                        driver.forceReadout(value)
                        expandedByHold = false
                        holdStartZoom = nil
                        onHoldActive(false)
                        onExpand(false)
                    }
            )
            .onTapGesture {
                // 轻点：只是把轮盘叫出来，变焦交给轮盘自己滑。
                guard !expandedByHold else { return }
                onExpand(!isExpanded)
            }
        }
        .onAppear {
            driver.forceReadout(readBase())
            expandedByHold = isExpanded
        }
    }

    private var currentZoom: CGFloat {
        if let parsed = ZoomCapsuleView.parse(driver.readout) {
            return min(maximum, max(minimum, parsed))
        }
        return min(maximum, max(minimum, readBase()))
    }

    private func apply(fraction: CGFloat) {
        let value = min(maximum, max(minimum, minimum * pow(span, fraction)))
        onDrag(value)
        driver.updateReadout(value)
    }

    static func parse(_ text: String) -> CGFloat? {
        let digits = text.replacingOccurrences(of: "×", with: "")
        guard let value = Double(digits) else { return nil }
        return CGFloat(value)
    }
}
