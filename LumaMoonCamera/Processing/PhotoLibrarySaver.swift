import Foundation
import Photos

enum PhotoLibrarySaver {
    static func save(data: Data) async throws -> String? {
        let status = await requestAccess()
        guard status == .authorized || status == .limited else {
            let url = try saveInsideApplication(data: data)
            return "相册权限未开启，照片已保存到应用文档：\(url.lastPathComponent)"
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
            return nil
        } catch {
            let url = try saveInsideApplication(data: data)
            return "相册写入失败，照片已安全保存到应用文档：\(url.lastPathComponent)"
        }
    }

    private static func requestAccess() async -> PHAuthorizationStatus {
        let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if current != .notDetermined { return current }
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { continuation.resume(returning: $0) }
        }
    }

    private static func saveInsideApplication(data: Data) throws -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = documents.appendingPathComponent("清月照片", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let isJPEG = data.starts(with: [0xFF, 0xD8])
        let url = directory.appendingPathComponent("LumaMoon_\(Int(Date().timeIntervalSince1970)).\((isJPEG ? "jpg" : "heic"))")
        try data.write(to: url, options: .atomic)
        return url
    }
}
