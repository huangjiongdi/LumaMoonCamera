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
    @State private var pressStartedAt: Date?
    @State private var holdBase: CGFloat = 1
    @State private var totalMove: CGSize = .zero

    private var span: CGFloat { max(0.01, maximum / max(0.01, minimum)) }

    /// 长按判定：按住超过这个时间就进入"左右滑动变焦"。
    private static let holdDelay: TimeInterval = 0.18
    /// 手指抖一点不算拖动：以前用 `LongPressGesture(maximumDistance: 16)` 串 DragGesture，
    /// 手指稍微一动就被判失败，于是"长按经常触发不出来"。现在只有一个 DragGesture，
    /// 按住计时到点就进长按态，位移只用来改倍率。
    private static let moveSlop: CGFloat = 10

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
                    Text(expandedByHold
                         ? "左右滑动变焦 · 松手结束"
                         : (isExpanded ? "轻点胶囊收起轮盘" : "长按左右滑动 · 轻点开轮盘"))
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.62))
                }
                .foregroundStyle(.white)
            }
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if pressStartedAt == nil {
                            pressStartedAt = Date()
                            holdBase = readBase()
                            holdStartZoom = holdBase
                            totalMove = .zero
                        }
                        totalMove = drag.translation
                        let elapsed = Date().timeIntervalSince(pressStartedAt ?? Date())
                        let moved = hypot(drag.translation.width, drag.translation.height)
                        if !expandedByHold, elapsed >= Self.holdDelay || moved >= Self.moveSlop {
                            expandedByHold = true
                            holdBase = readBase()
                            holdStartZoom = holdBase
                            driver.forceReadout(holdBase)
                            CameraHaptics.zoomTick()
                            // 长按：不弹变焦轮盘，直接在这条长椭圆上左右滑；轮盘只在短按时出现。
                            onExpand(false)
                            onHoldActive(true)
                        }
                        guard expandedByHold else { return }
                        let ratio = Double(max(holdBase, 0.01) / max(minimum, 0.01))
                        let total = Double(max(1.01, span))
                        let baseFraction = min(1, max(0, CGFloat(log(ratio) / log(total))))
                        let fraction = min(1, max(0, baseFraction + drag.translation.width / width * 0.95))
                        apply(fraction: fraction)
                    }
                    .onEnded { drag in
                        let elapsed = pressStartedAt.map { Date().timeIntervalSince($0) } ?? 1
                        let moved = hypot(drag.translation.width, drag.translation.height)
                        pressStartedAt = nil
                        if expandedByHold {
                            let value = currentZoom
                            onCommit(value)
                            driver.forceReadout(value)
                            expandedByHold = false
                            holdStartZoom = nil
                            onHoldActive(false)
                            // 长按期间本来就没弹轮盘，这里再清一次状态，避免残留。
                            onExpand(false)
                        } else if elapsed < 0.6, moved < Self.moveSlop {
                            // 短按：把轮盘叫出来常驻，之后靠滑轮盘调焦；再点一下收起。
                            onExpand(!isExpanded)
                        }
                    }
            )
        }
        .onAppear {
            driver.forceReadout(readBase())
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
