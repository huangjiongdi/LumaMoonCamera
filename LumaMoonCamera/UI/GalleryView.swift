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
        case .night:
            working = try nightEnhance(cg, strength: strength(of: option), context: context)
            progress(0.9)
        case .glare:
            working = try suppressGlare(cg, strength: strength(of: option), context: context)
            progress(0.9)
        case .ghost:
            working = try suppressGhost(cg, strength: strength(of: option), context: context)
            progress(0.9)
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

    /// 新三档只有强度档位，没选就按标准档（4/10）。
    private static func strength(of option: GalleryOption?) -> Double {
        Double(option?.detail ?? 4) / 10.0
    }

    /// 夜景增强：先把暗部提亮、压噪，再给一点局部细节，最后轻收对比。
    /// 顺序很关键——先降噪再提亮，否则会把噪点一起拉亮；提亮之后才做细节，避免把颗粒当纹理放大。
    private static func nightEnhance(_ image: CGImage, strength s: Double, context: CIContext) throws -> CGImage {
        let source = CIImage(cgImage: image)
        let denoised = CIFilter(name: "CINoiseReduction", parameters: [
            kCIInputImageKey: source,
            "inputNoiseLevel": 0.02 + 0.045 * s,
            "inputSharpness": 0.38
        ])?.outputImage ?? source
        let lifted = CIFilter(name: "CIHighlightShadowAdjust", parameters: [
            kCIInputImageKey: denoised,
            "inputShadowAmount": 0.34 + 0.56 * s,
            "inputHighlightAmount": 0.92,
            "inputRadius": 3.0
        ])?.outputImage ?? denoised
        let exposed = CIFilter(name: "CIExposureAdjust", parameters: [
            kCIInputImageKey: lifted,
            kCIInputEVKey: 0.12 + 0.2 * s
        ])?.outputImage ?? lifted
        let detailed = CIFilter(name: "CIUnsharpMask", parameters: [
            kCIInputImageKey: exposed,
            kCIInputRadiusKey: 1.7,
            kCIInputIntensityKey: 0.14 + 0.1 * s
        ])?.outputImage ?? exposed
        let tuned = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: detailed,
            kCIInputContrastKey: 1.02 + 0.03 * s,
            kCIInputSaturationKey: 1.03
        ])?.outputImage ?? detailed
        guard let output = context.createCGImage(tuned, from: source.extent) else {
            throw ProcessingError.encodingFailed
        }
        return output
    }

    /// 消除眩光：先按亮度找出镜面高光区域，只在高光区域压亮度、去雾、收边，
    /// 高光以外的真实纹理原样保留（和"消除反光"同一套思路，但目标是成片里的光斑/蒙雾）。
    private static func suppressGlare(_ image: CGImage, strength s: Double, context: CIContext) throws -> CGImage {
        let source = CIImage(cgImage: image)
        let extent = source.extent
        let tamed = CIFilter(name: "CIHighlightShadowAdjust", parameters: [
            kCIInputImageKey: source,
            "inputHighlightAmount": 1.0 - 0.85 * s,
            "inputShadowAmount": 0.05 * s,
            "inputRadius": 4.0
        ])?.outputImage ?? source
        let dehazed = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: tamed,
            kCIInputContrastKey: 1.0 + 0.1 * s,
            kCIInputSaturationKey: 1.0 - 0.18 * s
        ])?.outputImage ?? tamed
        // 高光掩膜：亮度做阈值后取最大通道当灰度，越亮越白。
        let mask = source
            .applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: -0.42,
                kCIInputContrastKey: 2.6 + 2.0 * s
            ])
            .applyingFilter("CIMaximumComponent")
            .cropped(to: extent)
        let blended = dehazed.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: source,
            kCIInputMaskImageKey: mask
        ])
        guard let output = context.createCGImage(blended.cropped(to: extent), from: extent) else {
            throw ProcessingError.encodingFailed
        }
        return output
    }

    /// 消除鬼影：鬼影是镜片内部反射形成的低对比重复轮廓，特征是"暗部里一块略亮的同形影子"。
    /// 先做边缘保留的弱化把这种低对比重复结构压平，再抬一点黑位、收一点对比，
    /// 让残影融进背景；不做生成式补全，免得凭空造出不存在的纹理。
    private static func suppressGhost(_ image: CGImage, strength s: Double, context: CIContext) throws -> CGImage {
        let source = CIImage(cgImage: image)
        let extent = source.extent
        let smoothed = source
            .applyingFilter("CIMedianFilter")
            .applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": 0.02 + 0.04 * s,
                "inputSharpness": 0.3
            ])
        // 只在"暗部 + 低对比"区域混入平滑结果，亮部与强边缘保持原样。
        let shadowMask = source
            .applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: -0.16,
                kCIInputContrastKey: 1.9 + 1.4 * s
            ])
            .applyingFilter("CIMaximumComponent")
            .applyingFilter("CIColorInvert")
            .cropped(to: extent)
        let flattened = smoothed.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: source,
            kCIInputMaskImageKey: shadowMask
        ])
        let graded = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: flattened,
            kCIInputContrastKey: 1.0 + 0.05 * s,
            kCIInputSaturationKey: 1.0 - 0.1 * s
        ])?.outputImage ?? flattened
        guard let output = context.createCGImage(graded.cropped(to: extent), from: extent) else {
            throw ProcessingError.encodingFailed
        }
        return output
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
        .reflection: GalleryCatalog.reflection.first?.id ?? "",
        .night: GalleryCatalog.night.first?.id ?? "",
        .glare: GalleryCatalog.glare.first?.id ?? "",
        .ghost: GalleryCatalog.ghost.first?.id ?? ""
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
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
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
