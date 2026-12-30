import Foundation
import AVFoundation
import UIKit
import Photos

final class CameraController: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let sessionQueue = DispatchQueue(label: "camera.session", qos: .userInitiated)
    private let photoDelegateQueue = DispatchQueue(label: "camera.photo-delegate", qos: .userInitiated)
    private let processor = PhotoProcessor()

    @Published private(set) var authorizationDenied = false
    @Published private(set) var isSessionRunning = false
    @Published private(set) var isCapturing = false
    @Published private(set) var processingProgress: Double = 0
    @Published private(set) var statusMessage = "轻点快门拍摄"
    @Published private(set) var lastThumbnail: UIImage?
    @Published var mode: CaptureMode = .photo
    @Published var standardResolution: OutputResolution = .mp24
    @Published var superResolution: OutputResolution = .mp200
    @Published var selectedModel: SuperResolutionModelDefinition = .default
    @Published var flash: FlashSetting = .auto
    @Published var showGrid = true
    @Published var timerSeconds = 0
    @Published var tuning = CaptureTuning()
    @Published private(set) var displayZoom: CGFloat = 1
    @Published private(set) var nativeZoom: CGFloat = 1
    @Published private(set) var extraDigitalCrop: CGFloat = 1
    @Published private(set) var activeLensDescription = "广角 1×"
    @Published private(set) var nativeLensConfirmed = true
    @Published private(set) var lastBackupURL: URL?

    private var videoDeviceInput: AVCaptureDeviceInput?
    private var started = false
    private var sessionMode: CaptureMode = .photo
    private var selectedModels: [CaptureMode: SuperResolutionModelDefinition] = [:]
    private var modeZooms: [CaptureMode: CGFloat] = [.photo: 1, .superPixel: 1, .moon: 5]
    /// 设备坐标系里 1.0 对应 0.5× 还是 1×。constituentDevices 的顺序在不同机型上不一样，
    /// 所以先给默认值，session 跑起来后再用一次 1.0× 的实拍观察校准，避免 1× 实际用 0.5×。
    private var deviceUnit: CGFloat = 1
    private var deviceUnitCalibrated = false
    /// 采集尺寸固定为约 12MP 的变焦友好档；高像素档位改由超分上采样产出。
    private var zoomPhotoDimensions: CMVideoDimensions?
    private var captureTask: Task<Void, Never>?
    private var groups: [UUID: CaptureGroup] = [:]
    private var photoGroupIDs: [Int64: UUID] = [:]
    private let zoomLock = NSLock()
    private var zoomRequests = ZoomRequestState()
    private var lastReportedProgress = 0.0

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
        mode == .superPixel ? superResolution : standardResolution
    }

    override init() {
        super.init()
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
                self.calibrateDeviceUnit()
                DispatchQueue.main.async {
                    self.isSessionRunning = self.session.isRunning
                    self.statusMessage = self.session.isRunning ? "轻点快门拍摄" : "相机启动失败，请重新进入应用"
                }
            }
        }
    }

    func applicationDidEnterBackground() {
        UIApplication.shared.isIdleTimerDisabled = false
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
            if !self.session.isRunning { self.session.startRunning() }
            DispatchQueue.main.async { self.isSessionRunning = self.session.isRunning }
        }
    }

    func changeMode(_ newMode: CaptureMode) {
        guard newMode != mode, !isCapturing else { return }
        selectedModels[mode] = selectedModel
        modeZooms[mode] = displayZoom
        mode = newMode
        selectedModel = selectedModels[newMode] ?? newMode.defaultModel
        CameraHaptics.modeChanged()
        resetZoomRequests()
        let targetZoom = newMode == .moon ? 5 : (modeZooms[newMode] ?? 1)
        sessionQueue.async {
            // Keep the same virtual camera input. Rebuilding it for every mode used to race
            // pending zoom writes and could freeze or terminate a high-zoom session.
            self.sessionMode = newMode
            self.applyDeviceTuning(self.tuning)
            self.setZoomInternal(targetZoom)
        }
    }

    func setZoom(_ value: CGFloat) {
        guard mode != .moon, !isCapturing else { return }
        let clamped = min(CameraZoomMapping.maximumDisplayZoom, max(0.5, value))
        let target = mode == .superPixel ? CameraZoomMapping.nearestNativeZoom(to: clamped) : clamped
        DispatchQueue.main.async { self.displayZoom = target }
        zoomLock.lock()
        let shouldSchedule = zoomRequests.enqueue(target)
        zoomLock.unlock()
        guard shouldSchedule else { return }
        sessionQueue.async { self.drainZoomRequests() }
    }

    private func drainZoomRequests() {
        while true {
            zoomLock.lock()
            let next = zoomRequests.next()
            zoomLock.unlock()
            guard let requested = next else { return }
            setZoomInternal(requested)
        }
    }

    private func resetZoomRequests() {
        zoomLock.lock()
        zoomRequests.reset()
        zoomLock.unlock()
    }

    func setFlash() {
        flash.cycle()
        CameraHaptics.zoomTick()
    }

    func updateExposureBias(_ value: Float) {
        tuning.exposureBias = value
        applyTuning()
    }

    func applyTuning() {
        let value = tuning
        sessionQueue.async { self.applyDeviceTuning(value) }
    }

    func capturePhoto() {
        guard !isCapturing, isSessionRunning, !authorizationDenied else { return }
        isCapturing = true
        UIApplication.shared.isIdleTimerDisabled = true
        processingProgress = 0
        lastReportedProgress = 0
        lastBackupURL = nil
        statusMessage = timerSeconds > 0 ? "等待 \(timerSeconds) 秒" : "正在拍摄"
        CameraHaptics.shutter()
        let options = ProcessingOptions(
            mode: mode,
            resolution: currentResolution,
            model: selectedModel,
            tuning: tuning,
            extraDigitalCrop: extraDigitalCrop,
            displayZoom: mode == .moon ? 5 : displayZoom,
            nativeZoom: nativeZoom
        )
        let count = mode == .moon ? 3 : 1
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
            await MainActor.run { self.statusMessage = self.mode == .moon ? "正在拍摄月亮对齐帧" : "正在拍摄" }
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

        let device = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        guard let device else {
            DispatchQueue.main.async { self.statusMessage = "未找到可用后置相机" }
            return
        }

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

        if session.outputs.contains(photoOutput) == false {
            guard session.canAddOutput(photoOutput) else { return }
            session.addOutput(photoOutput)
        }
        photoOutput.maxPhotoQualityPrioritization = .quality
        // 虚拟多摄的基准焦段直接决定“显示倍率 → 设备倍率”的换算。constituentDevices 的顺序
        // 在不同机型/系统版本上并不一致，先给一个默认值，等 session 跑起来后用一次实拍观察校准。
        deviceUnit = CameraZoomMapping.deviceUnit(ultraWideIsBase: device.constituentDevices.first?.deviceType == .builtInUltraWideCamera)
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
            if let target = zoomPhotoDimensions {
                photoOutput.maxPhotoDimensions = target
            }
        }
        if photoOutput.isAutoDeferredPhotoDeliverySupported {
            photoOutput.isAutoDeferredPhotoDeliveryEnabled = true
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
            // 采集一律用约 12MP 的变焦友好尺寸：48MP 采集格式会把 videoMaxZoomFactor 压到 1×，
            // 拍高像素档位时切格式会让变焦越界并重配置 session（真机上表现为卡死/闪退）。
            // 48/50/64/100/200MP 全部由超分母版上采样得到，采集侧不再为此改尺寸。
            if let target = zoomPhotoDimensions {
                settings.maxPhotoDimensions = target
            }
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

    private func setZoomInternal(_ requestedDisplayZoom: CGFloat) {
        guard let device = videoDeviceInput?.device else { return }
        let requested: CGFloat
        switch sessionMode {
        case .moon: requested = 5
        case .superPixel: requested = CameraZoomMapping.nearestNativeZoom(to: requestedDisplayZoom)
        case .photo: requested = min(CameraZoomMapping.maximumDisplayZoom, max(0.5, requestedDisplayZoom))
        }
        var plan = CameraZoomPlan(nativeFactor: 1, extraCrop: 1)
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            // 变焦上限必须在 lock 之后读取：48MP 格式的 videoMaxZoomFactor 只有 1× 左右，
            // 锁之前读到的旧值会让赋值越界，AVFoundation 会抛 Objective-C 异常，Swift 接不住直接闪退。
            let cap = max(1, min(device.activeFormat.videoMaxZoomFactor, device.maxAvailableVideoZoomFactor))
            plan = CameraZoomMapping.plan(
                requested: requested,
                mode: sessionMode,
                maximumNative: cap,
                deviceUnit: deviceUnit
            )
            let lower = max(0.5, device.minAvailableVideoZoomFactor)
            let safe = min(max(plan.nativeFactor, lower), min(cap, device.maxAvailableVideoZoomFactor))
            if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
            if abs(device.videoZoomFactor - safe) > 0.001 {
                device.videoZoomFactor = safe
            }
        } catch {
            DispatchQueue.main.async { self.statusMessage = "镜头或变焦暂不可用，请重试" }
            return
        }
        let lensState = currentLensState(device: device, nativeFactor: plan.nativeFactor)
        DispatchQueue.main.async {
            self.displayZoom = requested
            self.nativeZoom = plan.nativeFactor
            self.extraDigitalCrop = plan.extraCrop
            self.activeLensDescription = lensState.description
            self.nativeLensConfirmed = lensState.confirmed
        }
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
            let ultraWideIsBase = device.activePrimaryConstituent?.deviceType == .builtInUltraWideCamera
            let unit: CGFloat = ultraWideIsBase ? 2 : 1
            if abs(unit - self.deviceUnit) > 0.01 {
                self.deviceUnit = unit
            }
            // 用正确的基准重新落一次变焦，显示倍率与真实焦距从第一张起就对齐。
            self.setZoomInternal(restore)
        }
    }

    /// 只用于状态栏文案；不再据此拦截拍摄。
    private func currentLensState(device: AVCaptureDevice, nativeFactor: CGFloat) -> (description: String, confirmed: Bool) {
        let display = nativeFactor / max(0.5, deviceUnit)
        let lens: String
        switch device.activePrimaryConstituent?.deviceType {
        case .builtInUltraWideCamera: lens = "超广角"
        case .builtInTelephotoCamera: lens = "长焦"
        case .builtInWideAngleCamera: lens = "广角"
        default:
            if display < 0.9 { lens = "超广角" }
            else if display >= 4.5 { lens = "长焦" }
            else { lens = "广角" }
        }
        return ("\(lens) \(String(format: "%.1f", display))×", true)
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

    @objc private func sessionRuntimeError(_ notification: Notification) {
        sessionQueue.async {
            if let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError, error.code == .mediaServicesWereReset {
                self.configureSession()
            }
            if !self.session.isRunning { self.session.startRunning() }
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
            if !self.session.isRunning { self.session.startRunning() }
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
                let save = try await PhotoLibrarySaver.save(data: result.data)
                await MainActor.run {
                    self.lastThumbnail = result.thumbnail
                    self.lastBackupURL = save.backupURL
                    self.isCapturing = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.processingProgress = 1
                    let processingMessage = result.warning ?? "已保存 \(group.options.resolution.title) · \(result.usedModel ? "\(result.modelName) 模型" : "兼容增强")"
                    self.statusMessage = save.warning ?? processingMessage
                    CameraHaptics.saved()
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
