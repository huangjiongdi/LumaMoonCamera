import SwiftUI
import UIKit
import CoreMotion

struct CameraRootView: View {
    @EnvironmentObject private var camera: CameraController
    @State private var showSettings = false
    @State private var showExposure = false
    @State private var zoomRingExpanded = false
    @State private var zoomHoldActive = false
    @StateObject private var zoomDriver = ZoomDriver()
    @State private var showGallery = false
    @State private var showLevel = false
    // 对焦手势的本地状态（按下时刻、判双击、对焦框位置）。
    @State private var focusPressBegan: Date?
    @State private var focusPressPoint: CGPoint = .zero
    @State private var lastTapAt: Date = .distantPast
    @State private var lastTapPoint: CGPoint = .zero
    @State private var reticlePoint: CGPoint?
    @State private var reticleClearTask: DispatchWorkItem?
    // 直方图方向：设备横过来就转 90°，框和位置都不动，只有内容转。
    @State private var histogramSpin: Double = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 6) {
                topToolbar
                resolutionPicker
                preview
                statusArea
                zoomArea
                modeSelector
                shutterArea
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
        .sheet(isPresented: $showSettings) {
            CameraSettingsView()
                .environmentObject(camera)
        }
        .fullScreenCover(isPresented: $showGallery) {
            GalleryView()
        }
        .onChange(of: camera.mode) { _ in
            zoomRingExpanded = false
            zoomHoldActive = false
        }
        .onAppear {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            histogramSpin = Self.spin(for: UIDevice.current.orientation)
            camera.setHistogramEnabled(camera.tuning.showHistogram)
        }
        .onDisappear {
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // 直方图跟着设备转：竖=0°、横=±90°、倒=180°。框不动、位置不动。
            withAnimation(.easeOut(duration: 0.18)) {
                histogramSpin = Self.spin(for: UIDevice.current.orientation)
            }
        }
    }

    private static func spin(for orientation: UIDeviceOrientation) -> Double {
        switch orientation {
        case .landscapeLeft: return 90
        case .landscapeRight: return -90
        case .portraitUpsideDown: return 180
        default: return 0
        }
    }

    private var topToolbar: some View {
        HStack(spacing: 18) {
            Button(action: camera.setFlash) {
                Image(systemName: camera.flash == .off ? "bolt.slash.fill" : camera.flash == .on ? "bolt.fill" : "bolt.badge.automatic.fill")
                    .foregroundStyle(camera.flash == .off ? .white : .yellow)
            }
            .accessibilityLabel("闪光灯：\(camera.flash.rawValue)")
            Button { withAnimation(.easeOut(duration: 0.18)) { showExposure.toggle() } } label: {
                Text(String(format: "%+.1f EV", camera.tuning.exposureBias))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(showExposure ? .yellow : .white)
            }
            Button { camera.showGrid.toggle() } label: {
                Image(systemName: "grid").foregroundStyle(camera.showGrid ? .yellow : .white)
            }
            Button { showLevel.toggle() } label: {
                Image(systemName: "level").foregroundStyle(showLevel ? .yellow : .white)
            }
            .accessibilityLabel("水平仪")
            Menu {
                ForEach([0, 2, 5, 10], id: \.self) { seconds in
                    Button(seconds == 0 ? "关闭" : "\(seconds) 秒") { camera.timerSeconds = seconds }
                }
            } label: {
                Label(camera.timerSeconds == 0 ? "定时" : "\(camera.timerSeconds)s", systemImage: "timer")
                    .font(.caption)
            }
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .accessibilityLabel("拍摄参数")
        }
        .font(.system(size: 18, weight: .medium))
        .frame(height: 36)
    }

    private var modeSelector: some View {
        HStack(spacing: 4) {
            ForEach(CaptureMode.allCases) { mode in
                Button { camera.changeMode(mode) } label: {
                    Text(mode.title)
                        .font(.system(size: mode == camera.mode ? 16 : 13, weight: mode == camera.mode ? .bold : .medium))
                        .foregroundStyle(mode == camera.mode ? Color.yellow : Color.white.opacity(0.58))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.plain)
            }
        }
        .background(Capsule().fill(Color.white.opacity(0.06)))
        .contentShape(Rectangle())
        .gesture(modeSwipe)
    }

    private var resolutionPicker: some View {
        // 一行排开「当前模式允许」的档位：拍照 12/24/48/50/64/100，超级像素 200/400，
        // 超级微距从 12 一路到 200。超级月亮在它自己的档位条里选 12/24。
        HStack(spacing: 4) {
            ForEach(camera.mode.resolutions) { resolution in
                let selected = selectedResolution == resolution
                Button {
                    applyResolution(resolution)
                    CameraHaptics.zoomTick()
                } label: {
                    Text(resolution.title)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(selected ? Color.black : Color.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(selected ? Color.yellow : Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .disabled(camera.isCapturing)
            }
        }
        .frame(height: 32)
    }

    /// 一套手势判三件事：短按=点按对焦，长按 0.5 秒=锁定对焦，0.34 秒内两次短按=解锁对焦。
    /// 用 minimumDistance 0 的 DragGesture 自己算时间，避免三套 SwiftUI 手势互相抢；
    /// 位移超过 14pt 就整段让给左右滑动切模式/变焦，绝不会误触对焦。
    private var focusGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if focusPressBegan == nil {
                    focusPressBegan = Date()
                    focusPressPoint = value.startLocation
                }
            }
            .onEnded { value in
                defer { focusPressBegan = nil }
                guard let began = focusPressBegan else { return }
                let held = Date().timeIntervalSince(began)
                let moved = (value.translation.width * value.translation.width
                             + value.translation.height * value.translation.height).squareRoot()
                guard moved < 14 else { return }
                let point = focusPressPoint
                let now = Date()
                let isDouble = now.timeIntervalSince(lastTapAt) < 0.34
                    && ((point.x - lastTapPoint.x) * (point.x - lastTapPoint.x)
                        + (point.y - lastTapPoint.y) * (point.y - lastTapPoint.y)).squareRoot() < 44
                if held >= 0.5 {
                    lastTapAt = .distantPast
                    showReticle(at: point)
                    camera.lockFocusFromPreview(point: point)
                } else if isDouble {
                    lastTapAt = .distantPast
                    reticleClearTask?.cancel()
                    withAnimation(.easeOut(duration: 0.16)) { reticlePoint = nil }
                    camera.unlockFocus()
                } else {
                    lastTapAt = now
                    lastTapPoint = point
                    showReticle(at: point)
                    camera.focusFromPreview(point: point)
                }
            }
    }

    private func showReticle(at point: CGPoint) {
        reticleClearTask?.cancel()
        withAnimation(.easeOut(duration: 0.12)) { reticlePoint = point }
        let task = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.4)) { reticlePoint = nil }
        }
        reticleClearTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: task)
    }

    private var selectedResolution: OutputResolution {
        switch camera.mode {
        case .superPixel: return camera.superResolution
        case .macro: return camera.macroResolution
        default: return camera.standardResolution
        }
    }

    private func applyResolution(_ resolution: OutputResolution) {
        // 统一走 controller 的入口：点一次档位就落一次记忆，下次打开还是这一档。
        camera.selectResolution(resolution)
    }

    private var preview: some View {
        ZStack {
            CameraPreviewView(session: camera.session) { view in
                camera.attachPreview(view)
            }
                // 4:3 传感器画幅直接铺上去：不切圆角、不加描边，取景框就是画面本身。
                .aspectRatio(3 / 4, contentMode: .fit)
                .contentShape(Rectangle())
                .gesture(modeSwipe)
                .simultaneousGesture(focusGesture)

            if camera.showGrid {
                GridOverlay()
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .allowsHitTesting(false)
            }
            if camera.tuning.showHistogram, camera.lumaHistogram.count > 4 {
                // 右上角小直方图：32 档亮度、7 次/秒，随设备方向转内容，不出预览框。
                HistogramOverlay(bins: camera.lumaHistogram, spin: histogramSpin)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.trailing, 12)
                    .padding(.top, 12)
                    .allowsHitTesting(false)
            }
            if let point = reticlePoint {
                // 对焦框：白框=临时对焦，黄框=已锁定。位置跟着手指走，松手 1.2 秒后淡出。
                GeometryReader { geo in
                    FocusReticle(locked: camera.focusState == .locked)
                        .position(x: point.x * geo.size.width, y: point.y * geo.size.height)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            if !camera.moonPhaseLabel.isEmpty {
                // 左下角：白色圆光源实时识别结果（"已识别月亮" / 空）。
                // 只读文本，不拦手势；黑色半透明胶囊是为了在任何画面上都读得清。
                Text(camera.moonPhaseLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.55), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.leading, 12)
                    .padding(.bottom, 12)
                    .allowsHitTesting(false)
            }
            if showLevel {
                LevelOverlay()
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .allowsHitTesting(false)
            }
            if showExposure {
                VStack {
                    Text("曝光补偿").font(.caption2)
                    Slider(value: Binding(get: { Double(camera.tuning.exposureBias) }, set: { camera.updateExposureBias(Float($0)) }), in: -4...4, step: 0.1)
                        .rotationEffect(.degrees(-90))
                        .frame(width: 170, height: 36)
                        .tint(.yellow)
                    Text(String(format: "%+.1f", camera.tuning.exposureBias))
                        .font(.caption.monospacedDigit())
                }
                .padding(10)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .padding(.trailing, 8)
            }
            if camera.authorizationDenied {
                VStack(spacing: 12) {
                    Image(systemName: "camera.fill").font(.largeTitle)
                    Text("需要相机权限").font(.headline)
                    Button("打开系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.86))
            }
            // 当前采样母版：原生 0.5× / 1× 镜头走 48MP，其余档位走 12MP 再交给超分。
            Text(camera.samplingLabel)
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(camera.samplingLabel.contains("48MP") ? Color.yellow : Color.white.opacity(0.92))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.black.opacity(0.55), in: Capsule())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(10)
                .allowsHitTesting(false)

            if camera.mode == .moon {
                Text("5×–200× 长焦裁切 · 3 帧按圆形光源圆心对齐 · 满月贴图 + 环形山锐化")
                    .font(.caption)
                    .padding(7)
                    .background(.black.opacity(0.55), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 14)
                    .allowsHitTesting(false)
                // v11.2：左下角月相标签已移除（用户要求不识别月亮、一律圆月），
                // 取景框只留顶部那行能力说明，不再压任何文字到画面左下角。
            }
            // 30× 以上才出现的实时超清望远胶囊：点一下就能开关。
            if camera.mode != .moon, camera.displayZoom >= CameraController.realtimeSuperResZoomThreshold {
                VStack(spacing: 4) {
                    Button { camera.toggleRealtimeSuperRes() } label: {
                        // v12.0：不再配任何图标（用户要求"移除软件的图标"），只留文字状态。
                        Text(camera.tuning.realtimeSuperResEnabled ? "AI 超清望远 已开" : "AI 超清望远 已关")
                            .font(.caption.weight(.semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(camera.tuning.realtimeSuperResEnabled
                                                   ? Color.yellow.opacity(0.92)
                                                   : Color.black.opacity(0.6)))
                        .foregroundStyle(camera.tuning.realtimeSuperResEnabled ? Color.black : Color.white)
                    }
                    .buttonStyle(.plain)
                    if camera.realtimeSuperResActive, !camera.realtimeSuperResNote.isEmpty {
                        Text(camera.realtimeSuperResNote)
                            .font(.caption2)
                            .foregroundStyle(.yellow)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.55), in: Capsule())
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 48)
            }
            if zoomRingExpanded {
                // 半圆轮盘浮在预览上沿展开，不参与布局，所以预览不会因为展开而跳动。
                ZoomRingView(
                    driver: zoomDriver,
                    initialZoom: camera.displayZoom,
                    stops: camera.mode.zoomStops,
                    snapToStops: camera.mode == .superPixel,
                    onChange: { value in
                        camera.setZoom(value)
                        zoomDriver.updateReadout(value)
                    },
                    onCommit: { value in
                        camera.commitZoom(value)
                        zoomDriver.forceReadout(value)
                    },
                    onDragStateChanged: { _ in },
                    isInteractive: !zoomHoldActive,
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.16)) { zoomRingExpanded = false }
                    }
                )
                .frame(height: 200)
                .frame(maxHeight: .infinity, alignment: .bottom)
                // 贴到预览框底边：底部边缘正好压在预览框下沿，上半圆把预览下半部铺满。
                .padding(.bottom, 2)
                // 压在所有预览叠层（九宫格、水平仪、胶囊）之上，手势才不会被底层抢走。
                .zIndex(30)
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
            }
            Text(previewCaption)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(camera.nativeLensConfirmed ? .white : .yellow)
                .padding(6)
                .background(.black.opacity(0.5), in: Capsule())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 10)
                .allowsHitTesting(false)
        }
        .frame(maxHeight: .infinity)
    }

    private var statusArea: some View {
        VStack(spacing: 3) {
            Text(camera.statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .multilineTextAlignment(.center)
            if let backupURL = camera.lastBackupURL,
               (camera.statusMessage.contains("相册") || camera.statusMessage.contains("备份")) {
                HStack(spacing: 8) {
                    Button {
                        camera.retrySaveToLibrary()
                    } label: {
                        Label("重试存相册", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    ShareLink(item: backupURL) {
                        Label("导出备份", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
            }
            if camera.isCapturing {
                ProgressView(value: camera.processingProgress)
                    .progressViewStyle(.linear)
                    .tint(.yellow)
                    .frame(height: 3)
            }
        }
        .frame(minHeight: 28)
    }

    @ViewBuilder
    private var zoomArea: some View {
        // 三种模式共用同一个变焦胶囊：月亮模式现在也能在 5×–200× 之间滑动裁切。
        zoomCapsule
    }

    private var zoomMinimum: CGFloat { camera.mode.zoomStops.first ?? 0.5 }
    private var zoomMaximum: CGFloat { camera.mode.zoomStops.last ?? 300 }

    /// 变焦胶囊单独成视图：拖动时只有它随读数重建，整棵拍摄界面一动不动。
    private var zoomCapsule: some View {
        ZoomCapsuleView(
            driver: zoomDriver,
            minimum: zoomMinimum,
            maximum: zoomMaximum,
            isExpanded: zoomRingExpanded,
            readBase: { camera.displayZoom },
            onExpand: { expanded in
                withAnimation(.easeOut(duration: 0.16)) { zoomRingExpanded = expanded }
            },
            onHoldActive: { active in zoomHoldActive = active },
            onDrag: { camera.setZoom($0) },
            onCommit: { camera.commitZoom($0) }
        )
        .frame(height: 62)
    }

    private var previewCaption: String {
        var text = camera.activeLensDescription
        if camera.extraDigitalCrop > 1.001 {
            text += " · 裁切 \(String(format: "%.1f", camera.extraDigitalCrop))×"
            if camera.extraDigitalCrop > 2.05 {
                text += "（预览视觉最多放大 2×，余下交给超分）"
            }
        }
        return text
    }

    private func zoomLabel(_ value: CGFloat) -> String {
        value < 10 ? String(format: "%.1f×", value) : String(format: "%.0f×", value)
    }

    private var shutterArea: some View {
        HStack {
            Group {
                if let thumbnail = camera.lastThumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "photo.on.rectangle")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 48, height: 48)
            .background(Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { showGallery = true }

            Button(action: camera.capturePhoto) {
                ZStack {
                    Circle().stroke(camera.isCapturing ? Color.gray : Color.white, lineWidth: 4).frame(width: 70, height: 70)
                    Circle().fill(camera.isCapturing ? Color.gray : Color.white).frame(width: 58, height: 58)
                    if camera.isCapturing { ProgressView().tint(.black) }
                }
            }
            .disabled(camera.isCapturing || !camera.isSessionRunning)
            .accessibilityLabel("拍照")
            .frame(maxWidth: .infinity)

            Button { showSettings = true } label: {
                // v11.2：去掉右下角的模型图标（用户明确不要那个图标），只留模型名文字。
                // 只写"模式 · 轻重度"，不写内部权重名：用户要的是能对上的档位，不是模型编号。
                Text(camera.selectedModel.lane?.headline ?? camera.selectedModel.displayName)
                    .font(.system(size: 8))
                    .lineLimit(1)
                    .foregroundStyle(.yellow)
                    .frame(width: 70)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(height: 72)
    }

    private var modeSwipe: some Gesture {
        DragGesture(minimumDistance: 35)
            .onEnded { value in
                guard abs(value.translation.width) > 65, abs(value.translation.width) > abs(value.translation.height) * 1.4 else { return }
                let modes = CaptureMode.allCases
                guard let index = modes.firstIndex(of: camera.mode) else { return }
                if value.translation.width < 0 {
                    camera.changeMode(modes[min(modes.count - 1, index + 1)])
                } else {
                    camera.changeMode(modes[max(0, index - 1)])
                }
            }
    }
}

private struct GridOverlay: View {
    var body: some View {
        GeometryReader { geometry in
            Path { path in
                for i in 1...2 {
                    let x = geometry.size.width * CGFloat(i) / 3
                    let y = geometry.size.height * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: geometry.size.height))
                    path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: geometry.size.width, y: y))
                }
            }
            .stroke(Color.white.opacity(0.28), lineWidth: 0.5)
        }
    }
}

private final class DeviceRollReader: ObservableObject {
    @Published var roll: Double = 0
    private let manager = CMMotionManager()

    init() {
        guard manager.isDeviceMotionAvailable else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let attitude = motion?.attitude else { return }
            self.roll = attitude.roll
        }
    }

    deinit { manager.stopDeviceMotionUpdates() }
}

private struct LevelOverlay: View {
    @StateObject private var reader = DeviceRollReader()

    var body: some View {
        GeometryReader { geometry in
            let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
            let width = geometry.size.width * 0.42
            let level = abs(reader.roll) < 0.012
            ZStack {
                Rectangle()
                    .fill(level ? Color.yellow : Color.white.opacity(0.75))
                    .frame(width: width, height: 1.2)
                    .rotationEffect(.radians(reader.roll))
                    .position(center)
                Rectangle()
                    .fill(Color.white.opacity(0.4))
                    .frame(width: 1, height: 12)
                    .position(center)
            }
        }
    }
}

/// 取景框右上角的实时亮度直方图。
///
/// 框的尺寸与位置固定（76×48），只有**内容**按设备方向旋转：
/// 竖持 0°、横持 ±90°、倒持 180°，旋转时把绘制区的宽高对调，
/// 所以转完之后正好把同一个框铺满，既不出框也不挪位置。
struct HistogramOverlay: View {
    let bins: [Float]
    let spin: Double

    private var swapped: Bool {
        abs(spin.truncatingRemainder(dividingBy: 180)) > 45
    }

    var body: some View {
        // 整块一起转：内容、底板、圆角都属于同一个矩形，旋转后中心不动，
        // 所以位置仍然钉在预览框右上角，只是这个长方形跟着屏幕方向躺下。
        Canvas { context, size in
            guard bins.count > 1 else { return }
            let width = size.width, height = size.height
            var path = Path()
            path.move(to: CGPoint(x: 0, y: height))
            for (index, value) in bins.enumerated() {
                let x = width * CGFloat(index) / CGFloat(bins.count - 1)
                let y = height - CGFloat(max(0, min(1, value))) * (height - 1)
                path.addLine(to: CGPoint(x: x, y: y))
            }
            path.addLine(to: CGPoint(x: width, y: height))
            path.closeSubpath()
            context.fill(path, with: .color(.white.opacity(0.20)))
            context.stroke(path, with: .color(.white.opacity(0.88)), lineWidth: 1)
        }
        .frame(width: 76, height: 48)
        .background(Color.black.opacity(0.35))
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        // 描边跟着内容一起转：用户要"长方形也旋转"，只转柱子会看成一块不动的窗。
        .overlay(
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .stroke(Color.white.opacity(0.45), lineWidth: 1)
        )
        .rotationEffect(.degrees(spin))
        // 旋转后 76×48 的长方形外接圆是 90pt：固定成 90×90 的框，
        // 布局占位不随方向变化，画面其他元素不会被挤动。
        .frame(width: 90, height: 90)
        .allowsHitTesting(false)
    }
}

/// 取景框上的对焦括号：白=临时对焦，黄=已锁定。
struct FocusReticle: View {
    let locked: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .stroke(locked ? Color.yellow : Color.white, lineWidth: 1.4)
                .frame(width: 76, height: 76)
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .stroke((locked ? Color.yellow : Color.white).opacity(0.55), lineWidth: 0.9)
                .frame(width: 48, height: 48)
        }
        .shadow(color: .black.opacity(0.35), radius: 1.5)
    }
}
