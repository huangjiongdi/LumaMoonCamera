import SwiftUI
import CoreImage
import CoreMotion
import ImageIO
import UIKit

struct GalleryItem: Identifiable, Hashable {
    let id: String
    let url: URL
}

enum GalleryLibrary {
    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("清月照片", isDirectory: true)
    }

    static func load() -> [GalleryItem] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return files
            .filter { ["jpg", "jpeg", "heic", "png"].contains($0.pathExtension.lowercased()) }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if l != r { return l > r }
                // 同一秒内连续写入（拍照 + 图库再处理）时按文件名兜底：文件名里带毫秒时间戳，
                // 字典序就是先后序。只按修改时间排会在同秒里随机选，看起来就是"点开不是最新那张"。
                return lhs.lastPathComponent > rhs.lastPathComponent
            }
            .map { GalleryItem(id: $0.lastPathComponent, url: $0) }
    }

    /// 刚写入相册的那一张。图库打开时优先定位到它，而不是靠排序猜。
    static var latestFilename: String? { PhotoBackupStore.latestFilename }
}

enum GalleryPipeline {
    static func run(
        sourceURL: URL,
        enhancement: GalleryEnhancement,
        option: GalleryOption?,
        progress: @escaping (Double) -> Void
    ) throws -> URL {
        guard let image = UIImage(contentsOfFile: sourceURL.path),
              let cg = image.cgImage else { throw ProcessingError.invalidImage }
        let context = CIContext(options: [.cacheIntermediates: false])
        var working = cg
        progress(0.05)

        switch enhancement {
        case .reflection:
            let strength = Double(option?.detail ?? 5) / 10.0
            working = try suppressReflections(cg, strength: strength, context: context)
            progress(0.9)
        case .resuper:
            if let option, let definition = SuperResolutionModelDefinition.all.first(where: { $0.baseID == option.id }) {
                let engine = SuperResolutionEngine()
                let tuning = CaptureTuning()
                working = try engine.process(
                    cg,
                    resolution: .mp12,
                    model: definition,
                    tuning: tuning,
                    effort: ProcessingEffort.make(tuning: tuning, displayZoom: 1)
                ) { value in progress(0.05 + value * 0.85) }
            }
        case .macro:
            if let option, let definition = SuperResolutionModelDefinition.all.first(where: { $0.baseID == option.id }) {
                let engine = SuperResolutionEngine()
                let macroTuning = CaptureTuning(sharpening: 0.6, noiseReduction: 0.3)
                let upscaled = try engine.process(
                    cg,
                    resolution: .mp12,
                    model: definition,
                    tuning: macroTuning,
                    effort: ProcessingEffort.make(tuning: macroTuning, displayZoom: 1)
                ) { value in progress(0.05 + value * 0.75) }
                working = try sharpenMacro(upscaled, context: context)
            } else {
                working = try sharpenMacro(cg, context: context)
            }
            progress(0.9)
        }

        let data = try encodeJPEG(working, quality: 0.95)
        let base = sourceURL.deletingPathExtension().lastPathComponent
        let url = try PhotoBackupStore.save(
            data: data,
            filename: "\(base)_\(enhancement.rawValue)_\(Int(Date().timeIntervalSince1970))"
        )
        progress(1)
        return url
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            throw ProcessingError.encodingFailed
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ProcessingError.encodingFailed }
        return data as Data
    }

    /// Algorithmic specular suppression: pulls highlight energy down, mutes the brightest
    /// cluster, then mixes the result back by strength so real texture is not destroyed.
    private static func suppressReflections(_ image: CGImage, strength: Double, context: CIContext) throws -> CGImage {
        let source = CIImage(cgImage: image)
        let highlight = CIFilter(name: "CIHighlightShadowAdjust", parameters: [
            kCIInputImageKey: source,
            "inputHighlightAmount": 1.0 - 0.9 * strength,
            "inputShadowAmount": 0.15 * strength,
            "inputRadius": 2.0
        ])?.outputImage ?? source
        let muted = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: highlight,
            kCIInputSaturationKey: 1.0 - 0.35 * strength,
            kCIInputContrastKey: 1.0 + 0.06 * strength
        ])?.outputImage ?? highlight
        let mixed = CIFilter(name: "CIDissolveTransition", parameters: [
            kCIInputImageKey: muted,
            kCIInputTargetImageKey: source,
            kCIInputTimeKey: 1.0 - 0.72 * strength
        ])?.outputImage ?? muted
        guard let output = context.createCGImage(mixed, from: source.extent) else {
            throw ProcessingError.encodingFailed
        }
        return output
    }

    private static func sharpenMacro(_ image: CGImage, context: CIContext) throws -> CGImage {
        let source = CIImage(cgImage: image)
        let sharp = CIFilter(name: "CIUnsharpMask", parameters: [
            kCIInputImageKey: source,
            kCIInputRadiusKey: 2.6,
            kCIInputIntensityKey: 0.65
        ])?.outputImage ?? source
        let vibrant = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: sharp,
            kCIInputSaturationKey: 1.05,
            kCIInputContrastKey: 1.05
        ])?.outputImage ?? sharp
        guard let output = context.createCGImage(vibrant, from: source.extent) else {
            throw ProcessingError.encodingFailed
        }
        return output
    }
}

