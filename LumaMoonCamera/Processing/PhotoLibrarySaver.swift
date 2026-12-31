import Foundation
import Photos
import UIKit
import ImageIO

struct PhotoSaveOutcome {
    /// 给用户看的中文提示；nil 表示已经正常写进系统相册。
    let warning: String?
    let backupURL: URL?
    /// 是否真的写进了系统相册。
    let savedToLibrary: Bool
}

enum PhotoSaveError: LocalizedError {
    case writeFailed
    case noData

    var errorDescription: String? {
        switch self {
        case .writeFailed: return "系统相册拒绝写入"
        case .noData: return "备份文件读不出来"
        }
    }
}

enum PhotoLibrarySaver {
    /// 强制保存：无论如何都要留下一张照片。
    ///
    /// 顺序是「App 内母版 → 临时文件通道 → 数据通道 → 升级到完全访问 → JPEG 降级重试」。
    /// 相册那一环无论怎么失败，App 内母版在这之前就已经落盘（Documents/清月照片，
    /// 已在 Info.plist 开了 UIFileSharingEnabled，可以用「文件」App 直接拿到）。
    static func save(data: Data, jpegFallback: (() -> Data?)? = nil) async -> PhotoSaveOutcome {
        // 第一件事：无条件先在沙盒里落一份母版，后面相册怎么折腾都不会丢照片。
        let local = try? PhotoBackupStore.save(data: data)
        var payload = data
        var isJPEG = payload.starts(with: [0xFF, 0xD8])
        var lastError: String?
        var convertedToJPEG = false

        for attempt in 0..<4 {
            let status = await ensureAccess(upgrade: attempt >= 2)
            if status == .denied || status == .restricted {
                return PhotoSaveOutcome(
                    warning: permissionNote(status, backupURL: local),
                    backupURL: local,
                    savedToLibrary: false
                )
            }
            do {
                if attempt == 1 {
                    // 走文件通道：绕开 addResource(data:) 对 UTI 的推断，3301 大多死在这一步。
                    try await saveViaTemporaryFile(data: payload, isJPEG: isJPEG)
                } else {
                    try await saveViaData(payload)
                }
                return PhotoSaveOutcome(warning: nil, backupURL: local, savedToLibrary: true)
            } catch {
                lastError = error.localizedDescription
            }
            // 第三轮之后再失败：把 HEIC 换成 JPEG 试最后一次（相册对 HEIC 元数据更挑）。
            if attempt == 2, !convertedToJPEG {
                convertedToJPEG = true
                if let converted = jpegFallback?() ?? transcodeToJPEG(data) {
                    payload = converted
                    isJPEG = true
                }
            }
        }

        let detail = lastError.map { "（\($0)）" } ?? ""
        let backupNote = local == nil ? "App 内备份也写入失败，请检查可用存储空间" : "照片已强制存入 App 内「清月照片」，可在「文件」App 里打开，或点下方按钮重试"
        return PhotoSaveOutcome(
            warning: "系统相册写入失败\(detail)；\(backupNote)",
            backupURL: local,
            savedToLibrary: false
        )
    }

    /// 相册里已经有备份文件时的"再存一次"：读盘重走一遍完整链路。
    static func save(fileURL: URL) async -> PhotoSaveOutcome {
        guard let data = try? Data(contentsOf: fileURL) else {
            return PhotoSaveOutcome(warning: "备份文件读不出来，无法重试", backupURL: fileURL, savedToLibrary: false)
        }
        return await save(data: data)
    }

    private static func ensureAccess(upgrade: Bool) async -> PHAuthorizationStatus {
        let level: PHAccessLevel = upgrade ? .readWrite : .addOnly
        var status = PHPhotoLibrary.authorizationStatus(for: level)
        if status == .notDetermined {
            status = await withCheckedContinuation { continuation in
                PHPhotoLibrary.requestAuthorization(for: level) { continuation.resume(returning: $0) }
            }
        }
        // 只被拒了"添加"这一档时，再看完全访问是不是已经开着（很多用户只关了前者）。
        if status == .denied || status == .restricted {
            let otherLevel: PHAccessLevel = upgrade ? .addOnly : .readWrite
            let other = PHPhotoLibrary.authorizationStatus(for: otherLevel)
            if other == .authorized || other == .limited { return other }
            if other == .notDetermined {
                let granted = await withCheckedContinuation { continuation in
                    PHPhotoLibrary.requestAuthorization(for: otherLevel) { continuation.resume(returning: $0) }
                }
                if granted == .authorized || granted == .limited { return granted }
            }
        }
        return status
    }

    private static func permissionNote(_ status: PHAuthorizationStatus, backupURL: URL?) -> String {
        let reason: String
        switch status {
        case .restricted: reason = "相册权限被系统限制"
        case .denied: reason = "相册权限被拒绝"
        default: reason = "相册权限不可用（\(status.rawValue)）"
        }
        let tail = backupURL == nil
            ? "App 内备份也写入失败，请检查可用存储空间"
            : "照片已强制存入 App 内「清月照片」，可在「文件」App 里打开；到「设置 → 清月相机 → 照片」打开权限后再点重试即可进相册"
        return "\(reason)；\(tail)"
    }

    private static func saveViaTemporaryFile(data: Data, isJPEG: Bool) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LumaMoonSave_\(UUID().uuidString).\(isJPEG ? "jpg" : "heic")")
        try data.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                request.addResource(with: .photo, fileURL: url, options: options)
            } completionHandler: { success, error in
                if success { continuation.resume() }
                else { continuation.resume(throwing: error ?? PhotoSaveError.writeFailed) }
            }
        }
    }

    private static func saveViaData(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
            } completionHandler: { success, error in
                if success { continuation.resume() }
                else { continuation.resume(throwing: error ?? PhotoSaveError.writeFailed) }
            }
        }
    }

    /// 只对 ≤48MP 的成片做转码：200/400MP 的画布在内存里解开会直接把 App 顶掉，
    /// 那种情况宁可保住 App 内备份，也不为了硬存相册把进程炸了。
    private static func transcodeToJPEG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width * height <= 48_000_000 else { return nil }
        guard let image = UIImage(data: data) else { return nil }
        return image.jpegData(compressionQuality: 0.95)
    }
}

enum PhotoBackupStore {
    static func save(data: Data, directory: URL? = nil, filename: String? = nil) throws -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = directory ?? documents.appendingPathComponent("清月照片", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let isJPEG = data.starts(with: [0xFF, 0xD8])
        let filename = filename ?? "LumaMoon_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(8))"
        let url = directory.appendingPathComponent("\(filename).\(isJPEG ? "jpg" : "heic")")
        try data.write(to: url, options: .atomic)
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]), values.fileSize == data.count else {
            throw ProcessingError.encodingFailed
        }
        return url
    }
}
