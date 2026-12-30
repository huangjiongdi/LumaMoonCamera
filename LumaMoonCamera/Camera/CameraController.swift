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
    @Published var superResolution: OutputResolution = .mp100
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
    private var lockedLensType: AVCaptureDevice.DeviceType?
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
        guard mode != .moon else { return }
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
            extraDigitalCrop: mode == .superPixel ? 1 : extraDigitalCrop,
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
                if options.mode != .photo && !self.nativeLensMatchesRequest(for: options.mode) {
                    self.finishGroupWithError(groupID, CameraError.nativeLensUnavailable)
                    return
                }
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
        if #available(iOS 16.0, *) {
            let supported = device.activeFormat.supportedMaxPhotoDimensions.sorted { area($0) < area($1) }
            if let largest = supported.last { photoOutput.maxPhotoDimensions = largest }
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
            let requestedMP = options.mode == .superPixel ? 48 : min(options.resolution.rawValue, 48)
            let targetPixels = requestedMP * 1_000_000
            let supported = device.activeFormat.supportedMaxPhotoDimensions
            if let best = supported.min(by: { abs(area($0) - targetPixels) < abs(area($1) - targetPixels) }) {
                settings.maxPhotoDimensions = best
            }
        } else {
            settings.isHighResolutionPhotoEnabled = options.resolution.rawValue >= 48 || options.mode == .superPixel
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
        let cap = max(0.5, min(device.activeFormat.videoMaxZoomFactor, device.maxAvailableVideoZoomFactor))
        let plan = CameraZoomMapping.plan(requested: requested, mode: sessionMode, maximumNative: cap)
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            try applyLensPolicyLocked(device: device, nativeFactor: plan.nativeFactor)
            if abs(device.videoZoomFactor - plan.nativeFactor) > 0.0001 {
                if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
                device.videoZoomFactor = plan.nativeFactor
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

    private func expectedLens(for mode: CaptureMode, nativeFactor: CGFloat) -> AVCaptureDevice.DeviceType? {
        guard mode != .photo else { return nil }
        if mode == .moon || nativeFactor >= 4 { return .builtInTelephotoCamera }
        if nativeFactor < 0.75 { return .builtInUltraWideCamera }
        return .builtInWideAngleCamera
    }

    private func applyLensPolicyLocked(device: AVCaptureDevice, nativeFactor: CGFloat) throws {
        let isVirtual = device.deviceType == .builtInTripleCamera || device.deviceType == .builtInDualWideCamera
        guard isVirtual, device.isPrimaryConstituentDeviceSwitchingBehaviorSupported else {
            lockedLensType = nil
            return
        }
        let expected = expectedLens(for: sessionMode, nativeFactor: nativeFactor)
        guard let expected else {
            if lockedLensType != nil {
                device.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: [])
                lockedLensType = nil
            }
            return
        }
        // The public API can only pin the currently active constituent, so wait until the
        // requested zoom has made the system select the target lens, then lock it in place.
        guard device.activePrimaryConstituent?.deviceType == expected else {
            if lockedLensType != nil {
                device.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: [])
                lockedLensType = nil
            }
            return
        }
        if lockedLensType != expected {
            device.setPrimaryConstituentDeviceSwitchingBehavior(.locked, restrictedSwitchingBehaviorConditions: [])
        }
        lockedLensType = expected
    }

    private func nativeLensMatchesRequest(for mode: CaptureMode) -> Bool {
        guard let device = videoDeviceInput?.device else { return false }
        let expected = expectedLens(for: mode, nativeFactor: device.videoZoomFactor)
        guard let expected else { return true }
        let active = device.activePrimaryConstituent ?? (device.deviceType == expected ? device : nil)
        return active?.deviceType == expected
    }

    private func currentLensState(device: AVCaptureDevice, nativeFactor: CGFloat) -> (description: String, confirmed: Bool) {
        let expected = expectedLens(for: sessionMode, nativeFactor: nativeFactor)
        let activeType = device.activePrimaryConstituent?.deviceType ?? expected ?? device.deviceType
        let name: String
        switch activeType {
        case .builtInUltraWideCamera: name = "超广角 0.5×"
        case .builtInTelephotoCamera: name = "长焦 5×"
        default: name = nativeFactor > 1.5 ? "广角裁切/融合" : "广角 1×"
        }
        let confirmed = expected == nil || activeType == expected
        return (confirmed ? name : "\(name) · 等待目标镜头", confirmed)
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
            if value.manualFocusEnabled || sessionMode == .moon, device.isFocusModeSupported(.locked) {
                device.setFocusModeLocked(lensPosition: min(1, max(0, value.focusPosition)))
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isLowLightBoostSupported { device.automaticallyEnablesLowLightBoostWhenAvailable = sessionMode != .moon }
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
    case nativeLensUnavailable
    case emptyPhoto

    var errorDescription: String? {
        switch self {
        case .deviceUnavailable: return "相机暂不可用，请稍后重试"
        case .captureSettingsUnavailable: return "当前相机不支持所选拍摄格式"
        case .nativeLensUnavailable: return "目标原生镜头尚未就位，请保持画面稳定后重试"
        case .emptyPhoto: return "未获得照片数据，请重新拍摄"
        }
    }
}
