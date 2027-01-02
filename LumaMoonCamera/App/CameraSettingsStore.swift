import Foundation

/// 上一次拍摄用过的全部设置。只存值类型，读回来直接套到 CameraController 上。
struct PersistedCameraSettings: Codable, Equatable {
    /// 记忆模式：关掉就不再保存，也不再读回上一次的设置。
    var remember: Bool
    var tuning: CaptureTuning
    var modeRaw: Int
    var standardResolutionRaw: Int
    var superResolutionRaw: Int
    var macroResolutionRaw: Int
    /// 模型条目 id（权重名@预设），按模式各存一份，切回去还是上次那只。
    var modelIDs: [String: String]
    var flashRaw: String
    var showGrid: Bool
    var timerSeconds: Int

    static let fresh = PersistedCameraSettings(
        remember: true,
        tuning: CaptureTuning(),
        modeRaw: CaptureMode.photo.rawValue,
        standardResolutionRaw: OutputResolution.mp24.rawValue,
        superResolutionRaw: OutputResolution.mp200.rawValue,
        macroResolutionRaw: OutputResolution.mp48.rawValue,
        modelIDs: [:],
        flashRaw: FlashSetting.auto.rawValue,
        showGrid: true,
        timerSeconds: 0
    )
}

/// UserDefaults 落盘。故意用 JSON 而不是逐键读写：设置项一多，逐键很容易漏。
enum CameraSettingsStore {
    static let defaultsKey = "LumaMoonCamera.persistedSettings.v2"
    static let rememberKey = "LumaMoonCamera.rememberSettings"

    static func load() -> PersistedCameraSettings? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(PersistedCameraSettings.self, from: data)
    }

    static func save(_ settings: PersistedCameraSettings) {
        UserDefaults.standard.set(settings.remember, forKey: rememberKey)
        guard settings.remember else {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
            return
        }
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    /// 关掉记忆模式时调用：把已存的那份也清掉，避免下次打开又"复活"旧设置。
    static func clear() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        UserDefaults.standard.set(false, forKey: rememberKey)
    }

    /// 按 id 找回模型条目。切换模式后模型列表不同，找不到就退回该模式默认模型。
    static func model(id: String?, for mode: CaptureMode) -> SuperResolutionModelDefinition? {
        guard let id, !id.isEmpty else { return nil }
        if let hit = mode.models.first(where: { $0.id == id }) { return hit }
        // 六模式条目的 id 带模式前缀，换模式后可能出现在另一张表里；
        // 只在 allBase（无前缀）里找会找不到 → 静默回落默认，用户看到的就是"选了模型没用"。
        if let hit = SuperResolutionModelDefinition.allBase.first(where: { $0.id == id }) { return hit }
        for other in [CaptureMode.photo, .moon, .superPixel, .macro] {
            if let hit = other.models.first(where: { $0.id == id }) { return hit }
        }
        return nil
    }
}
