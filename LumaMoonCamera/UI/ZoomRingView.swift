import SwiftUI

struct ZoomRingView: View {
    @Binding var zoom: CGFloat
    let stops: [CGFloat]
    var snapToStops = false
    var onDragStateChanged: (Bool) -> Void = { _ in }
    @State private var lastTick: Int?
    @State private var isDragging = false

    private var minimumZoom: CGFloat { stops.first ?? 0.5 }
    private var maximumZoom: CGFloat { stops.last ?? 200 }

    var body: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width, 390)
            // 圆心贴着下边缘，200°–340° 的半圆就完整落在可视区域里，弧形每一段都能拖动。
            let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height - 10)
            let radius = min(width * 0.42, geometry.size.height - 22)
            ZStack {
                Path { path in
                    path.addArc(center: center, radius: radius, startAngle: .degrees(200), endAngle: .degrees(340), clockwise: false)
                }
                .stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 12, lineCap: .round))

                Path { path in
                    path.addArc(center: center, radius: radius, startAngle: .degrees(200), endAngle: .degrees(angle(for: zoom)), clockwise: false)
                }
                .stroke(Color.yellow, style: StrokeStyle(lineWidth: 3, lineCap: .round))

                ForEach(Array(stops.enumerated()), id: \.offset) { index, stop in
                    let point = point(for: stop, center: center, radius: radius - 23)
                    Text(label(stop))
                        .font(.system(size: stops.count > 8 ? 9 : 11, weight: isCurrent(stop) ? .bold : .medium, design: .rounded))
                        .foregroundStyle(isCurrent(stop) ? Color.yellow : Color.white.opacity(0.72))
                        .frame(width: 32, height: 22)
                        .background(Circle().fill(Color.black.opacity(isCurrent(stop) ? 0.65 : 0.18)))
                        .position(point)
                        .onTapGesture { update(stop) }
                }

                let thumb = point(for: zoom, center: center, radius: radius)
                Circle()
                    .fill(Color.yellow)
                    .frame(width: 17, height: 17)
                    .overlay(Circle().stroke(Color.black.opacity(0.45), lineWidth: 2))
                    .shadow(color: .yellow.opacity(0.35), radius: 5)
                    .position(thumb)

                VStack(spacing: 0) {
                    Text(displayZoom)
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text(snapToStops ? "原生光学档位" : "非线性变焦")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .position(x: center.x, y: center.y - 30)
                .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isDragging {
                            isDragging = true
                            onDragStateChanged(true)
                        }
                        let angle = angle(at: value.location, center: center)
                        let fraction = min(1, max(0, (angle - 200) / 140))
                        let value = minimumZoom * pow(maximumZoom / minimumZoom, fraction)
                        update(value)
                    }
                    .onEnded { _ in
                        if let nearest = nearestStop(to: zoom), snapToStops || abs(log(nearest / zoom)) < 0.07 {
                            update(nearest)
                        }
                        lastTick = nil
                        isDragging = false
                        onDragStateChanged(false)
                    }
            )
        }
        .frame(height: 190)
        .accessibilityLabel("变焦环")
        .accessibilityValue(displayZoom)
        .accessibilityAdjustableAction { direction in
            guard let index = stops.firstIndex(where: { $0 >= zoom - 0.001 }) else { return }
            switch direction {
            case .increment: update(stops[min(stops.count - 1, index + 1)])
            case .decrement: update(stops[max(0, index - 1)])
            @unknown default: break
            }
        }
    }

    private var displayZoom: String {
        if zoom < 10 { return String(format: "%.1f×", zoom) }
        return String(format: "%.0f×", zoom)
    }

    private func label(_ value: CGFloat) -> String {
        value < 1 ? String(format: "%.1f", value) : String(format: "%.0f", value)
    }

    private func nearestStop(to value: CGFloat) -> CGFloat? {
        stops.min { abs(log($0 / value)) < abs(log($1 / value)) }
    }

    private func isCurrent(_ stop: CGFloat) -> Bool {
        abs(log(stop / zoom)) < 0.08
    }

    private func angle(for value: CGFloat) -> Double {
        let clamped = min(maximumZoom, max(minimumZoom, value))
        return 200 + Double(log(clamped / minimumZoom) / log(maximumZoom / minimumZoom)) * 140
    }

    private func point(for value: CGFloat, center: CGPoint, radius: CGFloat) -> CGPoint {
        let radians = CGFloat(angle(for: value) * Double.pi / 180)
        return CGPoint(x: center.x + radius * cos(radians), y: center.y + radius * sin(radians))
    }

    private func angle(at location: CGPoint, center: CGPoint) -> Double {
        var degrees = atan2(location.y - center.y, location.x - center.x) * 180 / .pi
        if degrees < 0 { degrees += 360 }
        if degrees < 200 { degrees = degrees < 160 ? 200 : 340 }
        return min(340, max(200, degrees))
    }

    private func update(_ value: CGFloat) {
        let clamped = min(maximumZoom, max(minimumZoom, value))
        let target = snapToStops ? (nearestStop(to: clamped) ?? clamped) : clamped
        zoom = target
        if let nearest = stops.enumerated().min(by: { abs(log($0.element / target)) < abs(log($1.element / target)) }), abs(log(nearest.element / target)) < 0.07, nearest.offset != lastTick {
            CameraHaptics.zoomTick()
            lastTick = nearest.offset
        }
    }
}
