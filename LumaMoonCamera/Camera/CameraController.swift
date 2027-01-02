import Foundation
import AVFoundation
import CoreImage
import CoreMotion
import UIKit
import Photos

final class CameraController: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let sessionQueue = DispatchQueue(label: "camera.session", qos: .userInitiated)
    private let photoDelegateQueue = DispatchQueue(label: "camera.photo-delegate", qos: .userInitiated)
    private let processor = PhotoProcessor()

    @Published private(set) var authorizationDenied = false
    /// 当前对焦状态，给取景框画对焦框用：nil=连续对焦，否则是锁定/临时对焦。
    @Published private(set) var focusState: FocusStateKind = .continuous
    private var focusRestoreTimer: Timer?
    private var shakeManager: CMMotionManager?
    private var shakeStreak = 0
    /// 点按对焦的归一化设备坐标（仅用于画框，0…1）。
    @Published private(set) var focusPointDisplay: CGPoint?
    @Published private(set) var isSessionRunning = false
    @Published private(set) var isCapturing = false
    @Published private(set) var processingProgress: Double = 0
    @Published private(set) var statusMessage = "轻点快门拍摄"
    @Published private(set) var lastThumbnail: UIImage?
    /// 取景框右上角那块小直方图的数据：32 档、已按峰值归一到 0…1、约 7 次/秒。
    /// 由 sessionQueue 侧算好再回主线程赋值；UI 只读，不参与采集管线。
    @Published private(set) var lumaHistogram: [Float] = []
    @Published var mode: CaptureMode = .photo
    @Published var standardResolution: OutputResolution = .mp24
    @Published var superResolution: OutputResolution = .mp200
    /// 超级微距自己的输出档：12MP 起，最高 200MP，与主拍照互不干扰。
    @Published var macroResolution: OutputResolution = .mp48
    @Published var selectedModel: SuperResolutionModelDefinition = .default
    @Published var flash: FlashSetting = .auto
    @Published var showGrid = true
    @Published var timerSeconds = 0
    @Published var tuning = CaptureTuning()
    /// 记忆模式：开启后所有拍摄参数与选择在下次打开应用时原样恢复。
    @Published var rememberSettings = true
    @Published private(set) var displayZoom: CGFloat = 1
    @Published private(set) var nativeZoom: CGFloat = 1
    @Published private(set) var extraDigitalCrop: CGFloat = 1
    @Published private(set) var activeLensDescription = "广角 1×"
    /// 月亮模式左下角的月相标签（实拍识别或当日推算）。
    @Published private(set) var moonPhaseLabel = ""
    @Published private(set) var nativeLensConfirmed = true
    @Published private(set) var lastBackupURL: URL?

    private var videoDeviceInput: AVCaptureDeviceInput?
    private var started = false
    private var sessionMode: CaptureMode = .photo
    private var selectedModels: [CaptureMode: SuperResolutionModelDefinition] = [:]
    private var modeZooms: [CaptureMode: CGFloat] = [.photo: 1, .superPixel: 1, .moon: 5, .macro: 0.5]
    /// 设备坐标系里 1.0 对应 0.5× 还是 1×。constituentDevices 的顺序在不同机型上不一样，
    /// 所以先给默认值，session 跑起来后再用一次 1.0× 的实拍观察校准，避免 1× 实际用 0.5×。
    private var deviceUnit: CGFloat = 1
    private var deviceUnitCalibrated = false
    /// 原生 48MP 采集尺寸：只在 0.5× / 1× 这类原生镜头档位按需切换，其余档位固定 12MP。
    private var highResolutionDimensions: CMVideoDimensions?
    /// 记录每个原生档位实测能否拿到 48MP（键是显示倍率 0.5 / 1）。
    private var highResolutionVerified: [CGFloat: Bool] = [:]
    /// sessionQueue 侧的当前显示倍率，供拍摄结束后恢复 12MP 时重落变焦用。
    private var lastRequestedDisplay: CGFloat = 1
    @Published private(set) var samplingLabel = "采样 12MP"
    /// 当前档位是否走原生 48MP 采集（0.5× / 1× 且实测可用）。
    @Published private(set) var samplingIsHighRes = false
    /// 采集尺寸固定为约 12MP 的变焦友好档；高像素档位改由超分上采样产出。
    private var zoomPhotoDimensions: CMVideoDimensions?
    /// 变焦友好的基准格式与原生 48MP 格式。48MP 只在按快门的瞬间切过去，拍完立刻切回，
    /// 变焦路径完全不碰格式，抽屉式的重配置才不会把主线程拖死。
    private var baseCaptureFormat: AVCaptureDevice.Format?
    private var highResCaptureFormat: AVCaptureDevice.Format?
    private var captureFormatIsHighRes = false
    private var captureTask: Task<Void, Never>?
    private var groups: [UUID: CaptureGroup] = [:]
    private var photoGroupIDs: [Int64: UUID] = [:]
    private let zoomLock = NSLock()
    private var zoomRequests = ZoomRequestState()
    private var lastReportedProgress = 0.0

    // MARK: - 实时 AI 超清望远
    private let videoOutput = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "camera.video-frames", qos: .userInitiated)
    /// 月亮模式的月相探针：复用视频流，每 1.2 秒读一帧，识别圆盘与亮面比例。
    private let moonProbe = MoonProcessor()
    private let moonProbeContext = CIContext(options: [.cacheIntermediates: false])
    private var moonProbeFlag = false
    /// 侧向检测专用队列：跟视频帧回调、session 配置都分开，检测再慢也不影响变焦。
    private let probeQueue = DispatchQueue(label: "camera.moon-probe", qos: .utility)
    private var moonProbeBusy = false
    private var lastMoonProbeTime: CFTimeInterval = 0
    private let realtimeEnhancer = RealtimeZoomEnhancer()
    private var videoOutputAttached = false
    /// 供视频队列读取，故意不是 @Published：后台线程每帧都读它。
    private var realtimeActiveFlag = false
    private var histogramFlag = false
    private var histogramTick = 0
    /// 30× 门槛：低于它不接实时超清，省电也省热。
    static let realtimeSuperResZoomThreshold: CGFloat = 10
    /// 退出实时超清的倍率：比进入低 3×，避免在阈值上下来回蹭时反复重配会话。
    static let realtimeSuperResExitZoomThreshold: CGFloat = 9
    /// v11.2：防抖从 20× 下探到 5×——用户实测 5× 以上就"太抖"，
    /// 而 20× 门槛意味着 5×–19× 这一段完全没有传感器补偿，只有硬件 OIS。
    static let stabilizationZoomThreshold: CGFloat = 5
    /// 退出防抖的倍率：比进入低 1×，避免 5× 边界反复启停传感器。
    static let stabilizationReleaseZoomThreshold: CGFloat = 4
    /// 超级月亮模式例外：三帧本来就要按圆心对齐融合，预览层被反向平移会让帧间位移变大、
    /// 对齐更容易失败，所以月亮只在 20× 以上才开传感器补偿（低于这个倍率月亮还很小）。
    static let moonStabilizationZoomThreshold: CGFloat = 20
    static let moonStabilizationReleaseZoomThreshold: CGFloat = 16
    /// 旧名字保留，供历史代码/测试引用，值等同新的 5× 门槛。
    static let extremeStabilizationZoomThreshold: CGFloat = 5
    static let extremeStabilizationReleaseZoomThreshold: CGFloat = 4
    @Published private(set) var realtimeSuperResActive = false
    @Published private(set) var realtimeSuperResNote = ""

    private final class CaptureGroup {
        var options: ProcessingOptions
        let expected: Int
        var images: [Data] = []
        var completed = 0
        var lastError: Error?
        init(options: ProcessingOptions, expected: Int) {
            self.options = options
            self.expected = expected
        }
    }

    private var currentResolution: OutputResolution {
        switch mode {
        case .superPixel: return superResolution
        case .macro: return macroResolution
        default: return standardResolution
        }
    }

    override init() {
        super.init()
        restorePersistedSettings()
        NotificationCenter.default.addObserver(self, selector: #selector(sessionRuntimeError(_:)), name: .AVCaptureSessionRuntimeError, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionWasInterrupted(_:)), name: .AVCaptureSessionWasInterrupted, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionInterruptionEnded(_:)), name: .AVCaptureSessionInterruptionEnded, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(memoryWarning), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    deinit {
        captureTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    func start() {
        guard !started else { return }
        started = true
        CameraHaptics.prepare()
        Task {
            let granted = await Self.requestCameraAccess()
            await MainActor.run {
                self.authorizationDenied = !granted
                self.statusMessage = granted ? "正在启动相机" : "请在系统设置中允许相机权限"
                if !granted { self.started = false }
            }
            guard granted else { return }
            self.sessionQueue.async {
                self.configureSession()
                self.setZoomInternal(1)
                self.session.startRunning()
                self.scheduleVirtualBaseCalibration()
                self.calibrateDeviceUnit()
                DispatchQueue.main.async {
                    self.isSessionRunning = self.session.isRunning
                    self.statusMessage = self.session.isRunning ? "轻点快门拍摄" : "相机启动失败，请重新进入应用"
                    self.updateRealtimeSuperResIfNeeded()
                }
            }
        }
    }

    func applicationDidEnterBackground() {
        UIApplication.shared.isIdleTimerDisabled = false
        persistSettings()
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
            DispatchQueue.main.async { self.isSessionRunning = false }
        }
    }

    func applicationWillEnterForeground() {
        if authorizationDenied || !started {
            started = false
            start()
            return
        }
        sessionQueue.async {
            if !self.session.isRunning {
                self.session.startRunning()
                self.scheduleVirtualBaseCalibration()
            }
            // 回来先把倍率重放一遍：预览层重连后 videoZoomFactor 可能停在旧的 constituent 上，
            // 不重放就会出现"回到 App 倍率是 30×，画面却是 1×"。
            self.resetZoomRequests()
            self.replayCurrentLensZoom()
            // 再把"当前倍率对应的镜头与预览放大"重放一次（走迟滞，不强制换 constituent）。
            // 用户报过"从别的 App 切回来必须滑一下、松手才恢复"——原因就是回前台只重放了
            // videoZoomFactor，预览层的连接与几何却停在后台断开时的状态。这里补两件事：
            // 重设预览连接与几何，稍后再补一次（AVFoundation 重排是异步的）。
            self.setZoomInternal(max(0.5, self.lastRequestedDisplay), publishUI: false)
            DispatchQueue.main.async {
                // 回前台先把「变焦交互门」强行复位。
                //
                // `markZoomInteraction` 用一个 0.25s 的 RunLoop Timer 在 0.45s 后解除互斥，
                // 而 App 在后台时这个 Timer 不走。切回来第一下就滑动时，门还关着：
                // 实时超清被抑制、贴图不恢复、预览停在打断前那一帧——
                // 用户说的"从别的 App 切回来滑动画面停在滑动前、松手才恢复"就是这条。
                self.zoomInteractionTimer?.invalidate()
                self.zoomInteractionTimer = nil
                self.isZoomInteracting = false
                self.realtimeEnhancer.isPaused = false
                // 角度交给 RotationCoordinator：写死 90° 会把横拍画面硬转四分之一圈。
                let angle = self.previewRotationAngle()
                self.previewView?.refreshPreviewConnection(angle: angle)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                    self.previewView?.resetPreviewGeometry()
                    self.previewView?.applyZoomScale(self.currentPreviewScale)
                    // 回前台的第一帧必须把"读数 / 镜头 / 画面"一次对齐：只重放设备倍率
                    // 而不刷界面，就会出现"滑动时画面停在滑动前、松手才恢复"——
                    // 界面读数和设备实际倍率错位一整段。
                    self.publishZoomState()
                    // AVFoundation 重排是异步的：0.22s 那次偶尔还会落在旧几何上，
                    // 0.6s 再补一次，两次都对齐才不会"时好时坏"。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) {
                        self.previewView?.refreshPreviewConnection(angle: self.previewRotationAngle())
                        self.previewView?.applyZoomScale(self.currentPreviewScale)
                        self.publishZoomState()
                    }
                }
            }
            DispatchQueue.main.async { self.isSessionRunning = self.session.isRunning }
        }
    }

    func changeMode(_ newMode: CaptureMode) {
        guard newMode != mode, !isCapturing else { return }
        selectedModels[mode] = selectedModel
        modeZooms[mode] = displayZoom
        mode = newMode
        selectedModel = selectedModels[newMode] ?? newMode.defaultModel
        if newMode == .moon { refreshMoonPhaseLabelNow() } else if !moonPhaseLabel.isEmpty { moonPhaseLabel = "" }
        CameraHaptics.modeChanged()
        resetZoomRequests()
        let targetZoom = newMode == .moon ? 5 : (newMode == .macro ? 0.5 : (modeZooms[newMode] ?? 1))
        sessionQueue.async {
            // Keep the same virtual camera input. Rebuilding it for every mode used to race
            // pending zoom writes and could freeze or terminate a high-zoom session.
            self.sessionMode = newMode
            self.applyDeviceTuning(self.tuning)
            self.setZoomInternal(targetZoom)
        }
        // 模式切换后重新评估实时超清：月亮模式不接，拍照与超高倍率接。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.updateRealtimeSuperResIfNeeded() }
        persistSettings()
    }

    /// 拖动中调用：只落设备与预览层，绝不写 @Published，SwiftUI 一次都不重建。
    func setZoom(_ value: CGFloat) { submitZoom(value, commit: false) }

    /// 手指离开、点档位、切模式时调用：落设备并刷新一次界面状态。
    func commitZoom(_ value: CGFloat) { submitZoom(value, commit: true) }

    func clampDisplayZoom(_ value: CGFloat) -> CGFloat {
        switch mode {
        case .moon:
            return min(CameraZoomMapping.moonMaximumDisplayZoom,
                       max(CameraZoomMapping.telephotoDisplayZoom, value))
        case .superPixel:
            return CameraZoomMapping.nearestNativeZoom(
                to: min(CameraZoomMapping.maximumDisplayZoom, max(0.5, value)))
        case .macro:
            // 超级微距整个 0.5×–60× 都在超广角这一颗镜头内部完成，不做区间跳变。
            return min(CameraZoomMapping.macroMaximumDisplayZoom,
                       max(ZoomLens.ultraWide.displayBase, value))
        case .photo:
            return min(CameraZoomMapping.maximumDisplayZoom, max(0.5, value))
        }
    }

    private func submitZoom(_ value: CGFloat, commit: Bool) {
        guard !isCapturing else { return }
        let target = clampDisplayZoom(value)
        markZoomInteraction()
        if commit {
            zoomLock.lock()
            pendingPublishUI = true
            zoomInterpTarget = target
            let shouldSchedule = zoomRequests.enqueue(target)
            zoomLock.unlock()
            if Thread.isMainThread {
                if abs(displayZoom - target) > 0.0005 { displayZoom = target }
            } else {
                DispatchQueue.main.async {
                    if abs(self.displayZoom - target) > 0.0005 { self.displayZoom = target }
                }
            }
            // 松手：一次落定，并把界面状态刷到最后那一档。
            guard shouldSchedule else { return }
            sessionQueue.asyncAfter(deadline: .now() + 0.016) { self.drainZoomRequests() }
            return
        }
        // 回前台后的第一下手势也照常生效：读数、镜头、画面一起跟手。
        // （曾经有一版在这里用 foregroundGestureGate 拦第一下手势，用户的原话是
        //  "从其他软件切回相机，必须左右滑完或者变焦轮盘完松手才切换焦段和镜头"，已废弃。）
        zoomLock.lock()
        let previous = lastRequestedDisplay
        zoomInterpTarget = target
        zoomLock.unlock()
        // 拖动：小幅变化**直写设备**，不做插值。
        //
        // 之前每个拖动采样都启动指数插值（时间常数 55ms），手指快速扫过 5×→100× 时
        // 画面要追 3–6 帧才跟上，读数已经 100× 而画面还在 40×——用户说的
        // "映射的倍数不对应镜头"、"一卡一抽"都有这一份。小幅变化直写，设备本身
        // 在帧间连续插值，看起来就是平滑的；只有点刻度/大跳变（≥1.8×）才走插值。
        let ratio = abs(log(max(0.01, target) / max(0.01, previous)))
        if ratio > 0.6 {
            sessionQueue.async { self.startZoomTicker() }
        } else {
            sessionQueue.async {
                // 直写前必须把插值器停掉：否则 ticker 还拿着旧目标往回拉，
                // 直写和插值两个源同时写 videoZoomFactor，画面就会来回抽。
                self.stopZoomTicker()
                self.zoomInterpApplied = target
                self.setZoomInternal(target, publishUI: false)
                // 胶囊上的「镜头 + 倍数」必须跟手：publishUI=false 时界面是不刷的，
                // 这里单独补一次节流读数，长按滑动和轮盘拖动时数字都实时变。
                self.publishDraggingReadout(target)
            }
        }
    }

    /// 拖动/门控期间刷新胶囊读数：镜头名取硬件**当前真正在用的 constituent**，倍数取手指目标。
    private func publishDraggingReadout(_ display: CGFloat) {
        let now = CACurrentMediaTime()
        if now - lastReadoutAt < 0.05 { return }
        lastReadoutAt = now
        let device = videoDeviceInput?.device
        let activeType = device.flatMap { Self.activeConstituentType(of: $0) }
        let name = activeType.map { Self.constituentName($0) } ?? ZoomLens.lens(forDisplay: display).title
        let desc = "\(name) \(String(format: "%.1f", display))×"
        DispatchQueue.main.async {
            if abs(self.displayZoom - display) > 0.0005 { self.displayZoom = display }
            if self.activeLensDescription != desc { self.activeLensDescription = desc }
            // 实时超清按"此刻滑到的焦段"实时开关（>10× 开、<9× 关），不等松手。
            // 视频输出是常挂的，开关只切渲染，不动采样管线，所以拖动中切也不重配会话。
            self.updateRealtimeSuperResIfNeeded()
        }
    }

    private func drainZoomRequests() {
        // 松手落点直接写设备，先把拖动期残留的插值停掉，免得两个源抢着写。
        stopZoomTicker()
        while true {
            zoomLock.lock()
            let next = zoomRequests.next()
            let publish = pendingPublishUI
            pendingPublishUI = false
            zoomLock.unlock()
            guard let requested = next else {
                // 队列空了但还欠一次界面刷新（手指在两次采样之间离开时会走到这里）。
                if publish { publishZoomState() }
                return
            }
            // 点档位 / 松手落点：大跳变也走逐帧推进，不再硬写。
            // 硬写 videoZoomFactor 跨 constituent（2.0 / 10.0）时系统要在硬件里换镜头，
            // 那一下会冻几帧，现场就是"5× 以上点任意倍数黑屏卡一下"。
            // 界面读数已经在 submitZoom 里落到目标值，这里只负责把设备平滑推过去。
            let current = currentDeviceDisplayZoom()
            let ratio = abs(log(max(0.01, requested) / max(0.01, current)))
            if ratio > 0.6 {
                zoomInterpTarget = requested
                if zoomTicker == nil {
                    zoomInterpApplied = current
                    startZoomTicker()
                }
            } else {
                zoomInterpApplied = requested
                setZoomInternal(requested, publishUI: publish)
            }
        }
    }

    // MARK: - 变焦插值（让每帧推进量均匀）

    /// 拖动目标值与已经写进设备的值。两者之间按预览帧率等比例收拢。
    private var zoomInterpTarget: CGFloat = 1
    private var zoomInterpApplied: CGFloat = 1
    private var zoomTicker: DispatchSourceTimer?

    /// 从别的 App 切回相机后的第一次手势：滑动只跟读数，松手才落镜头与倍率。
    /// 用户原话「每次只要从其他软件切回相机，必须要左右滑完或者变焦轮盘完松手才切换焦段和镜头」。
    /// 刚回前台预览层刚重连、主用 constituent 还在跳，这时候跟手连续换 constituent 会闪一下。
    /// 拖动中刷新胶囊读数的节流时间戳（1/20 秒一次足够肉眼跟手）。
    private var lastReadoutAt: CFTimeInterval = 0

    /// 从别的 App 切回相机后的第一次手势：滑动过程只跟读数，松手才真正落镜头与倍率。
    ///
    /// 用户的要求是「切回相机以后，必须左右滑完/轮盘滑完松手才切焦段和镜头」。
    /// 刚回前台时预览层刚重连、`activePrimaryConstituentDevice` 还在跳，
    /// 这时候跟着手指连续切 constituent 会出现一次画面重置的观感；等这一下手势结束
    /// 再一次落定，回来第一下就不会闪。
    /// 运行时读「当前主用 constituent 是哪颗镜头」。
    ///
    /// 这个属性在 SDK 里改过名（`activePrimaryConstituentDevice` → `activePrimaryConstituent`），
    /// 直接写符号名会在某个 Xcode 版本里变成编译错误（"'…' has been renamed to '…'"），
    /// 而 iOS 16 / 17 的真机上又只有旧名字。所以这里用 selector 读，两代名字都试一遍，
    /// 编译期完全不绑定符号，运行期谁在就用谁。
    private static func activeConstituentType(of device: AVCaptureDevice) -> AVCaptureDevice.DeviceType? {
        for name in ["activePrimaryConstituent", "activePrimaryConstituentDevice"] {
            let selector = NSSelectorFromString(name)
            guard device.responds(to: selector), let value = device.perform(selector) else { continue }
            if let constituent = value.takeUnretainedValue() as? AVCaptureDevice {
                return constituent.deviceType
            }
        }
        return nil
    }

    /// 回到前台时的"只恢复倍率、不换镜头"重放。
    private func replayCurrentLensZoom() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let device = videoDeviceInput?.device else { return }
        let display = max(0.5, lastRequestedDisplay)
        let isVirtual = (virtualDevice != nil) && device === virtualDevice
        let base: CGFloat = isVirtual ? virtualDisplayBase : lockedLens.displayBase
        let maximumNative = max(1, device.maxAvailableVideoZoomFactor)
        let factor = min(maximumNative, max(1, display / max(0.1, base)))
        // 必须走设备级上限：虚拟多摄的 activeFormat.videoMaxZoomFactor 常被压到 1× 左右，
        // 用格式上限就会把回前台的倍率重放成 1×——用户看到的"切回来倍率没了"。
        applyNativeZoom(factor, on: device, smooth: false, useDeviceMaximum: true)
        let delivered = factor * base
        let previewScale = min(PreviewTransform.maxZoomScale, max(1, display / max(0.01, delivered)))
        if abs(currentPreviewScale - previewScale) > 0.01 {
            DispatchQueue.main.async { self.applyPreviewScale(previewScale) }
        }
    }

    /// 预览帧率决定推进频率：30fps 格式每 1/30 秒推一次，60fps 格式每 1/60 秒推一次。
    /// 之前是 16ms 定死，和 30fps 预览对不齐，会出现"跨两帧跳一大步、下一帧不动"的抽搐感。
    private var zoomTickInterval: TimeInterval {
        guard let device = videoDeviceInput?.device else { return 1.0 / 30.0 }
        let maxFPS = device.activeFormat.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
        return ZoomInterpolation.frameInterval(maxFrameRate: maxFPS)
    }

    /// 设备此刻真正交付的显示倍率（虚拟多摄按基准换算，物理镜头按该镜头的基准换算）。
    private func currentDeviceDisplayZoom() -> CGFloat {
        guard let device = videoDeviceInput?.device else { return lastRequestedDisplay }
        if let virtual = virtualDevice, device === virtual {
            return VirtualZoomMath.display(forFactor: device.videoZoomFactor, base: virtualDisplayBase)
        }
        return device.videoZoomFactor * lockedLens.displayBase
    }

    private func startZoomTicker() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard zoomTicker == nil else { return }
        let interval = zoomTickInterval
        // 起点必须取"设备此刻真正的倍率"：上次请求的目标可能从没落进设备
        // （拖动中途松手、或刚跨过镜头边界），拿它当起点会让第一帧就跳一下，
        // 观感正是"一抽一抽"里的那一下。
        zoomInterpApplied = max(0.5, currentDeviceDisplayZoom())
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.advanceZoomInterpolation(interval: interval) }
        timer.resume()
        zoomTicker = timer
    }

    private func stopZoomTicker() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let timer = zoomTicker else { return }
        timer.cancel()
        zoomTicker = nil
    }

    /// 指数收拢：每帧推进剩余差值的固定比例，时间常数约 55ms——跟手，但不抖。
    private func advanceZoomInterpolation(interval: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        zoomLock.lock()
        let target = zoomInterpTarget
        zoomLock.unlock()
        let step = ZoomInterpolation.step(from: zoomInterpApplied, to: target, interval: interval)
        zoomInterpApplied = step.value
        setZoomInternal(step.value, publishUI: false)
        if step.settled { stopZoomTicker() }
    }

    private func publishZoomState() {
        setZoomInternal(lastRequestedDisplay, publishUI: true)
    }

    private func resetZoomRequests() {
        zoomLock.lock()
        zoomRequests.reset()
        pendingPublishUI = false
        zoomLock.unlock()
        sessionQueue.async { self.stopZoomTicker() }
    }

    func setFlash() {
        flash.cycle()
        CameraHaptics.zoomTick()
        persistSettings()
    }

    /// 主界面像素档位直接从界面上选，走这个方法而不是各属性赋值，
    /// 这样每次点档位都会落盘，下次打开还是这一档。
    func selectResolution(_ resolution: OutputResolution) {
        let clamped = mode.clampResolution(resolution)
        switch mode {
        case .superPixel: superResolution = clamped
        case .macro: macroResolution = clamped
        default: standardResolution = clamped
        }
        persistSettings()
    }

    // MARK: - 记忆模式

    private func restorePersistedSettings() {
        guard let saved = CameraSettingsStore.load() else { return }
        rememberSettings = saved.remember
        guard saved.remember else { return }
        tuning = saved.tuning
        flash = FlashSetting(rawValue: saved.flashRaw) ?? .auto
        showGrid = saved.showGrid
        timerSeconds = saved.timerSeconds
        if let restoredMode = CaptureMode(rawValue: saved.modeRaw) { mode = restoredMode }
        standardResolution = OutputResolution(rawValue: saved.standardResolutionRaw) ?? .mp24
        superResolution = OutputResolution(rawValue: saved.superResolutionRaw) ?? .mp200
        macroResolution = OutputResolution(rawValue: saved.macroResolutionRaw) ?? .mp48
        let storedModel = saved.modelIDs["\(mode.rawValue)"]
        selectedModel = CameraSettingsStore.model(id: storedModel, for: mode) ?? mode.defaultModel
        // 各模式的模型记忆一起恢复，切模式时直接命中上次那只。
        for candidate in CaptureMode.allCases {
            if let stored = saved.modelIDs["\(candidate.rawValue)"],
               let model = CameraSettingsStore.model(id: stored, for: candidate) {
                selectedModels[candidate] = model
            }
        }
    }

    func persistSettings() {
        var modelIDs: [String: String] = [:]
        for (modeKey, model) in selectedModels { modelIDs["\(modeKey.rawValue)"] = model.id }
        modelIDs["\(mode.rawValue)"] = selectedModel.id
        let payload = PersistedCameraSettings(
            remember: rememberSettings,
            tuning: tuning,
            modeRaw: mode.rawValue,
            standardResolutionRaw: standardResolution.rawValue,
            superResolutionRaw: superResolution.rawValue,
            macroResolutionRaw: macroResolution.rawValue,
            modelIDs: modelIDs,
            flashRaw: flash.rawValue,
            showGrid: showGrid,
            timerSeconds: timerSeconds)
        CameraSettingsStore.save(payload)
        if !rememberSettings { CameraSettingsStore.clear() }
    }

    /// 重试存相册：相册写入那条链失败时，用已经落盘的母版再走一遍完整回退。
    /// 用户只要点了这个按钮，就再试五级链路，不会因为上一次 3301 而永远卡住。
    func retrySaveToLibrary() {
        guard let url = lastBackupURL else {
            statusMessage = "没有可重试的母版文件，请重新拍一张"
            return
        }
        statusMessage = "正在重试写入系统相册…"
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = await PhotoLibrarySaver.save(fileURL: url)
            await MainActor.run {
                guard let self else { return }
                if let warning = outcome.warning {
                    self.statusMessage = warning
                } else {
                    self.statusMessage = "已存入系统相册"
                    CameraHaptics.saved()
                }
            }
        }
    }

    /// 恢复默认设置：清掉记忆、参数回到出厂值，界面立刻可见。
    func resetToDefaults() {
        CameraSettingsStore.clear()
        tuning = CaptureTuning()
        mode = .photo
        standardResolution = .mp24
        superResolution = .mp200
        macroResolution = .mp48
        selectedModel = CaptureMode.photo.defaultModel
        selectedModels.removeAll()
        flash = .auto
        showGrid = true
        timerSeconds = 0
        rememberSettings = true
        resetZoomRequests()
        let value = tuning
        sessionQueue.async {
            self.sessionMode = .photo
            self.applyDeviceTuning(value)
            self.setZoomInternal(1)
        }
        persistSettings()
        statusMessage = "已恢复默认设置"
        CameraHaptics.saved()
    }

    func updateExposureBias(_ value: Float) {
        tuning.exposureBias = value
        applyTuning()
    }

    func applyTuning() {
        let value = tuning
        persistSettings()
        sessionQueue.async { self.applyDeviceTuning(value) }
    }

    func capturePhoto() {
        guard !isCapturing, isSessionRunning, !authorizationDenied else { return }
        isCapturing = true
        // 拍摄期间先把实时超清的视频流摘掉，别让两路同时吃 session 和内存。
        updateRealtimeSuperResIfNeeded()
        UIApplication.shared.isIdleTimerDisabled = true
        processingProgress = 0
        lastReportedProgress = 0
        lastBackupURL = nil
        statusMessage = timerSeconds > 0 ? "等待 \(timerSeconds) 秒" : "正在拍摄"
        CameraHaptics.shutter()
        // 原生 48MP 镜头采样时，超分母版不低于 48MP：用户选的 12/24 档就直接从 48MP 上采样，
        // 更高档位（50/64/100/200）仍按用户选择输出。
        let captureResolution: OutputResolution = {
            guard samplingIsHighRes, mode != .moon, currentResolution.rawValue < 48 else { return currentResolution }
            return .mp48
        }()
        var options = ProcessingOptions(
            mode: mode,
            resolution: captureResolution,
            model: selectedModel,
            tuning: tuning,
            extraDigitalCrop: extraDigitalCrop,
            displayZoom: displayZoom,
            nativeZoom: nativeZoom,
            moonPhasePriority: tuning.moonPhasePriority
        )
        // 快门那一刻就把方向定下来：横拍给 0/180，竖拍给 90，倒拿给 270。
        // 后面既写进输出连接，也交给后处理做"画幅跟方向一致"的兜底。
        options.captureAngle = Int(currentCaptureAngle())
        // 极致防抖：把快门这一瞬间的残余抖动交给后处理再反向校一次，
        // 预览里看到的稳定和成片保持一致。
        if motionStabilizer.isRunning {
            let sample = motionStabilizer.snapshot()
            // 成片用与预览完全相同的增益：预览里看到多稳，成片就是多稳。
            let gain = CGFloat(tuning.stabilizationLevel.profile.gain(displayZoom: displayZoom))
            options.motionCorrection = CGPoint(x: sample.offset.x * gain, y: sample.offset.y * gain)
            options.motionRoll = Double(sample.roll) * Double(gain)
            options.stabilizationLevel = tuning.stabilizationLevel
        }
        // 默认单帧：拍照／超级像素／超级微距一律只拍一张，拍完立刻走
        // 「去噪 → 边缘锐化 → AI 超清 → 收尾锐化 → 边缘细节回注」，与 v2.2 行为一致。
        // 只有设置里手动打开「多帧合成（5 帧）」才会连拍 5 帧做配准平均；
        // 超级月亮不受此开关影响，恒为三帧——那不是降噪手段，是月亮对齐算法需要多帧。
        // 极致防抖不再靠连拍：它走传感器实时反向抵消（预览与成片各校一次），
        // 所以这里仍是单帧快出，不额外增加拍摄延迟。
        let count = mode == .moon ? 3 : (tuning.multiFrameFusionEnabled ? 5 : 1)
        captureTask?.cancel()
        captureTask = Task { [weak self] in
            guard let self else { return }
            if self.timerSeconds > 0 {
                for remaining in stride(from: self.timerSeconds, through: 1, by: -1) {
                    if Task.isCancelled { return }
                    await MainActor.run { self.statusMessage = "\(remaining) 秒后拍摄" }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            if Task.isCancelled { return }
            await MainActor.run {
                if self.mode == .moon {
                    self.statusMessage = "正在拍摄月亮对齐帧"
                } else if count > 1 {
                    self.statusMessage = "正在连拍 \(count) 帧（多帧合成已开启）"
                } else {
                    self.statusMessage = "正在拍摄"
                }
            }
            self.enqueueCapture(options: options, count: count)
        }
    }

    private func enqueueCapture(options: ProcessingOptions, count: Int) {
        photoDelegateQueue.async {
            let groupID = UUID()
            let group = CaptureGroup(options: options, expected: count)
            self.groups[groupID] = group
            self.sessionQueue.async {
                guard self.videoDeviceInput != nil else {
                    self.finishGroupWithError(groupID, CameraError.deviceUnavailable)
                    return
                }
                // 不再校验“目标原生镜头是否就位”：直接拍，拍完照常跑超分。
                // 单帧模式下最怕按下快门那一瞬间硬件变焦还没停稳——那一帧的裁切窗口是错的，
                // 后面无论怎么超分都带位移模糊。5× 以上且开了“高倍率防抖”时把这段等待放宽到 0.8 秒。
                if let device = self.videoDeviceInput?.device, device.isRampingVideoZoom {
                    let wantsLongSettle = options.tuning.highZoomEISEnabled
                        && max(options.displayZoom, options.nativeZoom) >= 5
                    let deadline = Date().addingTimeInterval(wantsLongSettle ? 0.8 : 0.4)
                    while device.isRampingVideoZoom && Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.02)
                    }
                }
                // 拍摄母版按档位决定：只有 1× 主摄走 48MP，其余固定 12MP。
                _ = self.prepareHighResolutionCapture(display: options.displayZoom, mode: options.mode)
                // 快门按下前先认一次方向：横拿出横幅、竖拿出竖幅、倒拿出正立画面。
                self.applyCaptureRotationAngle(CGFloat(options.captureAngle))
                for _ in 0..<count {
                    guard let settings = self.makePhotoSettings(options: options) else {
                        self.finishGroupWithError(groupID, CameraError.captureSettingsUnavailable)
                        return
                    }
                    self.photoDelegateQueue.async {
                        self.photoGroupIDs[settings.uniqueID] = groupID
                    }
                    self.photoOutput.capturePhoto(with: settings, delegate: self)
                }
            }
        }
    }

    private static func requestCameraAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .video) { continuation.resume(returning: $0) }
            }
        default: return false
        }
    }

    private func configureSession() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo

        // v12.1：默认接虚拟多摄。物理方案换 input 是 removeInput + addInput，
        // 真机上是 100–300ms 断流（"每次切换镜头都短暂黑屏"），这是结构性的，遮罩也盖不住；
        // 虚拟多摄的镜头交接在同一管线内部完成，帧不断。基准与触顶两个老问题已在
        // calibrateVirtualBaseIfNeeded / applyVirtualZoom 里解决。physicalDevices 仍然要扫描，
        // 月光/微距要按物理镜头取采样尺寸，虚拟设备拿不到。
        physicalDevices = Self.discoverLenses()
        let device: AVCaptureDevice?
        // 超级微距锁超广角、超级月亮锁长焦：这两种模式恒用单颗物理镜头，
        // 绝不接虚拟多摄（否则"月亮模式只能调用长焦"就做不到，自适应开关还会偷偷换镜头）。
        if sessionMode != .macro, sessionMode != .moon,
           CameraZoomMapping.usesVirtualCamera(nonlinear: tuning.nonlinearZoomEnabled,
                                              adaptive: tuning.adaptiveLensEnabled,
                                              legacyNonlinear: tuning.legacyNonlinearZoom) {
            // 非线性变焦 / 自适应镜头：整机改接虚拟多摄像，镜头交接全交给 AVFoundation。
            // 微距模式例外：它必须"只用超广角"，虚拟多摄会在 2× 以上自己切主摄，所以走物理镜头。
            // 这颗设备自己就是"多摄"，所以 0.5×–上限 之间是连续光学+数字的混合推近，不跳。
            let virtual = Self.discoverVirtualCamera()
            virtualDevice = virtual
            device = virtual
                ?? physicalDevices[.wide]
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        } else {
            // 分段锁镜头：只连物理镜头，虚拟多摄不参与，跨段直接换 input。
            // 微距模式直接挂超广角，避免"先装主摄再切超广角"多一次断流。
            virtualDevice = nil
            if sessionMode == .macro {
                device = physicalDevices[.ultraWide]
                    ?? AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
                    ?? physicalDevices[.wide]
            } else {
                device = physicalDevices[.wide]
                    ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    ?? AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
            }
        }
        guard let device else {
            DispatchQueue.main.async { self.statusMessage = "未找到可用后置相机" }
            return
        }
        // 自适应镜头：让系统按光线、对焦距离和视场在超广角 / 主摄 / 长焦之间自己切，
        // 包括贴脸时自动落超广角做微距。非线性变焦只要求交接平滑，这一段不额外放开。
        if let virtualDevice,
           CameraZoomMapping.usesVirtualCamera(nonlinear: tuning.nonlinearZoomEnabled,
                                              adaptive: tuning.adaptiveLensEnabled,
                                              legacyNonlinear: tuning.legacyNonlinearZoom) {
            // 只在倍率变化时切 constituent：不许系统按光线自作主张换镜头，
            // 否则用户按倍率选到的镜头会被暗中换掉（"1× 又不是主摄了"）。
            virtualDevice.setPrimaryConstituentDeviceSwitchingBehavior(
                .restricted,
                restrictedSwitchingBehaviorConditions: [.videoZoomChanged]
            )
        }
        lockedLens = .wide

        if videoDeviceInput?.device != device {
            if let old = videoDeviceInput { session.removeInput(old); videoDeviceInput = nil }
            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else { throw CameraError.deviceUnavailable }
                session.addInput(input)
                videoDeviceInput = input
            } catch {
                DispatchQueue.main.async { self.statusMessage = "相机输入配置失败" }
                return
            }
        }

        // 首次装配也把预览抬到 60fps：变焦过渡的段数上限就是预览帧率。
        preferHighPreviewFrameRate(on: device)

        if session.outputs.contains(photoOutput) == false {
            guard session.canAddOutput(photoOutput) else { return }
            session.addOutput(photoOutput)
        }
        photoOutput.maxPhotoQualityPrioritization = .quality
        // 物理镜头方案没有“虚拟设备基准”问题：1.0 就是这颗镜头自己的光学视野。
        deviceUnit = 1
        // 直方图按设置里的开关决定是否统计；不额外增删视频输出，避免重配会话。
        histogramFlag = tuning.showHistogram
        if #available(iOS 16.0, *) {
            var seen = Set<Int>()
            var dims: [CMVideoDimensions] = []
            for format in device.formats {
                for dimension in format.supportedMaxPhotoDimensions {
                    let key = Int(dimension.width) << 20 | Int(dimension.height)
                    if seen.insert(key).inserted { dims.append(dimension) }
                }
            }
            dims.sort { area($0) < area($1) }
            // 只用约 12MP 的“变焦友好”尺寸：48MP 格式会把 videoMaxZoomFactor 压到 1× 左右，
            // 变焦时反复切换采集尺寸会重配置 session，高倍档位直接卡死甚至被系统杀掉。
            // 高像素成片改由超分 + 上采样产出，绝不为了像素数去动采集格式。
            zoomPhotoDimensions = dims.min { abs(area($0) - 12_000_000) < abs(area($1) - 12_000_000) }
            // 原生 48MP 尺寸（8064×6048 一类），只在原生镜头档位按需启用。
            highResolutionDimensions = dims.last(where: { area($0) >= 40_000_000 })
            if let target = zoomPhotoDimensions {
                photoOutput.maxPhotoDimensions = target
            }
            // 基准格式必须同时满足两件事：支持 12MP 输出尺寸、允许大范围变焦。
            // 取不到就退回当前 activeFormat，绝不切到不能变焦的格式上。
            let zoomCandidates = device.formats.filter { format in
                guard let zoom = zoomPhotoDimensions else { return false }
                return format.supportedMaxPhotoDimensions.contains {
                    $0.width == zoom.width && $0.height == zoom.height
                }
            }
            // 取景框清晰度的关键是 activeFormat 的采集视野：只挑 formatDescription 已经是全幅
            // （≥8MP）的格式。以前按 videoMaxZoomFactor 最大来挑，会选到 1080p 一类的裁剪视频格式
            // ——变焦范围是大了，但预览层拿到的就是裁切后的低分辨率画面，看起来就是一片糊。
            let fullField = zoomCandidates.filter { Self.isFullField($0) }
            baseCaptureFormat = fullField.max { $0.videoMaxZoomFactor < $1.videoMaxZoomFactor }
                ?? fullField.first
                ?? zoomCandidates.max { $0.videoMaxZoomFactor < $1.videoMaxZoomFactor }
                ?? device.activeFormat
            highResCaptureFormat = device.formats
                .filter { format in
                    let size = format.formatDescription.dimensions
                    let ratio = Double(size.width) / Double(max(1, size.height))
                    return abs(ratio - 4.0 / 3.0) < 0.03
                        && format.supportedMaxPhotoDimensions.contains { area($0) >= 40_000_000 }
                }
                .max { area($0.formatDescription.dimensions) < area($1.formatDescription.dimensions) }
        }
        if photoOutput.isAutoDeferredPhotoDeliverySupported {
            photoOutput.isAutoDeferredPhotoDeliveryEnabled = true
        }
        // 视频输出**常驻挂载**。
        //
        // 以前它是按需挂/摘的（进 10× 开实时超清就 addOutput、退回 7× 就 removeOutput），
        // 每挂一次、摘一次都是一次 session 重配，预览层跟着重排——用户报的
        // "就算不切镜头也黑屏"、"滑到某个焦段画面闪一下"正是这条。
        // 常驻之后，拖动/切焦段这条路径上再没有任何 beginConfiguration。
        // 代价只是每帧把 CMSampleBuffer 交给 delegate 判一次 flag（不做处理就直接 return）。
        if !videoOutputAttached, session.outputs.contains(videoOutput) == false,
           session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            videoOutputAttached = true
        }
        if let connection = photoOutput.connection(with: .video) {
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .auto
            }
        }
        applyDeviceTuning(tuning)
    }

    private func makePhotoSettings(options: ProcessingOptions) -> AVCapturePhotoSettings? {
        guard let device = videoDeviceInput?.device else { return nil }
        let codec: AVVideoCodecType = options.tuning.jpegInsteadOfHEIF ? .jpeg : .hevc
        guard photoOutput.availablePhotoCodecTypes.contains(codec) else { return nil }
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
        settings.photoQualityPrioritization = .quality
        if #available(iOS 16.0, *) {
            // 采集尺寸由 prepareHighResolutionCapture 按档位决定（原生镜头 48MP，其余 12MP），
            // 这里直接沿用输出上已生效的尺寸，避免 settings 与 session 状态不一致。
            settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        } else {
            settings.isHighResolutionPhotoEnabled = false
        }
        settings.isAutoStillImageStabilizationEnabled = photoOutput.isStillImageStabilizationSupported
        if device.hasFlash, options.mode != .moon {
            switch flash {
            case .auto: settings.flashMode = .auto
            case .on: settings.flashMode = device.isFlashAvailable ? .on : .auto
            case .off: settings.flashMode = .off
            }
        } else {
            settings.flashMode = .off
        }
        if device.isFlashAvailable == false && settings.flashMode == .on { settings.flashMode = .off }
        return settings
    }

    /// 5× 交接静止带：显示倍率 4.6–5.4 时设备端固定在带下沿（低于 switchOver 点），
    /// 视觉上由预览层放大 1.0–1.17 倍补足。整段拖动里设备最多切换一次，绝不每帧来回切。
    private static let handoffBand: ClosedRange<CGFloat> = 4.6...5.4
    private var handoffHoldDevice: CGFloat?
    /// 三颗物理镜头（0.5× / 1× / 5×）与当前锁定的那一颗。
    /// 锁定后只改这颗镜头的设备变焦，不换 input、不裁切、不自动切镜头。
    /// 虚拟多摄的显示基准（起流后由 calibrateVirtualBaseIfNeeded 实测修正）。
    private var virtualBaseStored: CGFloat = VirtualZoomMath.defaultBase
    private var virtualBaseCalibrated = false
    private var physicalDevices: [ZoomLens: AVCaptureDevice] = [:]
    /// 非线性变焦打开时连的那颗虚拟多摄（triple / dual wide）。关闭时为 nil。
    private var virtualDevice: AVCaptureDevice?
    /// 上一次真正写进虚拟设备的内部倍率，用来判断这一次有没有跨过 constituent 切换点。
    private var lastVirtualFactor: CGFloat = 1

    /// 虚拟多摄自报的 constituent 切换点（内部倍率坐标）。拿不到就给空数组，绝不猜。
    static func switchFactors(of device: AVCaptureDevice) -> [CGFloat] {
        device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
    }

    static func crossesSwitchPoint(from: CGFloat, to: CGFloat, points: [CGFloat]) -> Bool {
        guard !points.isEmpty, abs(from - to) > 0.0001 else { return false }
        let lo = min(from, to), hi = max(from, to)
        return points.contains { $0 > lo && $0 <= hi }
    }
    private var lockedLens: ZoomLens = .wide
    private var pendingPublishUI = false
    private var currentPreviewScale: CGFloat = 1
    weak var previewView: PreviewUIView?

    // MARK: - 拍摄方向识别

    /// 设备真实姿态 → 照片输出的旋转角度。iOS 17 起官方推荐 `RotationCoordinator`：
    /// 竖拿约 90°、横拿 0°/180°、倒拿 270°，还带地平线微倾斜补偿。方向要跟着持机方式变：
    /// 横着拿存出来就是横的宽幅，竖着拿存出来就是竖的高幅，而不是一律竖拍。
    /// 关键点：coordinator 必须拿真实的预览层来建，传 nil 时它只会给默认角（等于又回到固定竖拍）。
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationCoordinatorDeviceID: String?
    private weak var previewLayerRef: AVCaptureVideoPreviewLayer?

    /// 主线程调用：拿当前应该写入输出连接的旋转角（0 / 90 / 180 / 270）。
    func currentCaptureAngle() -> CGFloat {
        guard tuning.autoRotatePhotoEnabled else { return 90 }
        rebuildRotationCoordinatorIfNeeded()
        return rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? Self.fallbackRotationAngle()
    }

    /// 预览方向角（主线程）：只跟"设备姿态"走，不跟"地平线"走。
    ///
    /// 之前这里取 `videoRotationAngleForHorizonLevelPreview`：它会为了把地平线拉平
    /// 输出一个任意角度，而 10× 以上切到长焦 constituent 后这个角会突然跳到 0/180，
    /// 竖着的取景框里画面就整幅转了 90°。拍照那一刻连接被写死 90°，所以按下快门
    /// 看起来又正常，处理完回到预览又转回来——用户报的"10 倍之后突然旋转 90°、
    /// 拍照时恢复、处理完又回去"整条链都在这里。
    ///
    /// 预览只认屏幕姿态（横持 0/180、竖持 90），与长焦、倍率、镜头都无关；
    /// 成片画幅仍由 `currentCaptureAngle()` 的 RotationCoordinator 决定，两边不冲突。
    func previewRotationAngle() -> CGFloat? {
        guard Thread.isMainThread else { return nil }
        return Self.fallbackRotationAngle()
    }

    private func rebuildRotationCoordinatorIfNeeded() {
        guard let device = videoDeviceInput?.device else {
            rotationCoordinator = nil
            rotationCoordinatorDeviceID = nil
            return
        }
        guard rotationCoordinator == nil || rotationCoordinatorDeviceID != device.uniqueID else { return }
        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayerRef)
        rotationCoordinatorDeviceID = device.uniqueID
    }

    /// 必须在 sessionQueue 上调用：把输出连接转到这次拍摄算好的角度。
    /// 角度在按快门那一刻（主线程）就算好了，这里只负责写进去——横拍连接是 0/180，
    /// AVFoundation 便按横幅出片，存下来自然是横的。
    private func applyCaptureRotationAngle(_ angle: CGFloat) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let connection = photoOutput.connection(with: .video) else { return }
        let normalized = Self.normalizedAngle(angle)
        guard connection.isVideoRotationAngleSupported(normalized),
              abs(connection.videoRotationAngle - normalized) > 0.5 else { return }
        connection.videoRotationAngle = normalized
    }

    /// 把任意角度归到 0 / 90 / 180 / 270，避免连接收到 89.6° 这种值后拒绝或出歪图。
    private static func normalizedAngle(_ angle: CGFloat) -> CGFloat {
        let quarter = (angle / 90).rounded()
        let wrapped = quarter.truncatingRemainder(dividingBy: 4)
        let positive = wrapped < 0 ? wrapped + 4 : wrapped
        return positive * 90
    }

    /// 兜底：RotationCoordinator 不可用时按设备朝向推一个角度。
    private static func fallbackRotationAngle() -> CGFloat {
        switch UIDevice.current.orientation {
        case .portraitUpsideDown: return 270
        case .landscapeRight: return 180
        case .landscapeLeft: return 0
        default: return 90
        }
    }

    /// 取景框点按 → 设备归一化坐标。UI 只递屏幕点，换算全在这里做。
    func devicePoint(fromPreviewPoint point: CGPoint) -> CGPoint? {
        guard let previewView else { return nil }
        return previewView.devicePoint(from: point)
    }

    /// UI 侧的屏幕点（相对取景框）直接点按对焦。
    func focusFromPreview(point: CGPoint) {
        guard let devicePoint = devicePoint(fromPreviewPoint: point) else { return }
        focus(atDevicePoint: devicePoint)
    }

    /// UI 侧长按锁定对焦。
    func lockFocusFromPreview(point: CGPoint) {
        guard let devicePoint = devicePoint(fromPreviewPoint: point) else { return }
        lockFocus(atDevicePoint: devicePoint)
    }

    func attachPreview(_ view: PreviewUIView) {
        previewView = view
        // 记下真实预览层：RotationCoordinator 只有拿到它才会给出真正跟着持机方向变的角度。
        previewLayerRef = view.previewLayer
        rebuildRotationCoordinatorIfNeeded()
        let scale = currentPreviewScale
        view.applyZoomScale(scale)
    }

    private func applyPreviewScale(_ scale: CGFloat) {
        let changed = abs(scale - currentPreviewScale) > 0.001
        currentPreviewScale = scale
        // 缩放没变就不推主线程：拖动时这个函数会被调用几十次/秒，
        // 每次都派发一次主线程任务会把渲染队列挤满，反而掉帧。
        guard changed else { return }
        // 只改 CALayer 的仿射变换，走 CATransaction 关动画，完全绕开 SwiftUI 状态。
        pushPreviewTransform()
    }

    // MARK: - 变焦交互期间让路

    /// 拖动变焦期间暂停实时超清的整帧处理：图像管线与变焦写入同时抢算力，画面就会一卡一抽。
    /// 抬手后 0.45 秒自动恢复，贴图重新接上。
    private var zoomInteractionTimer: Timer?
    private var lastZoomInteractionAt: CFTimeInterval = 0
    private(set) var isZoomInteracting = false

    /// 只在交互起点做一次重活（撤贴图、暂停增强），之后每 60Hz 的调用只是一次时间戳写入，
    /// 不会反复创建 Timer——那本身就会把主线程拖慢。
    private func markZoomInteraction() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.markZoomInteraction() }
            return
        }
        lastZoomInteractionAt = CACurrentMediaTime()
        guard !isZoomInteracting else { return }
        isZoomInteracting = true
        realtimeEnhancer.isPaused = true
        // 先撤掉贴图，露出原生预览：低分辨率但绝对跟手，松手后再把超清贴回去。
        previewView?.showEnhanced(nil)
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard CACurrentMediaTime() - self.lastZoomInteractionAt >= 0.45 else { return }
            self.zoomInteractionTimer?.invalidate()
            self.zoomInteractionTimer = nil
            self.isZoomInteracting = false
            self.realtimeEnhancer.isPaused = false
            self.updateRealtimeSuperResIfNeeded()
        }
        RunLoop.main.add(timer, forMode: .common)
        zoomInteractionTimer = timer
    }

    // MARK: - 极致防抖（传感器反向抵消）

    private let motionStabilizer = MotionStabilizer()
    private var motionTimer: Timer?

    /// 20× 以上、设置里打开时才跑传感器；其余档位直接关掉，省电也省热。
    func refreshMotionStabilization() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.refreshMotionStabilization() }
            return
        }
        // 迟滞 + 拖动中不启动：普通模式进 5×、退 4×；月亮模式进 20×、退 16×。
        // CMMotionManager 的启停是几十毫秒级的系统调用，阈值每蹭一次就开关一遍，画面直接顿住。
        let moonMode = mode == .moon
        let enter = moonMode ? Self.moonStabilizationZoomThreshold : Self.stabilizationZoomThreshold
        let exit = moonMode ? Self.moonStabilizationReleaseZoomThreshold : Self.stabilizationReleaseZoomThreshold
        let gate = motionStabilizer.isRunning ? exit : enter
        let wanted = tuning.extremeStabilizationEnabled
            && !tuning.legacyStabilization
            && displayZoom >= gate
            && !(isZoomInteracting && !motionStabilizer.isRunning)
        // 档位参数每次都推一遍：设置里换档后不需要重启传感器，下一帧就换特性。
        motionStabilizer.apply(tuning.stabilizationLevel.profile)
        if wanted, !motionStabilizer.isRunning {
            motionStabilizer.start()
            let timer = Timer(timeInterval: 1.0 / tuning.stabilizationLevel.profile.refreshHz,
                              repeats: true) { [weak self] _ in
                self?.pushPreviewTransform()
            }
            RunLoop.main.add(timer, forMode: .common)
            motionTimer = timer
        } else if !wanted, motionStabilizer.isRunning {
            motionStabilizer.stop()
            motionTimer?.invalidate()
            motionTimer = nil
        }
        pushPreviewTransform()
    }

    /// 把"变焦放大 × 传感器反向抵消"合成一次写进预览层。
    private func pushPreviewTransform() {
        guard Thread.isMainThread else { return }
        // 回退 1.0.1 的防抖：1.0.1 根本没有预览层推移，稳定完全交给
        // `preferredVideoStabilizationMode`。高倍率下我们的"反向推移"会把残余抖动
        // 连画质一起放大（用户：高倍率防抖不如 1.0.1），所以这里直接不推：
        // 增益归零、余量归零、画面只保留当前变焦倍数。
        // 非线性变焦与自适应镜头都走同一个入口，因此同样吃到这一项。
        if tuning.legacyStabilization {
            previewView?.applyZoomScale(
                currentPreviewScale,
                motion: .zero,
                roll: 0,
                maxScale: PreviewTransform.maxZoomScale,
                motionLimit: PreviewTransform.motionLimit
            )
            return
        }
        let stabilising = motionStabilizer.isRunning
        let sample = stabilising ? motionStabilizer.snapshot() : MotionStabilizer.Sample()
        // 旧公式是 displayZoom/20 再封 1.6：5× 时增益只有 0.25，几乎等于没补偿——
        // 这正是用户说的"5× 以上太抖"。现在按档位给的增益曲线走，
        // 5× 就有 0.35–1.35 的补偿（档位越高越强），200× 封在 0.8–2.6。
        let profile = tuning.stabilizationLevel.profile
        let gain = stabilising ? CGFloat(profile.gain(displayZoom: displayZoom)) : 0
        // 要平移就得先放大出余量：否则反推位移会把画面推出取景框、四周露黑边。
        // 余量取"本档最大抵消量"，最多 18%（硬顶），倍率越高余量也随之变大。
        // 抵消幅度按"本档上限"直接生效，不再乘增益打折：5× 的 gain 本来就只有 1 左右，
        // 再乘一遍会让"超强"档在低倍率和"轻微"档拉不开差距——五档就成了摆设。
        let maxOffset = CGFloat(profile.limit) * max(1, gain)
        let room = min(PreviewTransform.motionLimitHardCap, max(0, maxOffset))
        let steadyScale = currentPreviewScale * (1 + 2 * room)
        previewView?.applyZoomScale(
            steadyScale,
            motion: CGPoint(x: sample.offset.x * gain, y: sample.offset.y * gain),
            roll: sample.roll * gain,
            maxScale: PreviewTransform.maxZoomScale * (1 + 2 * room),
            motionLimit: max(PreviewTransform.motionLimit, room)
        )
    }

    // MARK: - 实时 AI 超清望远

    /// 只有放大到 30× 以上、且设置里开着、且不在月亮模式时才接视频流。
    func updateRealtimeSuperResIfNeeded() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.updateRealtimeSuperResIfNeeded() }
            return
        }
        // 迟滞：进 10×、退 7×。原来进出同一个阈值，手指在 10× 上下来回蹭就会
        // 反复增删视频输出、反复重配会话，观感是明显的「抽一下」。
        let gate = realtimeSuperResActive
            ? Self.realtimeSuperResExitZoomThreshold
            : Self.realtimeSuperResZoomThreshold
        // 拖动过程中不新开实时超清：一次重配就是一次可见的卡顿，等松手再判定。
        let wants = tuning.realtimeSuperResEnabled
            && mode != .moon
            && displayZoom >= gate
            && isSessionRunning
            && !isCapturing
        guard wants != realtimeSuperResActive else {
            if !wants { realtimeSuperResNote = "" }
            return
        }
        realtimeSuperResActive = wants
        realtimeActiveFlag = wants
        realtimeEnhancer.selectedModelID = tuning.realtimeSuperResModelID
        if wants {
            configureRealtimeCallbacks()
            realtimeSuperResNote = "正在接入实时超清…"
        } else {
            realtimeSuperResNote = ""
            previewView?.showEnhanced(nil)
            realtimeEnhancer.reset()
        }
        // 月亮模式也要视频流：只是为了让左下角的月相标签能读实时画面，
        // 与实时超清共用同一条 output，退出月亮模式时一起摘掉。
        let wantsProbe = mode == .moon && isSessionRunning && !isCapturing
        moonProbeFlag = wantsProbe
        // 视频输出已常驻，这里不再增删 output（增删就是一次可见的黑屏），只改 flag。
        _ = wantsProbe
    }

    /// 取景框上方胶囊的开关。
    func toggleRealtimeSuperRes() {
        tuning.realtimeSuperResEnabled.toggle()
        applyTuning()
        updateRealtimeSuperResIfNeeded()
        CameraHaptics.zoomTick()
    }

    private func configureRealtimeCallbacks() {
        realtimeEnhancer.onResult = { [weak self] image, note, fps in
            guard let self else { return }
            self.previewView?.showEnhanced(image)
            if image != nil {
                self.realtimeSuperResNote = String(format: "%@ · %.1f fps", note, fps)
            } else {
                self.realtimeSuperResNote = ""
            }
        }
    }

    private func setVideoOutputAttached(_ attached: Bool) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard attached != videoOutputAttached else { return }
        // 增删 output 会让 AVFoundation 重排预览层；先复位几何，配置完再复位一次，
        // 否则之前写入的放大变换与新的层几何叠加，画面会缩成三分之一并贴边。
        DispatchQueue.main.async { self.previewView?.resetPreviewGeometry() }
        if attached {
            session.beginConfiguration()
            let added = session.canAddOutput(videoOutput)
            if added {
                session.addOutput(videoOutput)
                videoOutput.alwaysDiscardsLateVideoFrames = true
                if let connection = videoOutput.connection(with: .video),
                   connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
            }
            session.commitConfiguration()
            guard added else { return }
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            videoOutputAttached = true
        } else {
            videoOutput.setSampleBufferDelegate(nil, queue: nil)
            session.beginConfiguration()
            session.removeOutput(videoOutput)
            session.commitConfiguration()
            videoOutputAttached = false
        }
        DispatchQueue.main.async { self.previewView?.resetPreviewGeometry() }
    }

    private func setZoomInternal(_ requestedDisplayZoom: CGFloat, publishUI: Bool = true) {
        // 松手 / 点档位 / 切模式这些"定下来"的调用一律强制落镜头；
        // 拖动过程中的高频调用才走迟滞，避免在 1×、5× 边界上来回换 input。
        let forceSwitch = publishUI
        let requested = clampDisplayZoom(requestedDisplayZoom)
        lastRequestedDisplay = requested
        // 虚拟多摄的最小倍率是 1×（它自己的 1.0 就是主摄视野）：0.5–0.99 交给物理超广角，
        // 否则 0.5× 会被设备下限抬成 1×，看起来就是「0.5 倍没用、1 倍变成了 0.5 的画面」。
        // v12.2：0.5×–0.98× 也必须走虚拟多摄。
        // 之前这里卡了 `requested >= 0.985`，于是 0.5× 一到就退回物理超广角，
        // 而 session 里挂着的是虚拟设备 → 一次 removeInput/addInput = 一次黑屏。
        // 用户报的"0.5 倍也黑"、"就算不切镜头也黑屏"就是这条。
        // 超级月亮与超级微距必须锁死单颗物理镜头：
        // 月亮只用 5× 长焦（不管自适应开没开），微距只用超广角。
        // 之前这里只排了 micro，月亮也走了虚拟多摄，系统会自己挑 constituent，
        // 于是"月亮模式却在用广角"、"月亮看起来倍率不对"。
        if sessionMode != .macro, sessionMode != .moon,
           CameraZoomMapping.usesVirtualCamera(nonlinear: tuning.nonlinearZoomEnabled,
                                               adaptive: tuning.adaptiveLensEnabled,
                                               legacyNonlinear: tuning.legacyNonlinearZoom),
           let virtual = virtualDevice,
           videoDeviceInput?.device === virtual {
            applyVirtualZoom(requested: requested, publishUI: publishUI)
            return
        }
        guard physicalDevices.isEmpty == false else { return }
        let lensForRequest: ZoomLens
        switch sessionMode {
        case .moon: lensForRequest = .tele
        case .macro: lensForRequest = .ultraWide
        default:
            // 自适应镜头：按真实对焦位置分远近三档决定用哪颗物理镜头；
            // 关掉就回到固定分段：0.5–0.9 超广角、1–4.9 主摄、5 以上长焦。
            let desired: ZoomLens
            if tuning.adaptiveLensEnabled, !tuning.legacyAdaptiveLens {
                desired = adaptiveLens(forDisplay: requested,
                                       focus: videoDeviceInput?.device.lensPosition ?? 0)
            } else {
                desired = ZoomLens.lens(forDisplay: requested)
            }
            // 迟滞：拖动经过 1× / 5× 边界时手指一抖就会来回换 input，
            // 每次换 input 都要重配 session，观感就是"一卡一抽"。这里要求新镜头
            // 坚持一小会儿才真的切，且切完进冷却期，边界上不会再来回抽。
            lensForRequest = forceSwitch ? desired : settledLens(desired: desired, display: requested)
            if forceSwitch { resetLensHysteresis() }
        }
        // 用设备级上限，不用 activeFormat 的上限：48MP 格式的 videoMaxZoomFactor 只有 1× 左右。
        let maximumNative = max(1, physicalDevices[lensForRequest]?.maxAvailableVideoZoomFactor ?? 32)
        var plan = CameraZoomMapping.plan(
            requested: requested,
            mode: sessionMode,
            maximumNative: maximumNative
        )
        if plan.lens != lensForRequest {
            // 迟滞期间还留在旧镜头上：按旧镜头的基准换算倍率，超出的部分交给软件裁切。
            let native = min(maximumNative, max(0.5, requested / lensForRequest.displayBase))
            let delivered = max(0.01, native * lensForRequest.displayBase)
            plan = CameraZoomPlan(lens: lensForRequest, nativeFactor: native,
                                  extraCrop: max(1, requested / delivered))
        }
        // v11.4：拖动中也真的切镜头。
        //
        // 旧逻辑在这里"只要现镜头靠数字变焦还能覆盖目标倍率就先不换"，而拖动全程
        // publishUI 都是 false，于是整段滑动都被这句话拦住，镜头一直到松手才动——
        // 用户的原话就是"必须滑动轮盘松手后才切镜头"。
        // 现在能不能切只由 `settledLens` 的迟滞决定（坚持 0.05s + 冷却 0.12s），
        // 一旦放行就立刻换 input，滑轮盘时镜头是跟着倍率走的。
        let lensChanged = lensForRequest != lockedLens
        guard switchToLens(plan.lens, display: requested) else {
            DispatchQueue.main.async { self.statusMessage = "该焦段的物理镜头暂不可用" }
            return
        }
        if let device = videoDeviceInput?.device {
            // 一律直接赋值，不再为换镜头单开 ramp：ticker 每 1/30–1/60 秒推进一次，
            // ramp 与它在同一个 videoZoomFactor 上互抢（ramp 被 cancel 到一半又被写回），
            // 现场表现就是"一卡一抽"。换镜头本身视野等价，直接写不会跳。
            applyNativeZoom(plan.nativeFactor, on: device, smooth: false)
        }
        _ = lensChanged
        handoffHoldDevice = nil
        // 设备因子触顶后（比如 5× 长焦上限 25×、用户要 300×），差额这一段由预览层放大继续推。
        // 以前这里硬写 1（"锁定镜头就不再放大"），于是 30× 以上画面纹丝不动、倍率却在涨——
        // 用户说的"切到 30×、50× 就停在当前焦段"正是这条。上限 8× 是画质与推近的折中。
        let previewScale = min(PreviewTransform.maxZoomScale, max(1, plan.extraCrop))
        if abs(currentPreviewScale - previewScale) > 0.01 {
            DispatchQueue.main.async { self.applyPreviewScale(previewScale) }
        }
        let nativeFactor = plan.nativeFactor
        let extraCrop = plan.extraCrop
        let lens = plan.lens
        guard publishUI else { return }
        let sampling = samplingText(display: requested)
        let native48Stop = (lens == .wide && abs(requested - 1) < 0.03)
            || (lens == .ultraWide && abs(requested - 0.5) < 0.03)
        let highResStop = sessionMode != .moon
            && native48Stop
            && highResCaptureFormat != nil
            && highResolutionVerified[requested] != false
        DispatchQueue.main.async {
            if abs(self.displayZoom - requested) > 0.0005 { self.displayZoom = requested }
            if abs(self.nativeZoom - nativeFactor) > 0.01 { self.nativeZoom = nativeFactor }
            if abs(self.extraDigitalCrop - extraCrop) > 0.01 { self.extraDigitalCrop = extraCrop }
            let desc = "\(lens.title) \(String(format: "%.1f", requested))×"
            if self.activeLensDescription != desc { self.activeLensDescription = desc }
            if self.nativeLensConfirmed != true { self.nativeLensConfirmed = true }
            if self.samplingLabel != sampling { self.samplingLabel = sampling }
            if self.samplingIsHighRes != highResStop { self.samplingIsHighRes = highResStop }
            self.updateRealtimeSuperResIfNeeded()
            self.refreshMotionStabilization()
        }
    }

    /// 虚拟多摄：优先三摄（0.5×/1×/5× 一体），退一步双宽（0.5×/1×），再退主摄。
    static func discoverVirtualCamera() -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera]
        for type in types {
            let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [type], mediaType: .video, position: .back)
            if let device = discovery.devices.first { return device }
        }
        return nil
    }

    /// 切换非线性变焦：一定会重启会话并重新加载相机设备（虚拟多摄 ↔ 物理三镜头）。
    /// 设置页开关：极致防抖是"即时生效"的，不需要重启会话——它只是开始/停止读传感器。
    /// 回退 1.0.1 防抖：只切换策略，不动采集管线；开着的时候不推预览层、不开传感器补偿。
    /// 月亮「AI 超清」与「随机清晰度」互斥：两者都改母版的放大/锐化，同时开互相打架。
    /// 打开一个就把另一个关掉，保证开关不是空壳。
    func setMoonSuperResolution(_ on: Bool) {
        guard tuning.moonSuperResolution != on else { return }
        tuning.moonSuperResolution = on
        if on { tuning.moonRandomClarity = false }
        persistSettings()
        statusMessage = on
            ? "月亮 AI 超清已开（随机清晰度已自动关闭）：合成后继续超分，边长封顶 2 倍"
            : "月亮 AI 超清已关：黑底贴母版，按拍摄分辨率直接出片"
    }

    func setMoonRandomClarity(_ on: Bool) {
        guard tuning.moonRandomClarity != on else { return }
        tuning.moonRandomClarity = on
        if on { tuning.moonSuperResolution = false }
        persistSettings()
        statusMessage = on
            ? "月亮随机清晰度已开（AI 超清已自动关闭）：每张在母版 75%–200% 之间随机"
            : "月亮随机清晰度已关：固定 100% 母版原样，不再锐化也不再软化"
    }

    /// 直方图开关：只置标志位，采集管线不动，开与关都不重配会话、不黑屏。
    func setHistogramEnabled(_ on: Bool) {
        let changed = tuning.showHistogram != on
        if changed { tuning.showHistogram = on }
        persistSettings()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.histogramFlag = on
            if !on { DispatchQueue.main.async { self.lumaHistogram = [] } }
        }
    }

    func setExtremeStabilization(_ enabled: Bool) {
        let changed = tuning.extremeStabilizationEnabled != enabled
        if changed { tuning.extremeStabilizationEnabled = enabled }
        persistSettings()
        refreshMotionStabilization()
        guard changed else { return }
        statusMessage = enabled
            ? "手持防抖已开启：5× 以上按传感器反向抵消手持摇动（档位：\(tuning.stabilizationLevel.title)）"
            : "手持防抖已关闭：回到纯设备防抖"
    }

    /// 回退 1.0.1 防抖：即时生效。
    ///
    /// 打开时不只要停掉传感器与推画面，还要把预览层复位成"纯变焦倍数"，
    /// 否则上一帧残留的位移/余量会一直挂着，看起来像还在抖。
    func setLegacyStabilization(_ enabled: Bool) {
        let changed = tuning.legacyStabilization != enabled
        if changed { tuning.legacyStabilization = enabled }
        persistSettings()
        refreshMotionStabilization()
        pushPreviewTransform()
        applyLegacyStabilizationMode()
        guard changed else { return }
        statusMessage = enabled
            ? "已回退 1.0.1 防抖：只保留系统视频稳定，5× 以上更稳"
            : "已恢复自研防抖：5× 以上按传感器反向抵消"
    }

    /// 1.0.1 用的是 `.auto`；回退时确保连接上就是它，不被别的模式残留覆盖。
    private func applyLegacyStabilizationMode() {
        guard let connection = videoOutput.connection(with: .video),
              connection.isVideoStabilizationSupported else { return }
        let wanted: AVCaptureVideoStabilizationMode = .auto
        if connection.preferredVideoStabilizationMode != wanted {
            connection.preferredVideoStabilizationMode = wanted
        }
    }

    // MARK: - 对焦（点按 / 长按锁定 / 双击解锁 / 超时与摇晃恢复）

    /// 点按对焦：把对焦点和测光点一起挪过去，自动对焦一次后进入 4 秒的临时状态，
    /// 超时或摇晃就回到连续对焦。
    func focus(atDevicePoint point: CGPoint) {
        let clamped = CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
        focusPointDisplay = clamped
        sessionQueue.async {
            self.applyFocus(point: clamped, mode: .autoFocus, exposure: .autoExpose)
            DispatchQueue.main.async {
                self.focusState = .tapped
                self.scheduleFocusRestore()
                self.startShakeRestoreMonitor()
            }
        }
    }

    /// 长按锁定对焦：锁死对焦与曝光，只有双击、摇晃或切模式才解开。
    func lockFocus(atDevicePoint point: CGPoint) {
        let clamped = CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
        focusPointDisplay = clamped
        sessionQueue.async {
            self.applyFocus(point: clamped, mode: .locked, exposure: .lockedExposure)
            DispatchQueue.main.async {
                self.focusState = .locked
                self.focusRestoreTimer?.invalidate()
                self.focusRestoreTimer = nil
                self.startShakeRestoreMonitor()
                self.statusMessage = "对焦与曝光已锁定（双击解锁）"
            }
        }
    }

    /// 双击解锁：回到连续对焦，对焦点与测光点回画面中心。
    func unlockFocus() { unlockFocus(restored: false) }

    func unlockFocus(restored: Bool) {
        stopShakeRestoreMonitor()
        focusRestoreTimer?.invalidate()
        focusRestoreTimer = nil
        focusPointDisplay = nil
        sessionQueue.async {
            self.applyFocus(point: CGPoint(x: 0.5, y: 0.5), mode: .continuousAutoFocus,
                            exposure: .continuousAutoExpose)
            DispatchQueue.main.async {
                self.focusState = .continuous
                if !restored { self.statusMessage = "已解锁对焦：回到连续对焦" }
            }
        }
    }

    private enum FocusApply { case autoFocus, locked, continuousAutoFocus }
    private enum ExposureApply { case autoExpose, lockedExposure, continuousAutoExpose }

    private func applyFocus(point: CGPoint, mode: FocusApply, exposure: ExposureApply) {
        guard let device = videoDeviceInput?.device else { return }
        guard (try? device.lockForConfiguration()) != nil else { return }
        if device.isFocusPointOfInterestSupported {
            device.focusPointOfInterest = point
        }
        switch mode {
        case .autoFocus:
            if device.isFocusModeSupported(.autoFocus) { device.focusMode = .autoFocus }
            else if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        case .locked:
            if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
        case .continuousAutoFocus:
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        }
        if device.isExposurePointOfInterestSupported {
            device.exposurePointOfInterest = point
        }
        switch exposure {
        case .autoExpose:
            if device.isExposureModeSupported(.autoExpose) { device.exposureMode = .autoExpose }
        case .lockedExposure:
            // 锁定曝光前先让它自己收敛一次，否则锁到的是上一帧的偏暗/偏亮。
            if device.isExposureModeSupported(.autoExpose) { device.exposureMode = .autoExpose }
            if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
        case .continuousAutoExpose:
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        }
        device.unlockForConfiguration()
    }

    /// 4 秒无操作自动回到连续对焦：点按对焦是"临时"的，用户要的是拍一张就松手。
    private func scheduleFocusRestore() {
        focusRestoreTimer?.invalidate()
        focusRestoreTimer = Timer(timeInterval: 4, repeats: false) { [weak self] _ in
            self?.unlockFocus(restored: true)
        }
        RunLoop.main.add(focusRestoreTimer!, forMode: .common)
    }

    /// 中幅摇晃就解锁：手持取景时身体一动对焦点就不再是这个距离了，
    /// 锁死会让下一张一直糊。加速度偏离 1g 超过 0.12g 连续两拍即判定。
    private func startShakeRestoreMonitor() {
        stopShakeRestoreMonitor()
        let manager = CMMotionManager()
        guard manager.isAccelerometerAvailable else { return }
        manager.accelerometerUpdateInterval = 0.05
        shakeStreak = 0
        manager.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self, let data else { return }
            let a = data.acceleration
            let magnitude = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
            let delta = abs(magnitude - 1.0)
            self.shakeStreak = delta > 0.12 ? self.shakeStreak + 1 : 0
            if self.shakeStreak >= 2 {
                self.shakeStreak = 0
                self.unlockFocus(restored: true)
            }
        }
        shakeManager = manager
    }

    private func stopShakeRestoreMonitor() {
        shakeManager?.stopAccelerometerUpdates()
        shakeManager = nil
        shakeStreak = 0
    }

    /// 设置页五档选择：即时生效，不重启传感器、不重配会话。
    func setStabilizationLevel(_ level: StabilizationLevel) {
        guard tuning.stabilizationLevel != level else { return }
        tuning.stabilizationLevel = level
        persistSettings()
        motionStabilizer.apply(level.profile)
        motionTimer?.invalidate()
        motionTimer = nil
        if motionStabilizer.isRunning {
            let timer = Timer(timeInterval: 1.0 / level.profile.refreshHz, repeats: true) { [weak self] _ in
                self?.pushPreviewTransform()
            }
            RunLoop.main.add(timer, forMode: .common)
            motionTimer = timer
        }
        pushPreviewTransform()
        statusMessage = "防抖已切到「\(level.title)」：\(level.detail)"
    }

    func setNonlinearZoom(_ enabled: Bool) {
        guard tuning.nonlinearZoomEnabled != enabled else { return }
        let wasVirtual = CameraZoomMapping.usesVirtualCamera(
            nonlinear: tuning.nonlinearZoomEnabled,
            adaptive: tuning.adaptiveLensEnabled,
            legacyNonlinear: tuning.legacyNonlinearZoom)
        tuning.nonlinearZoomEnabled = enabled
        // 新版与旧版是互斥的两套设备方案，不能同时挂着。
        if enabled, tuning.legacyNonlinearZoom { tuning.legacyNonlinearZoom = false }
        persistSettings()
        let isVirtual = CameraZoomMapping.usesVirtualCamera(
            nonlinear: tuning.nonlinearZoomEnabled,
            adaptive: tuning.adaptiveLensEnabled,
            legacyNonlinear: tuning.legacyNonlinearZoom)
        if wasVirtual != isVirtual {
            // 只有"虚拟 ↔ 物理"这种设备类型真的变了才重挂，其余只在同一颗设备上换策略。
            reloadCameraInput(
                startingMessage: isVirtual ? "正在接入虚拟多摄…" : "正在切到单颗物理镜头…",
                doneMessage: isVirtual
                    ? "非线性变焦已开启：0.5×–300× 连续推近，镜头在系统内部交接"
                    : "非线性变焦已关闭：只挂一颗物理镜头，按倍率固定分段，不再连推")
        } else {
            sessionQueue.async {
                self.resetZoomRequests()
                self.publishZoomState()
            }
            statusMessage = isVirtual ? "非线性变焦策略已更新（仍走虚拟多摄）" : "非线性变焦策略已更新"
        }
    }

    /// 切换自适应镜头：同样重启会话；打开后由系统按光线/对焦距离挑镜头，
    /// 关掉且非线性变焦也关着时回到分段锁定单镜头。
    func setAdaptiveLens(_ enabled: Bool) {
        guard tuning.adaptiveLensEnabled != enabled else { return }
        let wasVirtual = CameraZoomMapping.usesVirtualCamera(
            nonlinear: tuning.nonlinearZoomEnabled,
            adaptive: tuning.adaptiveLensEnabled,
            legacyNonlinear: tuning.legacyNonlinearZoom)
        tuning.adaptiveLensEnabled = enabled
        if enabled, tuning.legacyAdaptiveLens { tuning.legacyAdaptiveLens = false }
        persistSettings()
        let isVirtual = CameraZoomMapping.usesVirtualCamera(
            nonlinear: tuning.nonlinearZoomEnabled,
            adaptive: tuning.adaptiveLensEnabled,
            legacyNonlinear: tuning.legacyNonlinearZoom)
        if wasVirtual != isVirtual {
            reloadCameraInput(
                startingMessage: isVirtual ? "正在接入虚拟多摄…" : "正在切到单颗物理镜头…",
                doneMessage: isVirtual
                    ? "自适应镜头已开启：按对焦距离挑镜头，交接在系统内部完成"
                    : "自适应镜头已关闭：只按倍率固定分段，一段一颗镜头，不再按距离换")
        } else {
            sessionQueue.async {
                self.resetZoomRequests()
                self.publishZoomState()
            }
            statusMessage = enabled
                ? "自适应镜头已开启：按对焦距离挑选镜头"
                : "自适应镜头已关闭：镜头只由倍率决定"
        }
    }

    /// 实验性「旧版自适应镜头」：只按倍率固定分段，不看对焦距离。即时生效，不重配会话。
    func setLegacyAdaptiveLens(_ on: Bool) {
        guard tuning.legacyAdaptiveLens != on else { return }
        tuning.legacyAdaptiveLens = on
        // 旧版启用即关闭新版自适应镜头。
        if on { tuning.adaptiveLensEnabled = false }
        persistSettings()
        sessionQueue.async {
            self.resetZoomRequests()
            self.publishZoomState()
        }
        statusMessage = on
            ? "已启用实验性「旧版自适应镜头」：只按倍率固定分段（0.5 超广角 / 1–4.9 主摄 / 5+ 长焦）"
            : "自适应镜头回到新版：按对焦距离分远近三档挑镜头"
    }

    /// 实验性「旧版非线性变焦」：退出虚拟多摄，改回物理镜头硬切。
    /// 这一项必须重挂设备（虚拟 ↔ 物理不是同一条管线），所以会有一次短黑屏。
    func setLegacyNonlinearZoom(_ on: Bool) {
        guard tuning.legacyNonlinearZoom != on else { return }
        tuning.legacyNonlinearZoom = on
        // 旧版启用即关闭新版，两套设备方案不能并存。
        if on { tuning.nonlinearZoomEnabled = false }
        persistSettings()
        reloadCameraInput(
            startingMessage: on ? "正在切回旧版非线性变焦（物理镜头硬切）…" : "正在恢复新版连续变焦（虚拟多摄）…",
            doneMessage: on ? "旧版非线性变焦已启用：每颗物理镜头各自出图，跨镜头会断一下"
                            : "已回到新版：虚拟多摄内部交接，0.5×–300× 连续、不黑屏"
        )
    }

    /// 解开旧输入 → 重新发现设备 → 重新配置 → 启动 → 恢复倍率。两个平滑开关共用这一条路径。
    private func reloadCameraInput(startingMessage: String, doneMessage: String) {
        statusMessage = startingMessage
        let restore = lastRequestedDisplay
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.stopRunning()
            if let old = self.videoDeviceInput {
                self.session.beginConfiguration()
                self.session.removeInput(old)
                self.session.commitConfiguration()
                self.videoDeviceInput = nil
            }
            self.physicalDevices = [:]
            self.virtualDevice = nil
            self.lockedLens = .wide
            self.configureSession()
            self.session.startRunning()
            self.scheduleVirtualBaseCalibration()
            self.setZoomInternal(restore)
            DispatchQueue.main.async { self.previewView?.resetPreviewGeometry() }
            let running = self.session.isRunning
            DispatchQueue.main.async {
                self.isSessionRunning = running
                self.statusMessage = doneMessage
            }
        }
    }

    /// 虚拟多摄在"显示倍率 1×"上对应的 videoZoomFactor。
    ///
    /// AVFoundation 的虚拟多摄以**最广的 constituent（超广角）**当 1.0 基准：
    /// 对 0.5×/1×/5× 的三摄与 0.5×/1× 的双宽，`virtualDeviceSwitchOverVideoZoomFactors`
    /// 的第一个切换点（2.0）才是主摄 1×。不换算的后果正是用户看到的两个症状：
    /// 0.5× 被设备下限顶到 1.0（"0.5 倍没有用"），1× 反而落在超广角的 2× 上
    /// （"1 倍变成 0.5 的镜头和倍数"）。
    private var virtualDisplayBase: CGFloat {
        guard let device = videoDeviceInput?.device else { return VirtualZoomMath.defaultBase }
        guard device.deviceType == .builtInTripleCamera
            || device.deviceType == .builtInDualWideCamera else { return 1 }
        return virtualBaseStored
    }

    /// 起流后校准"虚拟多摄的 1.0 到底是谁"。
    ///
    /// 不读 `virtualDeviceSwitchOverVideoZoomFactors` 去猜（iPhone 16 Pro Max 上它报的首个
    /// 切点是 1.0，按它算 base=1 就会把 1× 顶到超广角视野）。改成让设备自己回答：
    /// 把 factor 压到 1.0，读 `activePrimaryConstituentDevice.deviceType`——
    /// 是超广角说明 1.0 就是最广端（base=2，主摄在 2.0），是主摄则 base=1。
    /// 这是一次性测量，不靠机型表，也不靠运气。
    /// 起流后 `activePrimaryConstituentDevice` 需要一两帧才变成真实值，
    /// 所以校准延迟触发，并且读不到有效 constituent 时自动重试（最多 3 次）。
    private func scheduleVirtualBaseCalibration(attempt: Int = 0) {
        guard !virtualBaseCalibrated, attempt < 3 else { return }
        sessionQueue.asyncAfter(deadline: .now() + 0.30) {
            self.calibrateVirtualBaseIfNeeded(attempt: attempt)
        }
    }

    private func calibrateVirtualBaseIfNeeded(attempt: Int = 0) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard !virtualBaseCalibrated,
              let device = videoDeviceInput?.device else { return }
        guard device.deviceType == .builtInTripleCamera
            || device.deviceType == .builtInDualWideCamera else {
            virtualBaseCalibrated = true
            return
        }
        let saved = device.videoZoomFactor
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = 1.0
            let constituent = Self.activeConstituentType(of: device)
            let usable = constituent == .builtInWideAngleCamera || constituent == .builtInUltraWideCamera
            if let constituent, usable {
                virtualBaseStored = (constituent == .builtInWideAngleCamera) ? 1 : 2
            } else {
                // 还没就绪（读回 nil 或不是真实 constituent），恢复后稍后再试。
                device.videoZoomFactor = max(device.minAvailableVideoZoomFactor,
                                             min(device.maxAvailableVideoZoomFactor, saved))
                device.unlockForConfiguration()
                scheduleVirtualBaseCalibration(attempt: attempt + 1)
                return
            }
            device.videoZoomFactor = max(device.minAvailableVideoZoomFactor,
                                         min(device.maxAvailableVideoZoomFactor, saved))
            device.unlockForConfiguration()
            virtualBaseCalibrated = true
        } catch {
            // 校准失败就用三摄/双宽的常规基准，不阻断预览。
            virtualBaseCalibrated = true
        }
    }

    /// 虚拟多摄上的变焦：显示倍率先乘基准换算成 videoZoomFactor，再整段交给设备，
    /// 镜头交接由 AVFoundation 自己完成，所以 0.5×→300× 没有 input 切换、没有黑帧。
    ///
    /// 流畅的两个要点：
    /// 1. 拖动时 ticker 每帧只推进一点点，这里**直接赋值**（smooth=false）；
    ///    以前每帧都 `cancelVideoZoomRamp()` 再 `ramp(...)`，ramp 永远走不完，
    ///    画面就变成"一卡一抽"。只有点档位/松手/大跳变才走 ramp。
    /// 2. 上限用设备级 `maxAvailableVideoZoomFactor`，不用 activeFormat 的
    ///    `videoMaxZoomFactor`（12MP 格式上那个值很小，会把高倍砍成一段"拖不动"）。
    static func constituentName(_ type: AVCaptureDevice.DeviceType) -> String {
        switch type {
        case .builtInUltraWideCamera: return "超广角"
        case .builtInWideAngleCamera: return "主摄"
        case .builtInTelephotoCamera: return "长焦"
        default: return "主摄"
        }
    }

    private func applyVirtualZoom(requested: CGFloat, publishUI: Bool) {
        guard let device = videoDeviceInput?.device else { return }
        let base = virtualDisplayBase
        let floorFactor = max(0.5, device.minAvailableVideoZoomFactor)
        let cap = max(floorFactor, device.maxAvailableVideoZoomFactor)
        let applied = VirtualZoomMath.factor(forDisplay: requested, base: base, floor: floorFactor, cap: cap)
        let deliveredDisplay = VirtualZoomMath.display(forFactor: applied, base: base)

        let stepping = zoomTicker != nil
        let distance = abs(device.videoZoomFactor - applied)
        // 跨越 constituent 切换点（iPhone 三摄是 2.0 与 10.0 两个内部倍率）时，
        // AVFoundation 必须在硬件里换镜头：硬写 videoZoomFactor 会让那一下直接冻几帧，
        // 现场就是"切到 10× 就卡一下"。改成在那一下走 ramp，交接过程摊成 15–30 帧。
        let crossing = Self.crossesSwitchPoint(from: lastVirtualFactor, to: applied,
                                              points: Self.switchFactors(of: device))
        let jump = distance > max(0.75, applied * 0.08) || crossing
        // 跨 constituent 切换点绝不调 device.ramp：真机上 ramp 跨越 2.0 / 10.0 这两个内部
        // 倍率时会冻 2–4 帧，画面就是"点任意倍数先黑一下再出来"。改成让 ticker 逐帧直写，
        // 交接由系统按帧完成，画面连续。
        // 只要这一跳跨了 constituent 切换点，就一律交给 ticker 逐帧推进，**绝不走 ramp**。
        // 以前这里写 `crossing && zoomTicker == nil`：上一条 ticker 还没停时（连续点档位、
        // 松手瞬间又改倍率），crossing 会被判掉，落进 ramp 分支——真机 ramp 跨 2.0/10.0
        // 会冻 2–4 帧，用户看到的就是"5× 以上点任意倍数先黑一下"。
        if crossing {
            if zoomTicker == nil {
                startZoomTicker()
            } else {
                // ticker 已在跑：只改目标，不再自己写一次 factor，避免两个写入者打架。
                zoomLock.lock()
                zoomInterpTarget = applied
                zoomLock.unlock()
            }
            return
        }
        // 拖动中**直写** videoZoomFactor：ticker 每帧只推进一点，直写与预览帧严格对齐。
        // v10.x 每帧都调 ramp，ramp 永远追不上每帧变一次的目标，手指和画面之间攒下滞后，
        // 松手时再猛追一下——用户说的「一卡一抽」就是这条链。只有点刻度/大跳变才走 ramp。
        applyNativeZoom(applied, on: device, smooth: !stepping && jump, useDeviceMaximum: true)
        lastVirtualFactor = applied

        lockedLens = ZoomLens.lens(forDisplay: requested)
        let extraCrop = VirtualZoomMath.extraCrop(requested: requested, deliveredDisplay: deliveredDisplay)
        // 设备因子到顶（display×2 撞上 maxAvailableVideoZoomFactor）之后不能"纹丝不动"：
        // 差额那一段交给预览层放大继续推近，成片侧同一倍数记在 extraDigitalCrop 里由超分处理。
        let previewScale = min(PreviewTransform.maxZoomScale, max(1, extraCrop))
        if abs(previewScale - currentPreviewScale) > 0.01 {
            let scale = previewScale
            DispatchQueue.main.async { self.applyPreviewScale(scale) }
        }
        if !publishUI {
            // 拖动中也要把"镜头 X.X 倍"写回界面：以前只有松手那一帧才刷，
            // 胶囊在整段滑动里都是旧的，用户的原话是"胶囊不跟着滑动实时变"。
            publishDraggingReadout(requested)
            return
        }
        let sampling = samplingText(display: requested)
        let lens = lockedLens
        DispatchQueue.main.async {
            if abs(self.displayZoom - requested) > 0.0005 { self.displayZoom = requested }
            if abs(self.nativeZoom - applied) > 0.01 { self.nativeZoom = applied }
            if abs(self.extraDigitalCrop - extraCrop) > 0.01 { self.extraDigitalCrop = extraCrop }
            // 文案按设备**当前真正在用的 constituent** 写，不按倍率表推算——
            // 用户要的是"每个镜头都真的在干活"，显示必须跟硬件一致。
            let activeType = Self.activeConstituentType(of: device) ?? .builtInWideAngleCamera
            let desc = "\(Self.constituentName(activeType)) \(String(format: "%.1f", requested))×"
            if self.activeLensDescription != desc { self.activeLensDescription = desc }
            if self.nativeLensConfirmed != true { self.nativeLensConfirmed = true }
            if self.samplingLabel != sampling { self.samplingLabel = sampling }
            if self.samplingIsHighRes { self.samplingIsHighRes = false }
            self.updateRealtimeSuperResIfNeeded()
            self.refreshMotionStabilization()
        }
    }

    /// 把当前格式的预览帧率抬到 60fps（格式支持时）。变焦插值按帧率推进，
    /// 30fps 预览最多只能做到 30 段过渡，抬到 60 就是 60 段——这是"变焦要 30–60 帧"的硬件前提。
    /// 必须在 session 配置事务内调用。
    private func preferHighPreviewFrameRate(on device: AVCaptureDevice) {
        let best = device.activeFormat.videoSupportedFrameRateRanges
            .max { $0.maxFrameRate < $1.maxFrameRate }
        guard let best, best.maxFrameRate >= 55 else { return }
        let duration = CMTime(value: 1, timescale: 60)
        guard device.activeVideoMinFrameDuration != duration else { return }
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
        } catch {
            // 这颗格式不接受 60fps 就维持原样，不把它当致命错误。
        }
    }

    /// 三颗物理镜头的发现结果。虚拟多摄只在非线性变焦打开时才用。
    private static func discoverLenses() -> [ZoomLens: AVCaptureDevice] {
        var map: [ZoomLens: AVCaptureDevice] = [:]
        let wanted: [(ZoomLens, AVCaptureDevice.DeviceType)] = [
            (.ultraWide, .builtInUltraWideCamera),
            (.wide, .builtInWideAngleCamera),
            (.tele, .builtInTelephotoCamera)
        ]
        for (lens, type) in wanted {
            let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [type], mediaType: .video, position: .back)
            if let device = discovery.devices.first { map[lens] = device }
        }
        return map
    }

    /// 自适应镜头：按对焦位置分三档，近/常规/远各用一套镜头归属。
    ///
    /// - 近（`lensPosition > 0.72`，贴着拍）：0.5–300× 全部走超广角——长焦在这个距离
    ///   根本合不上焦，宁可整段用超广角的数字变焦。
    /// - 常规（`0.30…0.72`）：0.5–0.9× 超广角，1–300× 主摄。
    /// - 远（`lensPosition < 0.30`）：0.5–0.9× 长焦、1–4.9× 主摄、5–300× 长焦。
    /// 每一档都只在"该镜头存在"时才生效，缺镜头就退回固定分段，不假装有。
    private func adaptiveLens(forDisplay display: CGFloat, focus: Float) -> ZoomLens {
        CameraZoomMapping.adaptiveLens(display: display,
                                       focus: focus,
                                       hasUltraWide: physicalDevices[.ultraWide] != nil,
                                       hasWide: physicalDevices[.wide] != nil,
                                       hasTele: physicalDevices[.tele] != nil)
    }

    // MARK: - 镜头切换迟滞

    /// 上一次真正换 input 的时刻。
    private var lastLensSwitchAt: CFTimeInterval = 0
    /// 换 input 的脉冲：自适应镜头单独打开时是"直接换镜头"，物理上必然有一帧断流。
    /// 界面收到这个计数就在取景框上做一次 60ms 的淡入淡出，把断流藏起来，
    /// 比硬切干净得多，也不会像接虚拟多摄那样带来倍率基准错位。
    @Published private(set) var lensSwitchToken = 0
    /// 正在"想要"的那颗镜头，以及它已经坚持了多久。
    private var candidateLens: ZoomLens?
    private var candidateSince: CFTimeInterval = 0
    /// 候选必须坚持这么久才允许真的换 input：手指快速扫过边界时不切，省掉一次 session 重配。
    /// v11.4 从 0.12 收到 0.05——用户要求"边滑轮盘边切镜头"，50ms 在 60fps 上只有 3 帧，
    /// 手指一停就切，快速扫过仍不会乱切。
    private static let lensCandidateHold: CFTimeInterval = 0.05
    /// 换完镜头的冷却期：这段时间内绝不再换，边界抖动不会造成连续抽帧。
    /// v11.4 从 0.28 收到 0.12：冷却太长会让"滑回去"也要等，手感和倍率脱节。
    private static let lensSwitchCooldown: CFTimeInterval = 0.12

    private func resetLensHysteresis() {
        candidateLens = nil
        candidateSince = 0
    }

    /// 拖动中决定"这次到底用哪颗镜头"。想在边界附近来回抽的时候，留在旧镜头上用数字变焦顶着。
    private func settledLens(desired: ZoomLens, display: CGFloat) -> ZoomLens {
        guard desired != lockedLens else {
            resetLensHysteresis()
            return lockedLens
        }
        let now = CACurrentMediaTime()
        if candidateLens != desired {
            candidateLens = desired
            candidateSince = now
        }
        if now - lastLensSwitchAt < Self.lensSwitchCooldown { return lockedLens }
        if now - candidateSince >= Self.lensCandidateHold { return desired }
        return lockedLens
    }

    /// 换到另一颗物理镜头。只有跨倍率区间才会真正换 input，区间内部只改那颗镜头的设备变焦。
    @discardableResult
    private func switchToLens(_ lens: ZoomLens, display: CGFloat) -> Bool {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let target = physicalDevices[lens] else {
            // 没有这颗镜头就退到当前锁定的镜头，不裁切、不假装有长焦。
            return lens == lockedLens
        }
        if videoDeviceInput?.device === target {
            lockedLens = lens
            return true
        }
        let previous = videoDeviceInput
        session.beginConfiguration()
        if let previous { session.removeInput(previous) }
        guard let input = try? AVCaptureDeviceInput(device: target), session.canAddInput(input) else {
            if let previous, session.canAddInput(previous) {
                session.addInput(previous)
                videoDeviceInput = previous
            }
            session.commitConfiguration()
            return false
        }
        session.addInput(input)
        videoDeviceInput = input
        lockedLens = lens
        lastLensSwitchAt = CACurrentMediaTime()
        resetLensHysteresis()
        prepareFormats(for: target)
        preferHighPreviewFrameRate(on: target)
        session.commitConfiguration()
        if let connection = photoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        // 换上另一颗镜头后预览层会按新设备的画幅重排，必须复位几何再重放当前变换。
        DispatchQueue.main.async {
            self.previewView?.resetPreviewGeometry()
            // 断流遮挡：自适应镜头直接换 input 时物理上一定丢一两帧，界面借这个计数做 60ms 淡入淡出。
            self.lensSwitchToken &+= 1
        }
        return true
    }

    /// 针对指定镜头准备采集格式与尺寸。必须在 session 配置事务内调用。
    @available(iOS 16.0, *)
    private func prepareFormats(for device: AVCaptureDevice) {
        var seen = Set<Int>()
        var dims: [CMVideoDimensions] = []
        for format in device.formats {
            for dimension in format.supportedMaxPhotoDimensions {
                let key = Int(dimension.width) << 20 | Int(dimension.height)
                if seen.insert(key).inserted { dims.append(dimension) }
            }
        }
        dims.sort { area($0) < area($1) }
        zoomPhotoDimensions = dims.min { abs(area($0) - 12_000_000) < abs(area($1) - 12_000_000) }
        // 不再写死"只有主摄才有 48MP"：iPhone 16 Pro Max 的超广角本身就是 48MP 传感器。
        // 直接看这颗镜头自己报出来的 supportedMaxPhotoDimensions，有 40MP 以上就按 48MP 采样。
        highResolutionDimensions = dims.last(where: { area($0) >= 40_000_000 })
        let zoomCandidates = device.formats.filter { format in
            guard let zoom = zoomPhotoDimensions else { return false }
            return format.supportedMaxPhotoDimensions.contains { $0.width == zoom.width && $0.height == zoom.height }
        }
        baseCaptureFormat = zoomCandidates.max { $0.videoMaxZoomFactor < $1.videoMaxZoomFactor } ?? device.activeFormat
        // 同样只挑全幅格式：超广角与长焦上最容易出现「高变焦倍率的裁剪格式」，
        // 一旦切过去预览就变成低分辨率裁切画面。
        if let locked = baseCaptureFormat, !Self.isFullField(locked) {
            baseCaptureFormat = zoomCandidates.filter { Self.isFullField($0) }
                .max { $0.videoMaxZoomFactor < $1.videoMaxZoomFactor } ?? device.activeFormat
        }
        highResCaptureFormat = device.formats
            .filter { format in
                let size = format.formatDescription.dimensions
                let ratio = Double(size.width) / Double(max(1, size.height))
                return abs(ratio - 4.0 / 3.0) < 0.03
                    && format.supportedMaxPhotoDimensions.contains { area($0) >= 40_000_000 }
            }
            .max { area($0.formatDescription.dimensions) < area($1.formatDescription.dimensions) }
        captureFormatIsHighRes = false
        // 只有确认是全幅格式才切：切到裁剪格式会让取景框瞬间变糊，而且变焦范围也补不回来画质。
        if let base = baseCaptureFormat, Self.isFullField(base), device.activeFormat !== base {
            if (try? device.lockForConfiguration()) != nil {
                device.activeFormat = base
                device.unlockForConfiguration()
            }
        }
        if let target = zoomPhotoDimensions {
            photoOutput.maxPhotoDimensions = target
        }
        capPreviewFrameRate(device)
    }

    /// 把预览帧率顶到这颗镜头当前格式真正支持的最高档（60 或 30）。
    ///
    /// 变焦过渡的观感直接等于预览帧率 × 每帧均匀度：30fps 格式上再怎么插值也只有
    /// 30 个画面，所以先看格式是否原生支持 60fps。设置不支持的帧率会抛 Objective-C
    /// 异常、Swift 接不住，所以必须先确认 range 覆盖到目标值再写。
    private func capPreviewFrameRate(_ device: AVCaptureDevice) {
        let ranges = device.activeFormat.videoSupportedFrameRateRanges
        func supports(_ fps: Double) -> Bool {
            ranges.contains { $0.minFrameRate <= fps + 0.01 && $0.maxFrameRate >= fps - 0.01 }
        }
        let target: Double
        if supports(60) { target = 60 } else if supports(30) { target = 30 } else { return }
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let duration = CMTime(value: 1, timescale: CMTimeScale(target.rounded()))
        if device.activeVideoMinFrameDuration != duration {
            device.activeVideoMinFrameDuration = duration
        }
        if device.activeVideoMaxFrameDuration != duration {
            device.activeVideoMaxFrameDuration = duration
        }
    }

    /// 只在这颗镜头内部做数字变焦，绝不跨镜头、绝不做后处理裁切。
    private func applyNativeZoom(_ native: CGFloat,
                                 on device: AVCaptureDevice,
                                 smooth: Bool = false,
                                 useDeviceMaximum: Bool = false) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            // 虚拟多摄要走设备级上限；物理镜头的 activeFormat 上限在 12MP 格式上常只剩十几倍，
            // 拿它当上限会让高倍"拖不动"。
            let cap = useDeviceMaximum
                ? max(0.1, device.maxAvailableVideoZoomFactor)
                : max(0.1, min(device.activeFormat.videoMaxZoomFactor, device.maxAvailableVideoZoomFactor))
            // 物理镜头最小就是 1×；虚拟多摄可以是 0.5×，按设备自己报的下限走。
            let floor = max(0.1, device.minAvailableVideoZoomFactor)
            let value = min(cap, max(floor, native))
            let delta = abs(device.videoZoomFactor - value)
            guard delta > 0.0008 else { return }
            // 正在 ramp 时**不要** cancel：再次 ramp 会从当前位置平滑续上新目标，
            // cancel 才是让画面一顿一顿的真正原因（用户说的"一卡一抽"）。
            // 所以只要设备还在 ramp、且离目标还有距离，就继续 ramp 而不是硬写。
            if smooth || (device.isRampingVideoZoom && delta > 0.02) {
                // 过渡时长 0.40s：预览 60fps 时约 24 帧、30fps 时约 12 帧，正好落在
                // 用户要求的"切镜头必须有 15–30 帧过渡"区间；拖动续接用 0.12s 更跟手。
                let duration = smooth ? CGFloat(ZoomInterpolation.handoffDuration) : 0.12
                let rate = max(0.4, min(120, Float(delta / max(0.02, duration))))
                device.ramp(toVideoZoomFactor: value, withRate: rate)
            } else {
                if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
                device.videoZoomFactor = value
            }
        } catch {
            DispatchQueue.main.async { self.statusMessage = "这颗镜头的变焦暂不可用，请重试" }
        }
    }

    /// 切换采集尺寸。只在拍照前后的 sessionQueue 上调用，用配置事务包裹，
    /// 变焦拖动过程完全不碰它——反复改尺寸重配置 session 就是之前高倍卡死的根因。
    private func applyPhotoDimensions(_ dimensions: CMVideoDimensions) {
        guard #available(iOS 16.0, *) else { return }
        guard let device = videoDeviceInput?.device else { return }
        // 只允许当前 activeFormat 真正支持的尺寸；设一个不支持的尺寸会让 AVFoundation
        // 抛 Objective-C 异常，Swift 接不住，现场表现就是闪退。
        let supported = device.activeFormat.supportedMaxPhotoDimensions
        guard supported.contains(where: { $0.width == dimensions.width && $0.height == dimensions.height }) else { return }
        let current = photoOutput.maxPhotoDimensions
        guard current.width != dimensions.width || current.height != dimensions.height else { return }
        session.beginConfiguration()
        photoOutput.maxPhotoDimensions = dimensions
        session.commitConfiguration()
    }

    /// 按当前档位决定这次的采集母版：只有 1× 主摄这一档能真的出 48MP，其余（含 0.5× 超广角，
    /// 它的传感器本来就是 12MP）固定 12MP 再交给超分。切格式只在按快门这一下发生，拍完立刻切回；
    /// 用“1.0× 实际接管哪颗镜头 + 能否把变焦落到目标焦距”实测，达不到就退回 12MP，
    /// 保证画面和取景框一致，绝不把 12MP 放大后冒充 48MP。
    @discardableResult
    private func prepareHighResolutionCapture(display: CGFloat, mode: CaptureMode) -> Bool {
        guard #available(iOS 16.0, *), mode != .moon,
              let high = highResolutionDimensions,
              let zoomDims = zoomPhotoDimensions,
              high.width != zoomDims.width,
              let device = videoDeviceInput?.device else { return false }
        // 主摄停在 1×、超广角停在 0.5×，这两档都是各自镜头的原生视野，都能出 48MP 母版。
        let isNativeStop = (lockedLens == .wide && abs(display - 1) < 0.03)
            || (lockedLens == .ultraWide && abs(display - 0.5) < 0.03)
        guard isNativeStop, highResolutionVerified[display] != false,
              let highFormat = highResCaptureFormat,
              switchCaptureFormat(highFormat, device: device) else {
            // 非原生档位或没有可用的 48MP 格式：先回到变焦友好的 12MP 再拍。
            restoreBaseCaptureFormat(display: display)
            return false
        }
        applyPhotoDimensions(high)
        var ok = false
        do {
            try device.lockForConfiguration()
            let cap = min(device.activeFormat.videoMaxZoomFactor, device.maxAvailableVideoZoomFactor)
            let floorZoom = max(1, device.minAvailableVideoZoomFactor)
            // 设备变焦是"这颗镜头自己的倍数"：0.5× 落在超广角上就是 1.0，不能直接拿显示倍率当设备倍数。
            let desiredNative = max(1, display / max(0.5, lockedLens.displayBase))
            let applied = min(cap, max(floorZoom, desiredNative))
            if abs(applied - desiredNative) <= 0.06 * max(0.5, desiredNative) {
                device.videoZoomFactor = applied
                ok = true
            }
            device.unlockForConfiguration()
        } catch {
            ok = false
        }
        if !ok {
            restoreBaseCaptureFormat(display: display)
        }
        captureFormatIsHighRes = ok
        highResolutionVerified[display] = ok
        let sampling = samplingText(display: display)
        let isUltraWideSampling = lockedLens == .ultraWide
        DispatchQueue.main.async {
            self.samplingLabel = sampling
            if ok {
                self.statusMessage = isUltraWideSampling
                    ? "超广角 48MP 原生采样拍摄"
                    : "主摄 48MP 原生采样拍摄"
            }
        }
        return ok
    }

    /// 在 session 配置事务里切换 activeFormat。不包事务直接改格式会抛 Objective-C 异常。
    private func switchCaptureFormat(_ format: AVCaptureDevice.Format, device: AVCaptureDevice) -> Bool {
        guard #available(iOS 16.0, *) else { return false }
        if device.activeFormat === format { return true }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        do {
            try device.lockForConfiguration()
        } catch {
            return false
        }
        device.activeFormat = format
        if let connection = photoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        device.unlockForConfiguration()
        // 新格式的帧率范围和旧格式不一定一样，重新按新格式封顶一次。
        capPreviewFrameRate(device)
        return true
    }

    /// 拍完（或判定不能用 48MP 时）切回变焦友好的基准格式，并重落一次变焦。
    private func restoreBaseCaptureFormat(display: CGFloat) {
        guard #available(iOS 16.0, *), let device = videoDeviceInput?.device,
              let base = baseCaptureFormat, let zoomDims = zoomPhotoDimensions else { return }
        let needsFormat = device.activeFormat !== base
        let needsDims = photoOutput.maxPhotoDimensions.width != zoomDims.width
            || photoOutput.maxPhotoDimensions.height != zoomDims.height
        guard needsFormat || needsDims || captureFormatIsHighRes else { return }
        if needsFormat {
            session.beginConfiguration()
            do {
                try device.lockForConfiguration()
                device.activeFormat = base
                let cap = max(1, min(device.activeFormat.videoMaxZoomFactor, device.maxAvailableVideoZoomFactor))
                let desired = max(0.5, display) / max(0.5, lockedLens.displayBase)
                device.videoZoomFactor = min(max(min(desired, cap), max(1, device.minAvailableVideoZoomFactor)), cap)
                device.unlockForConfiguration()
            } catch {
                session.commitConfiguration()
                return
            }
            session.commitConfiguration()
        }
        captureFormatIsHighRes = false
        applyPhotoDimensions(zoomDims)
        setZoomInternal(max(0.5, display))
    }

    /// 相机界面上的采样标识：显示这一档实际会用的采集母版。
    /// 判定跟真实锁定的物理镜头走，不再靠虚拟设备的 activePrimaryConstituent 猜。
    private func samplingText(display: CGFloat) -> String {
        guard #available(iOS 16.0, *) else { return "采样 12MP" }
        let lens: ZoomLens
        switch sessionMode {
        case .moon: lens = .tele
        case .macro: lens = .ultraWide
        default: lens = ZoomLens.lens(forDisplay: display)
        }
        switch lens {
        case .ultraWide:
            // 超广角不是"天生只能 12MP"：16 Pro Max 这颗是 48MP 传感器，按它能报出来的尺寸走。
            guard highResolutionDimensions != nil, highResCaptureFormat != nil,
                  abs(display - 0.5) < 0.03 else {
                return "采样 12MP · 原生超广角 → 超分输出"
            }
            return highResolutionVerified[display] == false
                ? "采样 12MP · 超广角 48MP 不可用 → 超分输出"
                : "采样 48MP · 原生超广角"
        case .tele:
            return "采样 12MP · 原生长焦 → 超分输出"
        case .wide:
            guard highResolutionDimensions != nil, highResCaptureFormat != nil, abs(display - 1) < 0.03 else {
                return "采样 12MP · 主摄 → 超分输出"
            }
            return highResolutionVerified[1] == false ? "采样 12MP · 主摄 48MP 不可用 → 超分输出" : "采样 48MP · 原生主摄"
        }
    }

    /// 拍完统一回到 12MP 采集，让下一次拖动变焦仍处在变焦友好的格式上。
    private func restoreZoomDimensions() {
        restoreBaseCaptureFormat(display: max(0.5, lastRequestedDisplay))
    }

    /// 启动阶段校准一次设备坐标基准：把变焦压到 1.0，看实际接管的是哪颗镜头。
    /// 1.0 落在超广角上说明设备坐标 1.0 = 0.5×，显示倍率要再乘 2 才能对上焦距。
    private func calibrateDeviceUnit() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard !deviceUnitCalibrated else { return }
        deviceUnitCalibrated = true
        guard let device = videoDeviceInput?.device, device.constituentDevices.count > 1 else { return }
        // 启动阶段固定从 1× 校准，不跨线程读 @Published 的 displayZoom。
        let restore: CGFloat = 1
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = device.maxAvailableVideoZoomFactor >= 1 ? 1 : device.minAvailableVideoZoomFactor
            device.unlockForConfiguration()
        } catch {
            return
        }
        sessionQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }
            let ultraWideIsBase = Self.activeConstituentType(of: device) == .builtInUltraWideCamera
            let unit: CGFloat = ultraWideIsBase ? 2 : 1
            if abs(unit - self.deviceUnit) > 0.01 {
                self.deviceUnit = unit
            }
            // 用正确的基准重新落一次变焦，显示倍率与真实焦距从第一张起就对齐。
            self.setZoomInternal(restore)
        }
    }

    /// 只用于状态栏文案；不再据此拦截拍摄。镜头名直接取锁定的那颗，不去问虚拟设备。
    private func currentLensState(device: AVCaptureDevice, nativeFactor: CGFloat) -> (description: String, confirmed: Bool) {
        let display = nativeFactor * max(0.5, lockedLens.displayBase)
        return ("\(lockedLens.title) \(String(format: "%.1f", display))×", true)
    }

    private func applyDeviceTuning(_ value: CaptureTuning) {
        guard let device = videoDeviceInput?.device else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            let bias = min(device.maxExposureTargetBias, max(device.minExposureTargetBias, value.exposureBias))
            device.setExposureTargetBias(bias)
            if value.manualExposureEnabled, device.isExposureModeSupported(.custom) {
                let duration = CMTime(seconds: min(device.activeFormat.maxExposureDuration.seconds, max(device.activeFormat.minExposureDuration.seconds, value.shutterSeconds)), preferredTimescale: 1_000_000_000)
                let iso = min(device.activeFormat.maxISO, max(device.activeFormat.minISO, value.iso))
                device.setExposureModeCustom(duration: duration, iso: iso)
            }
            if value.manualWhiteBalanceEnabled, device.isWhiteBalanceModeSupported(.locked) {
                let temperature = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: value.whiteBalanceKelvin, tint: 0)
                let gains = device.deviceWhiteBalanceGains(for: temperature)
                device.setWhiteBalanceModeLocked(with: gains)
            } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            // 在虚拟多摄上强行 setFocusModeLocked 时，部分机型会抛 Objective-C 异常（Swift 接不住，
            // 表现为点进超级月亮就闪退），所以只有真正支持自定义焦点位置的设备才锁焦。
            if value.manualFocusEnabled, device.isLockingFocusWithCustomLensPositionSupported, device.isFocusModeSupported(.locked) {
                device.setFocusModeLocked(lensPosition: min(1, max(0, value.focusPosition)))
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isLowLightBoostSupported { device.automaticallyEnablesLowLightBoostWhenAvailable = true }
        } catch {
            DispatchQueue.main.async { self.statusMessage = "部分参数当前不可调" }
        }
    }

    private static func area(_ dimensions: CMVideoDimensions) -> Int {
        Int(dimensions.width) * Int(dimensions.height)
    }
    private func area(_ dimensions: CMVideoDimensions) -> Int { Self.area(dimensions) }

    /// 全幅视野格式：formatDescription 本身就有 8MP 以上，预览层拿到的就是完整传感器视野。
    private static func isFullField(_ format: AVCaptureDevice.Format) -> Bool {
        let dims = format.formatDescription.dimensions
        return Int(dims.width) * Int(dims.height) >= 8_000_000
    }

    @objc private func sessionRuntimeError(_ notification: Notification) {
        sessionQueue.async {
            if let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError, error.code == .mediaServicesWereReset {
                self.configureSession()
            }
            if !self.session.isRunning {
                self.session.startRunning()
                self.scheduleVirtualBaseCalibration()
            }
            DispatchQueue.main.async {
                self.isSessionRunning = self.session.isRunning
                self.statusMessage = self.session.isRunning ? "相机已自动恢复" : "相机恢复失败，请重新进入应用"
            }
        }
    }

    @objc private func sessionWasInterrupted(_ notification: Notification) {
        DispatchQueue.main.async { self.isSessionRunning = false }
    }

    @objc private func sessionInterruptionEnded(_ notification: Notification) {
        sessionQueue.async {
            if !self.session.isRunning {
                self.session.startRunning()
                self.scheduleVirtualBaseCalibration()
            }
            DispatchQueue.main.async {
                self.isSessionRunning = self.session.isRunning
                self.statusMessage = self.session.isRunning ? "相机已恢复" : "相机暂不可用"
            }
        }
    }

    @objc private func memoryWarning() {
        Task { await self.processor.handleMemoryWarning() }
        DispatchQueue.main.async {
            self.statusMessage = "内存紧张，将使用保守分块；失败时保留原始照片"
        }
    }

    private func finishGroupWithError(_ groupID: UUID, _ error: Error) {
        photoDelegateQueue.async {
            self.groups.removeValue(forKey: groupID)
            self.photoGroupIDs = self.photoGroupIDs.filter { $0.value != groupID }
            Task { @MainActor in
                self.isCapturing = false
                UIApplication.shared.isIdleTimerDisabled = false
                self.statusMessage = error.localizedDescription
                CameraHaptics.failure()
            }
        }
    }

    private func processGroup(_ groupID: UUID, _ group: CaptureGroup) {
        let images = group.images
        // 所有帧都到手了，立刻把采集尺寸退回 12MP，别让 48MP 的变焦限制拖到下一次取景。
        sessionQueue.async { self.restoreZoomDimensions() }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.processor.process(images: images, options: group.options) { progress in
                    Task { @MainActor in
                        guard self.isCapturing else { return }
                        if progress >= 1 || progress - self.lastReportedProgress >= 0.005 {
                            self.lastReportedProgress = progress
                            self.processingProgress = progress
                        }
                    }
                }
                // 强制保存：这个方法内部已经做了六条通道回退，不会再抛错把照片弄丢。
                let save = await PhotoLibrarySaver.save(data: result.data)
                // App 内相册要能立刻看到刚拍的这张：写进系统相册成功时也留一份**成片**
                // （和导出的是同一份字节，不是另存的相机原图）；失败时兜底副本已经在磁盘上了。
                if save.backupURL == nil, group.options.tuning.keepAlbumCopyEnabled {
                    _ = try? PhotoBackupStore.save(data: result.data)
                }
                await MainActor.run {
                    self.lastThumbnail = result.thumbnail
                    self.lastBackupURL = save.backupURL
                    self.isCapturing = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.processingProgress = 1
                    let processingMessage = result.warning ?? "已保存 \(group.options.resolution.title) · \(result.usedModel ? "\(result.modelName) 模型" : "兼容增强")"
                    self.statusMessage = save.warning ?? processingMessage
                    CameraHaptics.saved()
                    // 拍完把 30× 以上的实时超清重新接回去。
                    self.updateRealtimeSuperResIfNeeded()
                }
            } catch {
                await MainActor.run {
                    self.isCapturing = false
                UIApplication.shared.isIdleTimerDisabled = false
                    self.statusMessage = error.localizedDescription
                    CameraHaptics.failure()
                }
            }
        }
    }
}