@MainActor
final class GalleryViewModel: ObservableObject {
    @Published var items: [GalleryItem] = []
    @Published var selection = 0
    @Published var enhancement: GalleryEnhancement = .resuper
    @Published var chosen: [GalleryEnhancement: String] = [
        .resuper: GalleryCatalog.resuper.first?.id ?? "",
        .macro: GalleryCatalog.macro.first?.id ?? "",
        .reflection: GalleryCatalog.reflection.first?.id ?? ""
    ]
    @Published var isProcessing = false
    @Published var progress: Double = 0
    @Published var message: String?

    /// 重新读盘。`preferLatest` 为真（每次打开图库）时直接定位到刚写进来的那张，
    /// 修掉「点缩略图却看到上一张/旧照片」的毛病。
    func reload(preferLatest: Bool = false) {
        items = GalleryLibrary.load()
        guard !items.isEmpty else {
            selection = 0
            return
        }
        if preferLatest {
            if let latest = GalleryLibrary.latestFilename,
               let index = items.firstIndex(where: { $0.id == latest }) {
                selection = index
            } else {
                selection = 0
            }
            return
        }
        selection = min(selection, items.count - 1)
    }

    func apply() {
        guard !isProcessing, items.indices.contains(selection) else { return }
        let sourceURL = items[selection].url
        let enhancement = self.enhancement
        let option = GalleryCatalog.options(for: enhancement).first { $0.id == chosen[enhancement] }
        isProcessing = true
        progress = 0
        message = nil

        Task {
            do {
                let url = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            let result = try GalleryPipeline.run(
                                sourceURL: sourceURL,
                                enhancement: enhancement,
                                option: option
                            ) { value in
                                Task { @MainActor in self.progress = value }
                            }
                            continuation.resume(returning: result)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                progress = 1
                // 处理完的成片直接写进系统相册，不用再回主界面二次导出。
                let data = (try? Data(contentsOf: url)) ?? Data()
                var saveNote = ""
                if !data.isEmpty {
                    do {
                        let outcome = await PhotoLibrarySaver.save(data: data)
                        if let warning = outcome.warning {
                            saveNote = "；\(warning)"
                        } else {
                            saveNote = "；已存入系统相册"
                        }
                    } catch {
                        saveNote = "；系统相册写入失败：\(error.localizedDescription)"
                    }
                }
                isProcessing = false
                message = "已保存：\(enhancement.rawValue)\(saveNote)"
                reload()
                if let index = items.firstIndex(where: { $0.url == url }) { selection = index }
            } catch {
                isProcessing = false
                message = "处理失败：\(error.localizedDescription)"
            }
        }
    }
}

struct GalleryView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = GalleryViewModel()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 10) {
                header
                content
                controls
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            if model.isProcessing { processingOverlay }
        }
        .onAppear { model.reload(preferLatest: true) }
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack {
            Button { dismiss() } label: {
                Label("返回拍照", systemImage: "chevron.left")
                    .font(.subheadline.weight(.semibold))
            }
            Spacer()
            Text(model.items.isEmpty ? "相册" : "\(model.selection + 1) / \(model.items.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .frame(height: 36)
    }

    @ViewBuilder
    private var content: some View {
        if model.items.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "photo.on.rectangle.angled").font(.largeTitle)
                Text("还没有照片").font(.headline)
                Text("回到拍照界面拍一张，处理后会自动进入这里").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TabView(selection: $model.selection) {
                ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                    if let image = UIImage(contentsOfFile: item.url.path) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .tag(index)
                    } else {
                        Color.black.tag(index)
                    }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            // 文件列表一变就重建分页视图：否则 TabView 会缓存旧页，划到"最新"那页还是上一次的图像。
            .id("\(model.items.count)|\(model.items.first?.id ?? "")")
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                ForEach(GalleryEnhancement.allCases) { item in
                    Button {
                        model.enhancement = item
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: item.symbol).font(.system(size: 15, weight: .semibold))
                            Text(item.rawValue).font(.system(size: 10, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(model.enhancement == item ? Color.yellow.opacity(0.9) : Color.white.opacity(0.08))
                        )
                        .foregroundStyle(model.enhancement == item ? Color.black : Color.white)
                    }
                    .buttonStyle(.plain)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(GalleryCatalog.options(for: model.enhancement)) { option in
                        let selected = model.chosen[model.enhancement] == option.id
                        Button {
                            model.chosen[model.enhancement] = option.id
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.name).font(.system(size: 11, weight: .semibold))
                                Text("精细 \(option.detail) · 速度 \(option.speed)")
                                    .font(.system(size: 9))
                                    .foregroundStyle(selected ? Color.black.opacity(0.7) : Color.white.opacity(0.55))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 9)
                                    .fill(selected ? Color.yellow : Color.white.opacity(0.08))
                            )
                            .foregroundStyle(selected ? Color.black : Color.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 2)
            }
            .frame(height: 50)

            if let message = model.message {
                Text(message).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }

            Button {
                model.apply()
            } label: {
                Text(model.isProcessing ? "处理中…" : "开始处理")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Capsule().fill(model.isProcessing ? Color.gray : Color.yellow))
                    .foregroundStyle(.black)
            }
            .disabled(model.isProcessing || model.items.isEmpty)
        }
    }

    private var processingOverlay: some View {
        VStack(spacing: 12) {
            ProgressView(value: model.progress).progressViewStyle(.linear).tint(.yellow).frame(width: 200)
            Text("\(model.enhancement.rawValue) \(Int(model.progress * 100))%")
                .font(.caption.monospacedDigit())
        }
        .padding(20)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}
