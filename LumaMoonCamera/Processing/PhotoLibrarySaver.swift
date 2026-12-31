import Foundation
import Photos
import UIKit
import ImageIO
import UniformTypeIdentifiers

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

/// 强制保存到系统相册。
///
/// 3301 不是一条路能解决的错误：它可能是权限档位、UTI/文件扩展名推断、元数据、
/// PhotoKit 服务暂时不可用，或者资源本身被判定无效。所以这里不再"最多试 4 次就放弃"，
/// 而是排一条完整的尝试链，逐条换通道、换授权档位、换容器格式、换同步/异步 API，
/// 只要有一条通过就算成功。
///
/// v2.3 起**不再在拍照后无条件保留原图**：正常路径只往系统相册写一份，沙盒里不留副本。
/// 只有整条链全败、照片确实还没进相册时，才落一次兜底副本并把「重试存相册 / 导出备份」
/// 露出来——这样既有"无论如何强制存进相册"，又不会每拍一张都在手机上多占一份原图。
enum PhotoLibrarySaver {
    private struct SaveAttempt {
        let label: String
        let data: Data
        let isJPEG: Bool
        let level: PHAccessLevel
        let viaData: Bool
        let sync: Bool
    }

    static func save(data: Data, jpegFallback: (() -> Data?)? = nil) async -> PhotoSaveOutcome {
        let isJPEG = data.starts(with: [0xFF, 0xD8])
        var lastError: String?
        var permissionBlocked = 0

        var queue: [SaveAttempt] = [
            SaveAttempt(label: "fileURL-original-addOnly", data: data, isJPEG: isJPEG,
                        level: .addOnly, viaData: false, sync: false),
            SaveAttempt(label: "fileURL-original-readWrite", data: data, isJPEG: isJPEG,
                        level: .readWrite, viaData: false, sync: false),
            SaveAttempt(label: "data-original-addOnly", data: data, isJPEG: isJPEG,
                        level: .addOnly, viaData: true, sync: false)
        ]
        // 去掉全部元数据的干净副本：3301 有一大类死在 EXIF/TIFF 里写进去的自定义字段上。
        if let clean = reencodeStrippingMetadata(data) {
            queue.append(SaveAttempt(label: "fileURL-clean-addOnly", data: clean, isJPEG: false,
                                     level: .addOnly, viaData: false, sync: false))
        }
        // 最后两层换成 JPEG：容器换掉后 UTI 推断基本不会出错，再补一次同步写入。
        if let jpeg = jpegFallback?() ?? transcodeToJPEG(data) {
            queue.append(SaveAttempt(label: "fileURL-jpeg-addOnly", data: jpeg, isJPEG: true,
                                     level: .addOnly, viaData: false, sync: false))
            queue.append(SaveAttempt(label: "sync-jpeg-readWrite", data: jpeg, isJPEG: true,
                                     level: .readWrite, viaData: false, sync: true))
        }

        for (index, attempt) in queue.enumerated() {
            if index > 0 { try? await Task.sleep(nanoseconds: 250_000_000) }
            let status = await ensureAccess(level: attempt.level)
            if status == .denied || status == .restricted {
                permissionBlocked += 1
                lastError = "\(attempt.label)：权限不可用（\(status.rawValue)）"
                continue
            }
            do {
                if attempt.sync {
                    try saveSynchronously(attempt)
                } else if attempt.viaData {
                    try await saveViaData(attempt.data)
                } else {
                    try await saveViaTemporaryFile(attempt.data, isJPEG: attempt.isJPEG)
                }
                // 写进相册了就是成功，沙盒里不放任何副本。
                return PhotoSaveOutcome(warning: nil, backupURL: nil, savedToLibrary: true)
            } catch {
                lastError = "\(attempt.label)：\(describe(error))"
            }
        }

        // 六条通道全败：这时候才落一份完整母版（原尺寸、原画质、不压缩），让照片不至于丢。
        let local = try? PhotoBackupStore.save(data: data)
        if permissionBlocked >= queue.count {
            return PhotoSaveOutcome(warning: permissionNote(backupURL: local),
                                    backupURL: local,
                                    savedToLibrary: false)
        }
        let detail = lastError.map { "（\($0)）" } ?? ""
        let backupNote = local == nil
            ? "兜底副本也写入失败，请检查可用存储空间"
            : "照片已完整存入 App 内「清月照片」（原尺寸、原画质，没有压缩），可在「文件」App 打开，或点下方按钮再存一次"
        return PhotoSaveOutcome(warning: "系统相册写入失败\(detail)；\(backupNote)",
                                backupURL: local,
                                savedToLibrary: false)
    }

    /// 相册里已经有备份文件时的"再存一次"：读盘重走一遍完整链路。
    static func save(fileURL: URL) async -> PhotoSaveOutcome {
        guard let data = try? Data(contentsOf: fileURL) else {
            return PhotoSaveOutcome(warning: "备份文件读不出来，无法重试", backupURL: fileURL, savedToLibrary: false)
        }
        return await save(data: data)
    }

    private static func ensureAccess(level: PHAccessLevel) async -> PHAuthorizationStatus {
        var status = PHPhotoLibrary.authorizationStatus(for: level)
        if status == .notDetermined {
            status = await withCheckedContinuation { continuation in
                PHPhotoLibrary.requestAuthorization(for: level) { continuation.resume(returning: $0) }
            }
        }
        return status
    }

