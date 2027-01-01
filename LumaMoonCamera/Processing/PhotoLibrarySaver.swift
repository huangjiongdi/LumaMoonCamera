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
/// PhotoKit 服务暂时不可用，或者资源本身被判定无效。所以这里排一条完整的尝试链：
/// 授权 → 临时文件通道（原始 / 剥元数据 / JPEG 0.98，UTI 与扩展名都按真实字节对齐）
/// → UIImage 通道 → 老相册入口，外面再套三轮退避；只要有一条通过就算成功。
///
/// v2.3 起**不再在拍照后无条件保留原图**：正常路径只往系统相册写一份，沙盒里不留副本。
/// 只有整条链全败、照片确实还没进相册时，才落一次兜底副本并把「重试存相册 / 导出备份」
/// 露出来——这样既有"无论如何强制存进相册"，又不会每拍一张都在手机上多占一份原图。
enum PhotoLibrarySaver {
    /// 一份待写入的图片：数据 + **真实**容器类型。
    /// 3301 有一大类死在"扩展名/UTI 跟真实字节不一致"上，所以这里不再用"是不是 FF D8 开头"猜，
    /// 而是让 ImageIO 报出它自己认的 UTI，再把扩展名、uniformTypeIdentifier 全都对齐。
    private struct PreparedImage {
        let data: Data
        let uniformType: String
        let fileExtension: String
        let label: String
        let uiImage: UIImage?

        init(data: Data, label: String, decodeImage: Bool = false) {
            self.data = data
            self.label = label
            let isJPEGMagic = data.starts(with: [0xFF, 0xD8])
            let detected = PhotoLibrarySaver.detectUniformType(data)
                ?? (isJPEGMagic ? UTType.jpeg.identifier : UTType.heic.identifier)
            self.uniformType = detected
            switch detected {
            case UTType.jpeg.identifier: fileExtension = "jpg"
            case UTType.png.identifier: fileExtension = "png"
            case UTType.heif.identifier, UTType.heic.identifier: fileExtension = "heic"
            default: fileExtension = isJPEGMagic ? "jpg" : "heic"
            }
            // 只有小画布才额外解一张 UIImage（而且只给原始那份解一次）：200MP 再解一次就是几百 MB，
            // 宁可只走文件通道；同一份像素也不用为每个容器各解一遍。
            self.uiImage = decodeImage && PhotoLibrarySaver.pixelCount(data) <= 24_000_000
                ? UIImage(data: data) : nil
        }
    }

