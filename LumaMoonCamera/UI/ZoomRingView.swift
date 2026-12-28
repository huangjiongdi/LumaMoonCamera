import SwiftUI

struct ZoomRingView: View {
    @Binding var zoom: CGFloat
    let onChanged: (CGFloat) -> Void
    private let stops: [CGFloat] = [0.5, 1, 2, 5, 10, 30, 50, 100, 150, 200]
    @State private var lastTick: Int?

    var body: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width, 390)
            let center = CGPoint(x: geometry.size.width / 2, y: 126)
            let radius = min(width * 0.43, 156)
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
                        .onTapGesture { update(stop, snap: true) }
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
                    Text("非线性变焦")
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
                        let angle = angle(at: value.location, center: center)
                        let fraction = min(1, max(0, (angle - 200) / 140))
                        let value = 0.5 * pow(400, fraction)
                        update(value, snap: false)
                    }
                    .onEnded { _ in
                        if let nearest = stops.min(by: { abs(log($0 / zoom)) < abs(log($1 / zoom)) }), abs(log(nearest / zoom)) < 0.07 {
                            update(nearest, snap: true)
                        }
                        lastTick = nil
                    }
            )
        }
        .frame(height: 142)
        .accessibilityLabel("变焦环")
        .accessibilityValue(displayZoom)
        .accessibilityAdjustableAction { direction in
            guard let index = stops.firstIndex(where: { $0 >= zoom - 0.001 }) else { return }
            switch direction {
            case .increment: update(stops[min(stops.count - 1, index + 1)], snap: true)
            case .decrement: update(stops[max(0, index - 1)], snap: true)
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

    private func isCurrent(_ stop: CGFloat) -> Bool {
        abs(log(stop / zoom)) < 0.08
    }

    private func angle(for value: CGFloat) -> Double {
        let clamped = min(200, max(0.5, value))
        return 200 + Double(log(clamped / 0.5) / log(400)) * 140
    }

    private func point(for value: CGFloat, center: CGPoint, radius: CGFloat) -> CGPoint {
        let radians = angle(for: value) * Double.pi / 180
        return CGPoint(x: center.x + radius * cos(radians), y: center.y + radius * sin(radians))
    }

    private func angle(at location: CGPoint, center: CGPoint) -> Double {
        var degrees = atan2(location.y - center.y, location.x - center.x) * 180 / .pi
        if degrees < 0 { degrees += 360 }
        if degrees < 200 { degrees = degrees < 160 ? 200 : 340 }
        return min(340, max(200, degrees))
    }

    private func update(_ value: CGFloat, snap: Bool) {
        let clamped = min(200, max(0.5, value))
        zoom = clamped
        onChanged(clamped)
        if let nearest = stops.enumerated().min(by: { abs(log($0.element / clamped)) < abs(log($1.element / clamped)) }), abs(log(nearest.element / clamped)) < 0.07, nearest.offset != lastTick {
            CameraHaptics.zoomTick()
            lastTick = nearest.offset
        }
    }
}