    private static func permissionNote(backupURL: URL?) -> String {
        let tail = backupURL == nil
            ? "App 内备份也写入失败，请检查可用存储空间"
            : "照片已完整存入 App 内「清月照片」，可在「文件」App 打开；到「设置 → 清月相机 → 照片」允许添加照片后再点重试即可进相册"
        return "相册权限被拒绝；\(tail)"
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code) \(ns.localizedDescription)"
    }

    private static func temporaryFileURL(isJPEG: Bool) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("LumaMoonSave_\(UUID().uuidString).\(isJPEG ? "jpg" : "heic")")
    }

    private static func saveViaTemporaryFile(_ data: Data, isJPEG: Bool) async throws {
        let url = temporaryFileURL(isJPEG: isJPEG)
        try data.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                // 显式给出文件名和扩展名：让 PhotoKit 不必猜 UTI，3301 的一个常见来源就是猜错。
                options.originalFilename = isJPEG ? "LumaMoon.JPG" : "LumaMoon.HEIC"
                request.addResource(with: .photo, fileURL: url, options: options)
            } completionHandler: { success, error in
                if success { continuation.resume() }
                else { continuation.resume(throwing: error ?? PhotoSaveError.writeFailed) }
            }
        }
    }

    private static func saveSynchronously(_ attempt: SaveAttempt) throws {
        let url = temporaryFileURL(isJPEG: attempt.isJPEG)
        try attempt.data.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        try PHPhotoLibrary.shared().performChangesAndWait {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false
            options.originalFilename = attempt.isJPEG ? "LumaMoon.JPG" : "LumaMoon.HEIC"
            request.addResource(with: .photo, fileURL: url, options: options)
        }
    }

    private static func saveViaData(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = data.starts(with: [0xFF, 0xD8]) ? "LumaMoon.JPG" : "LumaMoon.HEIC"
                request.addResource(with: .photo, data: data, options: options)
            } completionHandler: { success, error in
                if success { continuation.resume() }
                else { continuation.resume(throwing: error ?? PhotoSaveError.writeFailed) }
            }
        }
    }

    /// 重新编码一张"零元数据"的副本：只保留像素，不写任何 EXIF/TIFF 自定义字段。
    /// 只对 ≤120MP 做（再大解码一次就容易顶内存），超大的原图优先走原通道。
    private static func reencodeStrippingMetadata(_ data: Data) -> Data? {
        guard pixelCount(data) <= 120_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.heic.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.96] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// 只对 ≤120MP 的成片做转码：更大的画布在内存里再解一次有被系统杀掉的风险，
    /// 那种情况保住 App 内那份原图，比为了硬存相册把进程炸掉更划算。
    private static func transcodeToJPEG(_ data: Data) -> Data? {
        guard pixelCount(data) <= 120_000_000 else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private static func pixelCount(_ data: Data) -> Double {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue else { return .greatestFiniteMagnitude }
        return width * height
    }
}

enum PhotoBackupStore {
    /// 拍照兜底副本的文件名前缀。图库「再增强」导出的成片用别的命名，绝不能被这里误删。
    static let cameraBackupPrefix = "LumaMoon_"

    /// 「App 内相册最新一张」的标记文件名。图库打开时按它选片，
    /// 修掉「点缩略图却看到旧照片」——只按时间排序时，同秒写入或残留旧文件都会选错。
    static let latestFilenameKey = "LumaMoon.latestAlbumFilename"

    static var latestFilename: String? {
        get { UserDefaults.standard.string(forKey: latestFilenameKey) }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: latestFilenameKey)
            } else {
                UserDefaults.standard.removeObject(forKey: latestFilenameKey)
            }
        }
    }

    static func save(data: Data, directory: URL? = nil, filename: String? = nil) throws -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = directory ?? documents.appendingPathComponent("清月照片", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let isJPEG = data.starts(with: [0xFF, 0xD8])
        let filename = filename ?? "\(cameraBackupPrefix)\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(8))"
        let url = directory.appendingPathComponent("\(filename).\(isJPEG ? "jpg" : "heic")")
        try data.write(to: url, options: .atomic)
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]), values.fileSize == data.count else {
            throw ProcessingError.encodingFailed
        }
        // 写成功就把它标成「最新一张」，图库据此定位，而不是靠时间排序猜。
        // 只在默认目录（真正的 App 内相册）记录，测试用的临时目录不污染标记。
        if directory == Self.defaultDirectory {
            latestFilename = url.lastPathComponent
        }
        return url
    }

    /// 拍照兜底副本的数量与占用字节数，给设置页显示"内存占用"。
    static func cameraBackupStats(directory: URL? = nil) -> (count: Int, bytes: Int) {
        let directory = directory ?? defaultDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
        ) else { return (0, 0) }
        var count = 0
        var bytes = 0
        for file in files where file.lastPathComponent.hasPrefix(cameraBackupPrefix) {
            count += 1
            bytes += (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        }
        return (count, bytes)
    }

    /// 清掉拍照兜底副本，图库导出成片原样保留。返回删除个数。
    @discardableResult
    static func clearCameraBackups(directory: URL? = nil) -> Int {
        let directory = directory ?? defaultDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return 0 }
        var removed = 0
        var removedLatest = false
        for file in files where file.lastPathComponent.hasPrefix(cameraBackupPrefix) {
            if file.lastPathComponent == latestFilename { removedLatest = true }
            if (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
        }
        // 刚被清掉的那张不能再当"最新"，否则图库下次打开会指向一个不存在的文件。
        if removedLatest { latestFilename = nil }
        return removed
    }

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("清月照片", isDirectory: true)
    }
}
