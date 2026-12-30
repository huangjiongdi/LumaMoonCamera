import Foundation
import Photos

struct PhotoSaveOutcome {
    let warning: String?
    let backupURL: URL?
}

enum PhotoLibrarySaver {
    static func save(data: Data) async throws -> PhotoSaveOutcome {
        let status = await requestAccess()
        guard status == .authorized || status == .limited else {
            let url = try PhotoBackupStore.save(data: data)
            return PhotoSaveOutcome(
                warning: "相册权限未开启（\(status.rawValue)）；已保存应用备份，可点下方“导出备份”",
                backupURL: url
            )
        }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, data: data, options: nil)
                } completionHandler: { success, error in
                    if success { continuation.resume() }
                    else { continuation.resume(throwing: error ?? ProcessingError.encodingFailed) }
                }
            }
            // Keep an app-local copy so the in-app gallery always has the photo.
            let local = try? PhotoBackupStore.save(data: data)
            return PhotoSaveOutcome(warning: nil, backupURL: local)
        } catch {
            let url = try PhotoBackupStore.save(data: data)
            return PhotoSaveOutcome(
                warning: "相册写入失败：\(error.localizedDescription)；已保存应用备份，可点下方“导出备份”",
                backupURL: url
            )
        }
    }

    private static func requestAccess() async -> PHAuthorizationStatus {
        let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if current != .notDetermined { return current }
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { continuation.resume(returning: $0) }
        }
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
