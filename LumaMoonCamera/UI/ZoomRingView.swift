import SwiftUI

/// 半圆变焦轮盘。
///
/// 关键改动：轮盘自己持有 `localZoom`，不再 `@Binding` 到 `CameraController.displayZoom`。
/// 上一版每帧把拖动结果写回 @Published 的倍率，`CameraRootView` 整棵树（取景框、九宫格、
/// 状态行、档位行）每帧重建一次，滑到 5× 长焦交接点就直接把主线程堵死。
/// 现在轮盘只动自己的小视图，倍率通过 onChange 交给 controller 让它落设备，不经过 SwiftUI 状态。
struct ZoomRingView: View {
    @ObservedObject var driver: ZoomDriver
    let initialZoom: CGFloat
    let stops: [CGFloat]
    var snapToStops = false
    var onChange: (CGFloat) -> Void = { _ in }
    var onCommit: (CGFloat) -> Void = { _ in }
    var onDragStateChanged: (Bool) -> Void = { _ in }
    /// 长按变焦时轮盘只显示、不吃手势。
    var isInteractive = true


    @State private var localZoom: CGFloat = 1
    @State private var lastTick: Int?
    @State private var isDragging = false

    /// 长按变焦时轮盘不吃手势，圆点和数字跟着 ZoomDriver 的读数走。
    private var shownZoom: CGFloat {
        guard !isInteractive else { return localZoom }
        return ZoomCapsuleView.parse(driver.readout) ?? localZoom
    }

    private var minimumZoom: CGFloat { stops.first ?? 0.5 }
    private var maximumZoom: CGFloat { stops.last ?? 200 }