extension CameraController: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        photoDelegateQueue.async {
            let id = photo.resolvedSettings.uniqueID
            guard let groupID = self.photoGroupIDs.removeValue(forKey: id), let group = self.groups[groupID] else { return }
            group.completed += 1
            if let error {
                group.lastError = error
            } else if let data = photo.fileDataRepresentation() {
                group.images.append(data)
                if group.options.sourceMetadata.isEmpty {
                    group.options.sourceMetadata = photo.metadata
                }
            } else {
                group.lastError = CameraError.emptyPhoto
            }
            guard group.completed >= group.expected else { return }
            self.groups.removeValue(forKey: groupID)
            self.photoGroupIDs = self.photoGroupIDs.filter { $0.value != groupID }
            if group.images.isEmpty {
                self.finishGroupWithError(groupID, group.lastError ?? CameraError.emptyPhoto)
            } else {
                group.options.frameCount = group.images.count
                self.processGroup(groupID, group)
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCapturingDeferredPhotoProxy deferredPhotoProxy: AVCaptureDeferredPhotoProxy?, error: Error?) {
        if let error {
            Task { @MainActor in self.statusMessage = "高质量照片处理提示：\(error.localizedDescription)" }
        }
    }
}

extension CameraController {
    /// 每 1.2 秒读一帧预览：找圆盘、算亮面比例与盈亏方向，更新左下角标签。
    /// 全部在 videoQueue 上跑（512 宽的灰度分析，单次几毫秒），主线程只收一个字符串。
    fileprivate func probeMoonPhase(_ buffer: CVPixelBuffer) {
        // v12.2：恢复侧向检测，但只做一件事——判断取景框里有没有**白色圆光源**，
        // 有就在左下角显示「已识别月亮」，没有就留空（拍摄时按普通照片出片）。
        // 频率压到 0.8 秒一次、缩略图 320 宽，单次几毫秒，绝不跟变焦写入抢算力。
        let now = CACurrentMediaTime()
        guard now - lastMoonProbeTime > 0.8, !moonProbeBusy else { return }
        lastMoonProbeTime = now
        let ci = CIImage(cvPixelBuffer: buffer)
        let longSide = max(ci.extent.width, ci.extent.height)
        guard longSide > 32 else { return }
        let scale = 320 / longSide
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let image = CIContext(options: [.cacheIntermediates: false])
            .createCGImage(scaled, from: scaled.extent) else { return }
        moonProbeBusy = true
        let sensitivity = tuning.moonRecognitionSensitivity
        probeQueue.async { [weak self] in
            let disc = MoonProcessor().detectDisc(in: image,
                                                  thresholds: .forSensitivity(sensitivity))
            DispatchQueue.main.async {
                guard let self else { return }
                self.moonProbeBusy = false
                let text = disc == nil ? "" : "已识别月亮"
                if self.moonPhaseLabel != text { self.moonPhaseLabel = text }
            }
        }
    }

