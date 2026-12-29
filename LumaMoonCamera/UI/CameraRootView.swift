import SwiftUI

struct CameraRootView: View {
    @EnvironmentObject private var camera: CameraController
    @State private var showSettings = false
    @State private var showExposure = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 6) {
                topToolbar
                modeSelector
                resolutionPicker
                preview
                statusArea
                zoomArea
                shutterArea
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
        .sheet(isPresented: $showSettings) {
            CameraSettingsView()
                .environmentObject(camera)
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
        HStack(spacing: 8) {
            ForEach(camera.mode == .superPixel ? OutputResolution.superPixel : OutputResolution.standard) { resolution in
                let selected = camera.mode == .superPixel ? camera.superResolution == resolution : camera.standardResolution == resolution
                Button {
                    if camera.mode == .superPixel { camera.superResolution = resolution }
                    else { camera.standardResolution = resolution }
                    CameraHaptics.zoomTick()
                } label: {
                    Text(resolution.title)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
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

    private var preview: some View {
        ZStack {
            CameraPreviewView(session: camera.session, extraDigitalZoom: camera.extraDigitalCrop)
                .aspectRatio(3 / 4, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 15).stroke(Color.white.opacity(0.12), lineWidth: 1))
                .contentShape(Rectangle())
                .gesture(modeSwipe)

            if camera.showGrid {
                GridOverlay()
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 15))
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
            if camera.mode == .moon {
                Text("对准月亮 · 保持手机稳定 · 自动拍摄 3 帧")
                    .font(.caption)
                    .padding(7)
                    .background(.black.opacity(0.55), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 14)
                    .allowsHitTesting(false)
            }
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
            if let backupURL = camera.lastBackupURL {
                ShareLink(item: backupURL) {
                    Label("导出备份", systemImage: "square.and.arrow.up")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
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
        if camera.mode == .superPixel {
            Label("主摄 1× 固定 · 48MP 采集", systemImage: "camera.metering.center.weighted")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.yellow)
                .frame(height: 142)
        } else {
            ZoomRingView(zoom: Binding(get: { camera.displayZoom }, set: { camera.setZoom($0) }))
        }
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
                VStack(spacing: 3) {
                    Image(systemName: "brain.head.profile")
                    Text(camera.mode == .moon ? SuperResolutionModelDefinition.moonModel.displayName : camera.selectedModel.displayName)
                        .font(.system(size: 8))
                        .lineLimit(1)
                }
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