    static func save(data: Data, jpegFallback: (() -> Data?)? = nil) async -> PhotoSaveOutcome {
        // 先把授权拿到手：`.notDetermined` 状态下直接发 change request 会稳定吃 3301。
        _ = await ensureAccess(level: .addOnly)

        var variants: [PreparedImage] = [PreparedImage(data: data, label: "original", decodeImage: true)]
        // 去掉全部元数据的干净副本：3301 另一大类死在 EXIF/TIFF 里写进去的自定义字段上。
        if let clean = reencodeStrippingMetadata(data), clean != data {
            variants.append(PreparedImage(data: clean, label: "clean"))
        }
        // JPEG 0.98：容器换成最通用的那一种，几乎不会再出现"资源无效"。
        if let jpeg = jpegFallback?() ?? transcodeToJPEG(data) {
            variants.append(PreparedImage(data: jpeg, label: "jpeg"))
        }

        var lastError: String?
        var attempts = 0
        // 三轮：3301 很大一部分是相册服务瞬时忙、或上一次写入还没收尾，隔一会儿同一条通道就能过。
        let backoff: [UInt64] = [0, 500_000_000, 1_500_000_000]

        for delay in backoff {
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            let status = await ensureAccess(level: .addOnly)
            if status == .denied || status == .restricted {
                lastError = "相册权限不可用（\(status.rawValue)）"
                break
            }
            // 通道 1–3：文件通道，逐份换容器（原始 / 零元数据 / JPEG），UTI 与扩展名都按真实字节对齐。
            for variant in variants {
                attempts += 1
                do {
                    try await saveViaFile(variant)
                    return PhotoSaveOutcome(warning: nil, backupURL: nil, savedToLibrary: true)
                } catch {
                    lastError = "fileURL-\(variant.label)-addOnly：\(describe(error))"
                }
            }
            // 通道 4：交给 UIKit 自己编码，容器和 UTI 由系统决定，绕开"容器不被接受"这一类 3301。
            if let uiImage = variants.first?.uiImage {
                attempts += 1
                do {
                    try await saveViaUIImage(uiImage)
                    return PhotoSaveOutcome(warning: nil, backupURL: nil, savedToLibrary: true)
                } catch {
                    lastError = "uiimage-addOnly：\(describe(error))"
                }
                // 通道 5：最老的 UIImageWriteToSavedPhotosAlbum，走的是相册的老入口，容错最宽。
                attempts += 1
                if await saveViaSystemAlbum(uiImage) {
                    return PhotoSaveOutcome(warning: nil, backupURL: nil, savedToLibrary: true)
                }
                lastError = "uiimage-systemAlbum-addOnly：PHPhotosErrorDomain 3301"
            }
            // 通道 5 已经是最宽的一条，三轮都过不去就落副本，不再无限重试。
        }

        // 所有通道都没过：这时候才落一份完整母版（原尺寸、原画质、不压缩），让照片不至于丢。
        let local = try? PhotoBackupStore.save(data: data)
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .denied || status == .restricted {
            return PhotoSaveOutcome(warning: permissionNote(backupURL: local),
                                    backupURL: local,
                                    savedToLibrary: false)
        }
        let detail = lastError.map { "（\($0)）" } ?? ""
        let backupNote = local == nil
            ? "App 内副本也没写进去，请检查可用存储空间"
            : "照片已完整存入 App 内「清月照片」（原尺寸、原画质，没有压缩）；系统相册这次被系统拒绝，已自动重试 \(attempts) 次，点「重试存相册」可再写一遍"
        return PhotoSaveOutcome(warning: "系统相册这次没写进去\(detail)；\(backupNote)",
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

    /// ImageIO 自己认的 UTI。真实字节是什么，就让扩展名和 uniformTypeIdentifier 都跟着它走。
    private static func detectUniformType(_ data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String? else { return nil }
        return type
    }

    /// 文件通道：写临时文件 → 交给 PhotoKit，UTI 与扩展名都显式给出，不让它猜。
    private static func saveViaFile(_ image: PreparedImage) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LumaMoonSave_\(UUID().uuidString).\(image.fileExtension)")
        try image.data.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        let block: () -> Void = {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false
            // 扩展名与 UTI 必须彼此一致：3301 最常见的来源就是两者有一个和真实字节不符。
            options.uniformTypeIdentifier = image.uniformType
            options.originalFilename = "LumaMoon_\(UUID().uuidString.prefix(8)).\(image.fileExtension)"
            request.addResource(with: .photo, fileURL: url, options: options)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges(block) { success, error in
                if success { continuation.resume() }
                else { continuation.resume(throwing: error ?? PhotoSaveError.writeFailed) }
            }
        }
    }

    /// UIImage 通道：UIKit 内部自己编码，容器和 UTI 交给系统挑，绕开容器不被接受这一类 3301。
    private static func saveViaUIImage(_ image: UIImage) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            } completionHandler: { success, error in
                if success { continuation.resume() }
                else { continuation.resume(throwing: error ?? PhotoSaveError.writeFailed) }
            }
        }
    }

    /// 相册最老的入口 UIImageWriteToSavedPhotosAlbum：容错最宽，作为倒数第二条通道。
    static func saveViaSystemAlbum(_ image: UIImage) async -> Bool {
        await withCheckedContinuation { continuation in
            let writer = AlbumWriter(continuation: continuation)
            albumWriterQueue.sync { albumWriters[writer.id] = writer }
            writer.write(image)
            // 回调万一不来（极少见）也不能把整条保存链吊死。
            DispatchQueue.global().asyncAfter(deadline: .now() + 12) {
                writer.timeOut()
            }
        }
    }

    /// 老 API 需要 Objective-C 回调，这里用一个小对象把 continuation 接住。
    private final class AlbumWriter: NSObject {
        let id = UUID()
        private var continuation: CheckedContinuation<Bool, Never>?
        private let lock = NSLock()

        init(continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }

        func write(_ image: UIImage) {
            UIImageWriteToSavedPhotosAlbum(image, self,
                                           #selector(image(_:didFinishSavingWithError:contextInfo:)), nil)
        }

        @objc private func image(_ image: UIImage,
                                 didFinishSavingWithError error: Error?,
                                 contextInfo: UnsafeRawPointer) {
            finish(error == nil)
        }

        func timeOut() { finish(false) }

        private func finish(_ ok: Bool) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            guard let pending else { return }
            PhotoLibrarySaver.albumWriterQueue.sync { _ = PhotoLibrarySaver.albumWriters.removeValue(forKey: id) }
            pending.resume(returning: ok)
        }
    }

    private static let albumWriterQueue = DispatchQueue(label: "photo.save.album-writer")
    private static var albumWriters: [UUID: AlbumWriter] = [:]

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
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.98] as CFDictionary)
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