    /// v11.2：月相标签已从取景框移除（用户要求不要图标、一律圆月），这里只负责清空。
    func refreshMoonPhaseLabelNow() {
        if !moonPhaseLabel.isEmpty { moonPhaseLabel = "" }
    }
}

extension CameraController {
    /// 亮度直方图：在 1/8 缩略上按 32 档统计，先 16×16 采样再归一化。
    /// 放在视频帧回调里做，每 8 帧才统计一次（≈7 次/秒），耗时可忽略。
    fileprivate func maybeUpdateHistogram(_ buffer: CVPixelBuffer) {
        histogramTick &+= 1
        guard histogramTick % 8 == 0 else { return }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard width > 8, height > 8 else { return }
        let step = max(2, min(width, height) / 64)
        var bins = [Float](repeating: 0, count: 32)
        var total: Float = 0
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var y = 0
        while y < height {
            var x = 0
            let row = y * rowBytes
            while x < width {
                let value = Float(ptr[row + x]) / 255
                // 0…1 压到 0…31，暗部略微展开：取景画面里大部分人眼关心的都在低段。
                let index = min(31, max(0, Int(value.squareRoot() * 31)))
                bins[index] += 1
                total += 1
                x += step
            }
            y += step
        }
        guard total > 0 else { return }
        var smoothed = [Float](repeating: 0, count: 32)
        for i in 0..<32 {
            let a = bins[max(0, i - 1)], b = bins[i], c = bins[min(31, i + 1)]
            smoothed[i] = (a + b * 2 + c) / 4
        }
        let peak = max(smoothed.max() ?? 1, 1)
        let normalized = smoothed.map { min(1, $0 / peak) }
        DispatchQueue.main.async { [weak self] in
            self?.lumaHistogram = normalized
        }
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard output === videoOutput else { return }
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if moonProbeFlag { probeMoonPhase(buffer) }
        if histogramFlag { maybeUpdateHistogram(buffer) }
        guard realtimeActiveFlag else { return }
        realtimeEnhancer.handle(pixelBuffer: buffer)
    }
}

/// 对焦状态：连续 / 点按临时 / 长按锁定。取景框据此画对焦括号。
enum FocusStateKind: Equatable {
    case continuous, tapped, locked
}

enum CameraError: LocalizedError {
    case deviceUnavailable
    case captureSettingsUnavailable
    case emptyPhoto

    var errorDescription: String? {
        switch self {
        case .deviceUnavailable: return "相机暂不可用，请稍后重试"
        case .captureSettingsUnavailable: return "当前相机不支持所选拍摄格式"
        case .emptyPhoto: return "未获得照片数据，请重新拍摄"
        }
    }
}