    var body: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width, 390)
            // 圆心贴着下边缘，200°–340° 的半圆完整落在可视区域里，弧形每一段都能拖。
            let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height - 10)
            let radius = min(width * 0.42, geometry.size.height - 22)
            ZStack {
                Path { path in
                    path.addArc(center: center, radius: radius, startAngle: .degrees(200),
                                endAngle: .degrees(340), clockwise: false)
                }
                .stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 12, lineCap: .round))

                Path { path in
                    path.addArc(center: center, radius: radius, startAngle: .degrees(200),
                                endAngle: .degrees(angle(for: localZoom)), clockwise: false)
                }
                .stroke(Color.yellow, style: StrokeStyle(lineWidth: 3, lineCap: .round))

                ForEach(Array(stops.enumerated()), id: \.offset) { _, stop in
                    let point = point(for: stop, center: center, radius: radius - 23)
                    Text(label(stop))
                        .font(.system(size: stops.count > 8 ? 9 : 11,
                                      weight: isCurrent(stop) ? .bold : .medium, design: .rounded))
                        .foregroundStyle(isCurrent(stop) ? Color.yellow : Color.white.opacity(0.72))
                        .frame(width: 32, height: 22)
                        .background(Circle().fill(Color.black.opacity(isCurrent(stop) ? 0.65 : 0.18)))
                        .position(point)
                        .onTapGesture { jump(to: stop) }
                }

                Circle()
                    .fill(Color.yellow)
                    .frame(width: 17, height: 17)
                    .overlay(Circle().stroke(Color.black.opacity(0.45), lineWidth: 2))
                    .shadow(color: .yellow.opacity(0.35), radius: 5)
                    .position(point(for: shownZoom, center: center, radius: radius))

                VStack(spacing: 0) {
                    Text(displayZoom(shownZoom))
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text(isInteractive ? "滑动轮盘调焦 · 轻点胶囊收起" : (snapToStops ? "原生光学档位" : "连续变焦"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .position(x: center.x, y: center.y - 30)
                .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .allowsHitTesting(isInteractive)
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isDragging {
                            isDragging = true
                            onDragStateChanged(true)
                        }
                        let fraction = ZoomRingMath.fraction(location: value.location, center: center,
                                                             radius: radius, width: geometry.size.width)
                        update(minimumZoom * pow(maximumZoom / minimumZoom, fraction))
                    }
                    .onEnded { _ in
                        if let nearest = nearestStop(to: localZoom),
                           snapToStops || abs(log(nearest / localZoom)) < 0.07 {
                            update(nearest)
                        }
                        lastTick = nil
                        isDragging = false
                        onCommit(localZoom)
                        onDragStateChanged(false)
                    }
            )
        }
        .frame(height: 190)
        .onAppear { localZoom = min(maximumZoom, max(minimumZoom, initialZoom)) }

        .accessibilityLabel("变焦环")
        .accessibilityValue(displayZoom(shownZoom))
    }

    private func displayZoom(_ value: CGFloat) -> String {
        value < 10 ? String(format: "%.1f×", value) : String(format: "%.0f×", value)
    }

    private func label(_ value: CGFloat) -> String {
        value < 1 ? String(format: "%.1f", value) : String(format: "%.0f", value)
    }

    private func nearestStop(to value: CGFloat) -> CGFloat? {
        stops.min { abs(log($0 / value)) < abs(log($1 / value)) }
    }

    private func isCurrent(_ stop: CGFloat) -> Bool {
        abs(log(stop / shownZoom)) < 0.08
    }

    private func angle(for value: CGFloat) -> Double {
        let clamped = min(maximumZoom, max(minimumZoom, value))
        return 200 + Double(log(clamped / minimumZoom) / log(maximumZoom / minimumZoom)) * 140
    }

    private func point(for value: CGFloat, center: CGPoint, radius: CGFloat) -> CGPoint {
        let radians = CGFloat(angle(for: value) * Double.pi / 180)
        return CGPoint(x: center.x + radius * cos(radians), y: center.y + radius * sin(radians))
    }

    private func nearestStop(to value: CGFloat) -> CGFloat? {
        stops.min { abs(log($0 / value)) < abs(log($1 / value)) }
    }

    private func isCurrent(_ stop: CGFloat) -> Bool {
        abs(log(stop / shownZoom)) < 0.08
    }

    private func angle(for value: CGFloat) -> Double {
        let clamped = min(maximumZoom, max(minimumZoom, value))
        return 200 + Double(log(clamped / minimumZoom) / log(maximumZoom / minimumZoom)) * 140
    }

    private func point(for value: CGFloat, center: CGPoint, radius: CGFloat) -> CGPoint {
        let radians = CGFloat(angle(for: value) * Double.pi / 180)
        return CGPoint(x: center.x + radius * cos(radians), y: center.y + radius * sin(radians))
    }

    private func jump(to stop: CGFloat) {
        update(stop)
        onCommit(localZoom)
    }

    private func update(_ value: CGFloat) {
        let clamped = min(maximumZoom, max(minimumZoom, value))
        let target = snapToStops ? (nearestStop(to: clamped) ?? clamped) : clamped
        localZoom = target
        onChange(target)
        if let nearest = stops.enumerated().min(by: {
            abs(log($0.element / target)) < abs(log($1.element / target))
        }), abs(log(nearest.element / target)) < 0.07, nearest.offset != lastTick {
            CameraHaptics.zoomTick()
            lastTick = nearest.offset
        }
    }
}

/// 轮盘手势的纯几何部分，抽出来便于单测：手指位置 → 0…1 的倍率行程。
enum ZoomRingMath {
    static let startAngle: Double = 200
    static let endAngle: Double = 340

    /// 手指压在弧线上时按角度走；离开弧线（弧内或弧外）按横向位置走。
    /// 圆心在屏幕下边缘，滑到轮盘上半部分时角度会跌到 200° 以下被夹成最小值——
    /// 以前就是这里让轮盘看起来"滑不动"。
    static func fraction(location: CGPoint, center: CGPoint, radius: CGFloat, width: CGFloat) -> CGFloat {
        let dx = location.x - center.x
        let dy = location.y - center.y
        let distance = hypot(dx, dy)
        if abs(distance - radius) <= 70 {
            var degrees = atan2(dy, dx) * 180 / .pi
            if degrees < 0 { degrees += 360 }
            if degrees < startAngle { degrees = degrees < 160 ? startAngle : endAngle }
            let clamped = min(endAngle, max(startAngle, degrees))
            return min(1, max(0, CGFloat((clamped - startAngle) / (endAngle - startAngle))))
        }
        let inset: CGFloat = 28
        let usable = max(1, width - inset * 2)
        return min(1, max(0, (location.x - inset) / usable))
    }
}
