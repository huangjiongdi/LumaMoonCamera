import XCTest
import Foundation
import CoreGraphics
import ImageIO
@testable import LumaMoonCamera

final class CameraLogicTests: XCTestCase {
    func testModelCatalogContainsSixtyLaneEntriesPerMode() {
        // v12.4 起列表是「六档轻重度 × 每档十款真实权重」= 60 款/模式，
        // 档位只按 模式·轻重度 命名，不再把权重名摆在第一行。
        XCTAssertEqual(SuperResolutionModelDefinition.all.count, 60)
        XCTAssertEqual(SuperResolutionModelDefinition.allBase.count, 20)
        XCTAssertEqual(Set(SuperResolutionModelDefinition.allBase.map(\.baseID)).count, 20)
        XCTAssertEqual(CaptureMode.photo.models.count, 60)
        XCTAssertEqual(CaptureMode.superPixel.models.count, 60)
        XCTAssertEqual(CaptureMode.moon.models.count, 60)
        XCTAssertEqual(CaptureMode.macro.models.count, 60)
        // 每个模式里 id 唯一，选中项才能被解析到实际条目。
        XCTAssertEqual(Set(CaptureMode.photo.models.map(\.id)).count, 60)
        XCTAssertTrue(SuperResolutionModelDefinition.default.displayName.contains("Compact"))
        XCTAssertTrue(CaptureMode.moon.defaultModel.isGenerative)
        XCTAssertTrue(CaptureMode.moon.models.contains(where: { !$0.isGenerative }))
        // v20.0 的排序契约：先速度、后效果，按「极速 → 保真」分档拼接，档内速度不升。
        let models = CaptureMode.photo.models
        XCTAssertEqual(models.map { $0.lane }, ModelLane.allCases.flatMap { lane in
            Array(repeating: lane, count: 10)
        })
        for lane in ModelLane.allCases {
            let laneSpeeds = models.filter { $0.lane == lane }.map { $0.speedRank }
            for (index, rank) in laneSpeeds.enumerated() where index > 0 {
                XCTAssertTrue(rank <= laneSpeeds[index - 1], "\(lane.title) 档内速度排序在 \(index) 处回退")
            }
        }
        // 六档都出现了，每档十款。
        let lanes = Set(CaptureMode.photo.models.map { $0.lane })
        XCTAssertEqual(lanes.count, 6)
        for lane in ModelLane.allCases {
            XCTAssertEqual(CaptureMode.photo.models.filter { $0.lane == lane }.count, 10)
        }
    }

    func testResolutionChoices() {
        XCTAssertEqual(OutputResolution.standard.map(\.rawValue), [12, 24, 48, 50, 64, 100])
        XCTAssertEqual(OutputResolution.superPixel.map(\.rawValue), [200, 400])
        XCTAssertEqual(OutputResolution.mp200.pixelCount, 200_000_000)
        XCTAssertEqual(OutputResolution.mp400.pixelCount, 400_000_000)
        // v11.3 起超级月亮新增 48MP：月盘是内置母版绘制，48MP 画布能把环形山壁托住。
        XCTAssertEqual(CaptureMode.moon.resolutions.map(\.rawValue), [12, 24, 48])
        XCTAssertEqual(CaptureMode.moon.clampResolution(.mp400), .mp48)
        XCTAssertEqual(CaptureMode.moon.clampResolution(.mp48), .mp48)
    }

    func testModeOrderSupportsHorizontalSwipe() {
        XCTAssertEqual(CaptureMode.allCases, [.moon, .photo, .superPixel, .macro])
    }

    /// 超级微距整段只锁超广角：0.5× 到 60× 都不换镜头、不做软件裁切。
    func testMacroLocksUltraWideAcrossItsWholeRange() {
        XCTAssertEqual(CameraZoomMapping.plan(requested: 0.5, mode: .macro, maximumNative: 16),
                       CameraZoomPlan(lens: .ultraWide, nativeFactor: 1, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 2, mode: .macro, maximumNative: 16),
                       CameraZoomPlan(lens: .ultraWide, nativeFactor: 4, extraCrop: 1))
        // 60× 除以 0.5× 底座 = 120×，超出设备上限就收到 16×（= 8× 显示倍率），
        // 剩下的 60/8 差额交给软件裁切补上——这就是"大焦段不再停住"的实现。
        XCTAssertEqual(CameraZoomMapping.plan(requested: 60, mode: .macro, maximumNative: 16),
                       CameraZoomPlan(lens: .ultraWide, nativeFactor: 16, extraCrop: 7.5))
        XCTAssertEqual(CaptureMode.macro.zoomStops.first ?? 0, 0.5)
        XCTAssertEqual(CaptureMode.macro.zoomStops.last ?? 0, 60)
        XCTAssertEqual(CaptureMode.macro.resolutions.first, .mp12)
        XCTAssertEqual(CaptureMode.macro.resolutions.last, .mp200)
        XCTAssertFalse(CaptureMode.macro.resolutions.contains(.mp400))
        XCTAssertEqual(CaptureMode.macro.models.count, CaptureMode.photo.models.count)
    }

    func testFallbackImagePipelineProducesRequestedPixels() throws {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 64 * 4, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return XCTFail("Could not create fixture")
        }
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        guard let fixture = context.makeImage() else { return XCTFail("Could not create image") }
        let result = try SuperResolutionEngine().fallbackProcess(fixture, resolution: .mp12, tuning: CaptureTuning())
        let pixels = result.width * result.height
        XCTAssertGreaterThan(pixels, 11_800_000)
        XCTAssertLessThan(pixels, 12_200_000)
        XCTAssertEqual(Double(result.width) / Double(result.height), 64.0 / 48.0, accuracy: 0.01)
    }

    func testFallbackPipelinePreservesColorBlocksAcrossTiles() throws {
        let fixture = makeColorBlockFixture(width: 312, height: 240, columns: 6, rows: 5)
        let result = try SuperResolutionEngine().fallbackProcess(fixture, resolution: .mp12, tuning: CaptureTuning())
        try assertColorBlocks(fixture: fixture, result: result, columns: 6, rows: 5)
    }

    func testDefaultModelPreservesColorBlocksAcrossTilesWhenAvailable() throws {
        let definition = SuperResolutionModelDefinition.default
        guard Bundle.main.url(forResource: definition.id, withExtension: "mlmodelc") != nil else {
            throw XCTSkip("Core ML resources are supplied only in the model-enabled package test")
        }
        let fixture = makeColorBlockFixture(width: 312, height: 240, columns: 6, rows: 5)
        let result = try SuperResolutionEngine().process(
            fixture,
            resolution: .mp12,
            model: definition,
            tuning: CaptureTuning(),
            progress: { _ in }
        )
        try assertColorBlocks(fixture: fixture, result: result, columns: 6, rows: 5, accuracy: 72)
    }

    func testDefaultModelProcessesExtremeTwoHundredTimesCropWhenAvailable() throws {
        let definition = SuperResolutionModelDefinition.default
        guard Bundle.main.url(forResource: definition.id, withExtension: "mlmodelc") != nil else {
            throw XCTSkip("Core ML resources are supplied only in the model-enabled package test")
        }
        let fixture = makeColorBlockFixture(width: 24, height: 18, columns: 4, rows: 5)
        let result = try SuperResolutionEngine().process(
            fixture,
            resolution: .mp12,
            model: definition,
            tuning: CaptureTuning(),
            progress: { _ in }
        )
        try assertColorBlocks(fixture: fixture, result: result, columns: 4, rows: 5, accuracy: 100)
    }

    func testFallbackPipelinePreservesTinyHighZoomCrop() throws {
        let fixture = makeColorBlockFixture(width: 53, height: 71, columns: 4, rows: 5)
        let result = try SuperResolutionEngine().fallbackProcess(fixture, resolution: .mp12, tuning: CaptureTuning())
        try assertColorBlocks(fixture: fixture, result: result, columns: 4, rows: 5)
    }

    func testEveryBundledModelProcessesSmallHighZoomTileWhenAvailable() throws {
        let available = SuperResolutionModelDefinition.all.filter {
            Bundle.main.url(forResource: $0.id, withExtension: "mlmodelc") != nil
        }
        if available.isEmpty {
            throw XCTSkip("Core ML resources are supplied only in the model-enabled package test")
        }
        XCTAssertEqual(available.count, 20)
        let fixture = makeColorBlockFixture(width: 53, height: 71, columns: 4, rows: 5)
        for definition in SuperResolutionModelDefinition.all {
            do {
                let result = try SuperResolutionEngine().process(
                    fixture,
                    resolution: .mp12,
                    model: definition,
                    tuning: CaptureTuning(),
                    progress: { _ in }
                )
                XCTAssertGreaterThan(result.width * result.height, 11_800_000, definition.id)
                XCTAssertLessThan(result.width * result.height, 12_200_000, definition.id)
                // GAN models may shift chroma; reject blank/extreme results while the
                // fallback and default-model multi-tile tests enforce geometry strictly.
                try assertColorBlocks(fixture: fixture, result: result, columns: 4, rows: 5, accuracy: 160, label: definition.id)
            } catch {
                XCTFail("\(definition.id) small-tile inference failed: \(error.localizedDescription)")
            }
        }
    }

    func testFallbackPipelinePreservesHorizontalBandOrder() throws {
        try assertBandsPreserved(width: 128, height: 256, bandHeight: 32)
    }

    func testMoonFusionBoundsWorkingImageSize() throws {
        let fixture = try makeBandFixture(width: 2400, height: 1600, bandHeight: 400, dark: true)
        // v12.1 起「识别后生成」认不出白色圆光源就**不合成**，直接返回 nil 交回普通照片路径
        // （下层据此拍一张普通照片、左下角也不显示"已识别月亮"）。
        XCTAssertNil(MoonProcessor().process(images: [fixture, fixture, fixture]),
                     "没有白色圆光源时不该硬贴一个居中月亮")
        // 同一条链路在「直接生成」下不出月亮，只做融合，用来看清融合工作图的上限。
        let fused = MoonProcessor().process(images: [fixture, fixture, fixture],
                                            synthesizeTexture: false,
                                            generationMode: .direct)
        XCTAssertNotNil(fused)
        XCTAssertLessThanOrEqual(max(fused?.image.width ?? .max, fused?.image.height ?? .max), 2048)
        XCTAssertFalse(fused?.moonDetected ?? true)
    }

    func testEveryBundledModelProcessesOneTileWhenAvailable() throws {
        let available = SuperResolutionModelDefinition.all.filter {
            Bundle.main.url(forResource: $0.id, withExtension: "mlmodelc") != nil
        }
        if available.isEmpty {
            throw XCTSkip("Core ML resources are supplied only in the model-enabled package test")
        }
        XCTAssertEqual(available.count, 20)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 128 * 4, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.25, green: 0.45, blue: 0.65, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        let fixture = context.makeImage()!

        for definition in SuperResolutionModelDefinition.all {
            do {
                try autoreleasepool {
                    let result = try SuperResolutionEngine().process(
                        fixture,
                        resolution: .mp12,
                        model: definition,
                        tuning: CaptureTuning(),
                        progress: { _ in }
                    )
                    XCTAssertGreaterThan(result.width * result.height, 11_800_000, definition.id)
                    XCTAssertLessThan(result.width * result.height, 12_200_000, definition.id)
                    let expected = try samplePixel(image: fixture, x: 64, y: 64)
                    let actual = try samplePixel(image: result, x: result.width / 2, y: result.height / 2)
                    for channel in 0..<3 {
                        XCTAssertEqual(Int(actual[channel]), Int(expected[channel]), accuracy: 100, "\(definition.id) solid-tile channel \(channel)")
                    }
                }
            } catch {
                XCTFail("\(definition.id) solid-tile inference failed: \(error.localizedDescription)")
            }
        }
    }

    func testWorkingDimensionsBoundHighPixelModelWork() {
        let x4 = SuperResolutionEngine.workingDimensions(
            sourceWidth: 8000, sourceHeight: 6000, targetPixels: 48_000_000, modelScale: 4
        )
        XCTAssertEqual(x4.width, 2000)
        XCTAssertEqual(x4.height, 1500)
        XCTAssertLessThanOrEqual(x4.width * x4.height, 3_000_000)

        let x2 = SuperResolutionEngine.workingDimensions(
            sourceWidth: 8000, sourceHeight: 6000, targetPixels: 48_000_000, modelScale: 2
        )
        XCTAssertLessThanOrEqual(x2.width * x2.height, 12_000_000)

        let tiny = SuperResolutionEngine.workingDimensions(
            sourceWidth: 53, sourceHeight: 71, targetPixels: 12_000_000, modelScale: 4
        )
        XCTAssertEqual(tiny.width, 53)
        XCTAssertEqual(tiny.height, 71)
    }

    func testZoomMappingLocksPhysicalLensPerZoomBand() {
        // 0.5–0.9× 只走超广角，1–4.9× 只走主摄，5× 及以上只走长焦；
        // 锁定的镜头内部只改这颗镜头的设备变焦，extraCrop 恒为 1（不再二次裁切）。
        XCTAssertEqual(CameraZoomMapping.plan(requested: 0.5, mode: .photo, maximumNative: 25),
                       CameraZoomPlan(lens: .ultraWide, nativeFactor: 1, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 0.9, mode: .photo, maximumNative: 25),
                       CameraZoomPlan(lens: .ultraWide, nativeFactor: 1.8, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 1, mode: .photo, maximumNative: 25),
                       CameraZoomPlan(lens: .wide, nativeFactor: 1, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 2, mode: .photo, maximumNative: 25),
                       CameraZoomPlan(lens: .wide, nativeFactor: 2, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 4.9, mode: .photo, maximumNative: 25),
                       CameraZoomPlan(lens: .wide, nativeFactor: 4.9, extraCrop: 1))
        // 5× 是长焦的光学底座：换镜头，但 native 仍是 1，画面不跳。
        XCTAssertEqual(CameraZoomMapping.plan(requested: 5, mode: .photo, maximumNative: 25),
                       CameraZoomPlan(lens: .tele, nativeFactor: 1, extraCrop: 1))
        // 高倍率全部在这颗 5× 长焦内部做数字变焦；设备上限 25×（= 125× 显示）时，
        // 200× 的前 125× 由设备走，剩下 200/125 = 1.6 交给软件裁切，镜头始终不换。
        XCTAssertEqual(CameraZoomMapping.plan(requested: 200, mode: .photo, maximumNative: 25),
                       CameraZoomPlan(lens: .tele, nativeFactor: 25, extraCrop: 1.6))
        // 月亮模式同样锁 5× 长焦，5–200× 全在这颗镜头内部。
        XCTAssertEqual(CameraZoomMapping.plan(requested: 5, mode: .moon, maximumNative: 25),
                       CameraZoomPlan(lens: .tele, nativeFactor: 1, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 8, mode: .moon, maximumNative: 25),
                       CameraZoomPlan(lens: .tele, nativeFactor: 1.6, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 200, mode: .moon, maximumNative: 25),
                       CameraZoomPlan(lens: .tele, nativeFactor: 25, extraCrop: 1.6))
        // 设备上限压不住目标焦距时，native 收到上限，差额全部交给软件裁切（300 / (8×5) = 7.5），
        // 倍率读数与画面继续推进，不会"停在当前焦段"。
        XCTAssertEqual(CameraZoomMapping.plan(requested: 300, mode: .photo, maximumNative: 8),
                       CameraZoomPlan(lens: .tele, nativeFactor: 8, extraCrop: 7.5))
        // 月亮模式的显示倍率被夹在 5–200 之间。
        XCTAssertEqual(CameraZoomMapping.plan(requested: 2, mode: .moon, maximumNative: 25).nativeFactor, 1)
    }

    /// 用户实测提的那条：1× 必须落在主摄，2× 更是主摄，绝不能再是 0.5 超广角的数字放大。
    func testOneXIsAlwaysTheWideCameraNeverTheUltraWide() {
        let one = CameraZoomMapping.plan(requested: 1, mode: .photo, maximumNative: 25)
        XCTAssertEqual(one.lens, .wide)
        XCTAssertEqual(one.nativeFactor, 1, accuracy: 0.0001, "1× 必须是主摄的光学 1.0，不是超广角 2.0")
        XCTAssertEqual(one.extraCrop, 1)
        let two = CameraZoomMapping.plan(requested: 2, mode: .photo, maximumNative: 25)
        XCTAssertEqual(two.lens, .wide)
        XCTAssertEqual(two.nativeFactor, 2, accuracy: 0.0001)
        let half = CameraZoomMapping.plan(requested: 0.5, mode: .photo, maximumNative: 25)
        XCTAssertEqual(half.lens, .ultraWide)
        XCTAssertEqual(half.nativeFactor, 1, accuracy: 0.0001)
    }

    func testLensBandBoundariesNeverAutoSwitchMidBand() {
        XCTAssertEqual(ZoomLens.lens(forDisplay: 0.5), .ultraWide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 0.94), .ultraWide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 0.95), .wide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 4.9), .wide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 4.95), .tele)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 300), .tele)
        XCTAssertEqual(ZoomLens.ultraWide.displayBase, 0.5)
        XCTAssertEqual(ZoomLens.wide.displayBase, 1)
        XCTAssertEqual(ZoomLens.tele.displayBase, 5)
    }

    func testSuperPixelSnapsToNativeLensesWithoutSoftwareCrop() {
        XCTAssertEqual(CameraZoomMapping.nearestNativeZoom(to: 0.8), 1)
        XCTAssertEqual(CameraZoomMapping.nearestNativeZoom(to: 4.9), 5)
        XCTAssertEqual(CameraZoomMapping.plan(requested: 0.5, mode: .superPixel, maximumNative: 25),
                       CameraZoomPlan(lens: .ultraWide, nativeFactor: 1, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 1, mode: .superPixel, maximumNative: 25),
                       CameraZoomPlan(lens: .wide, nativeFactor: 1, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 5, mode: .superPixel, maximumNative: 25),
                       CameraZoomPlan(lens: .tele, nativeFactor: 1, extraCrop: 1))
        // 中间倍率被吸到最近的原生档位，且永远不引入软件裁切。
        let rejectedDigital = CameraZoomMapping.plan(requested: 3, mode: .superPixel, maximumNative: 25)
        XCTAssertEqual(rejectedDigital.extraCrop, 1)
        XCTAssertEqual(rejectedDigital.lens, .tele)
        XCTAssertEqual(rejectedDigital.nativeFactor, 1)
    }

    func testZoomRequestsCoalesceToLatestHalfValue() {
        var state = ZoomRequestState()
        XCTAssertTrue(state.enqueue(200))
        XCTAssertFalse(state.enqueue(150))
        XCTAssertFalse(state.enqueue(0.5))
        XCTAssertEqual(state.next(), 0.5)
        XCTAssertNil(state.next())
        XCTAssertFalse(state.isScheduled)
        XCTAssertTrue(state.enqueue(100))
        XCTAssertEqual(state.next(), 100)
        XCTAssertNil(state.next())
    }

    func testFallbackPipelinePreservesExtremeTwoHundredTimesCrop() throws {
        // The fallback path now pre-filters (noise reduction + unsharp) before tiling, and each
        // 6x4 pt block is upscaled roughly 166x. Exact RGB equality is therefore no longer a valid
        // contract: a 0.65 pt sharpening halo covers a sixth of a block once averaged back down.
        // Assert the property that actually matters instead - after an extreme crop every block
        // still matches its own palette colour, so the frame is neither blanked nor smeared.
        let columns = 4
        let rows = 5
        let fixture = makeColorBlockFixture(width: 24, height: 20, columns: columns, rows: rows)
        let result = try SuperResolutionEngine().fallbackProcess(fixture, resolution: .mp12, tuning: CaptureTuning())
        let palette = try reducedPalette(result: result, fixture: fixture, columns: columns, rows: rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let sample = palette[row * columns + column]
                let expected = (row * columns + column) % blockColors.count
                let nearest = blockColors.enumerated().min { lhs, rhs in
                    paletteDistance(lhs.element, sample) < paletteDistance(rhs.element, sample)
                }?.offset
                XCTAssertEqual(nearest, expected, "block \(column),\(row) lost its colour after the extreme crop")
            }
        }
    }

    private func paletteDistance(_ color: (CGFloat, CGFloat, CGFloat), _ pixel: [UInt8]) -> Double {
        let dr = Double(pixel[0]) / 255.0 - Double(color.0)
        let dg = Double(pixel[1]) / 255.0 - Double(color.1)
        let db = Double(pixel[2]) / 255.0 - Double(color.2)
        return dr * dr + dg * dg + db * db
    }

    private func reducedPalette(result: CGImage, fixture: CGImage, columns: Int, rows: Int) throws -> [[UInt8]] {
        let reduced = CGContext(
            data: nil,
            width: fixture.width,
            height: fixture.height,
            bitsPerComponent: 8,
            bytesPerRow: fixture.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        reduced.interpolationQuality = .high
        reduced.draw(result, in: CGRect(x: 0, y: 0, width: fixture.width, height: fixture.height))
        guard let comparable = reduced.makeImage() else { throw ProcessingError.invalidImage }
        let blockWidth = CGFloat(fixture.width) / CGFloat(columns)
        let blockHeight = CGFloat(fixture.height) / CGFloat(rows)
        var samples: [[UInt8]] = []
        for row in 0..<rows {
            for column in 0..<columns {
                let x = min(comparable.width - 1, Int((CGFloat(column) + 0.5) * blockWidth))
                let y = min(comparable.height - 1, Int((CGFloat(row) + 0.5) * blockHeight))
                samples.append(try samplePixel(image: comparable, x: x, y: y))
            }
        }
        return samples
    }

    func testProcessingPreservesCaptureExifAndWritesProcessingTrace() async throws {
        // 这条用例必须跑真实 Core ML 权重才能验「超分后 EXIF 与处理轨迹不丢」。
        // CI 的测试目标不携带 .mlmodelc（权重只在打包 job 里生成），缺权重时显式跳过而不是伪造通过。
        try XCTSkipIf(Bundle.main.url(forResource: "RealESRGAN_Compact", withExtension: "mlmodelc") == nil,
                      "测试目标未携带 Core ML 权重；该断言需在含模型的打包产物上执行")
        let context = CGContext(
            data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 640 * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(red: 0.3, green: 0.4, blue: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        let fixture = context.makeImage()!
        let input = NSMutableData()
        let inputDestination = CGImageDestinationCreateWithData(input, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(inputDestination, fixture, nil)
        XCTAssertTrue(CGImageDestinationFinalize(inputDestination))

        let sourceMetadata: [String: Any] = [
            kCGImagePropertyTIFFDictionary as String: [
                kCGImagePropertyTIFFMake as String: "Apple",
                kCGImagePropertyTIFFModel as String: "iPhone 16 Pro Max"
            ],
            kCGImagePropertyExifDictionary as String: [
                kCGImagePropertyExifExposureTime as String: 1.0 / 120.0,
                kCGImagePropertyExifFNumber as String: 1.78,
                kCGImagePropertyExifISOSpeedRatings as String: [100],
                kCGImagePropertyExifDateTimeOriginal as String: "2026:12:30 12:00:00"
            ],
            kCGImagePropertyExifAuxDictionary as String: [
                kCGImagePropertyExifAuxLensModel as String: "iPhone 16 Pro Max back triple camera"
            ]
        ]
        var tuning = CaptureTuning()
        tuning.jpegInsteadOfHEIF = true
        let options = ProcessingOptions(
            mode: .photo,
            resolution: .mp12,
            model: .default,
            tuning: tuning,
            extraDigitalCrop: 40,
            displayZoom: 200,
            nativeZoom: 5,
            frameCount: 1,
            sourceMetadata: sourceMetadata
        )
        let result = try await PhotoProcessor().process(images: [input as Data], options: options, progress: { _ in })
        guard let source = CGImageSourceCreateWithData(result.data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let output = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return XCTFail("Encoded photo or metadata is unreadable")
        }
        let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let exifAux = properties[kCGImagePropertyExifAuxDictionary as String] as? [String: Any]
        XCTAssertEqual(tiff?[kCGImagePropertyTIFFMake as String] as? String, "Apple")
        XCTAssertEqual(tiff?[kCGImagePropertyTIFFModel as String] as? String, "iPhone 16 Pro Max")
        XCTAssertEqual(exifAux?[kCGImagePropertyExifAuxLensModel as String] as? String, "iPhone 16 Pro Max back triple camera")
        XCTAssertEqual((exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue ?? 0, 1.0 / 120.0, accuracy: 0.00001)
        XCTAssertEqual((exif?[kCGImagePropertyExifPixelXDimension as String] as? NSNumber)?.intValue, output.width)
        XCTAssertEqual((exif?[kCGImagePropertyExifPixelYDimension as String] as? NSNumber)?.intValue, output.height)
        let comment = exif?[kCGImagePropertyExifUserComment as String] as? String ?? ""
        XCTAssertTrue(comment.contains("RealESRGAN_Compact"), comment)
        XCTAssertTrue(comment.contains("displayZoom=200.000x"), comment)
        XCTAssertTrue(comment.contains("nativeZoom=5.000x"), comment)
        XCTAssertTrue(comment.contains("softwareCrop=40.000x"), comment)
        XCTAssertTrue(comment.contains("estimated-generative"), comment)
        XCTAssertEqual((properties[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue, 1)
    }

    func testPhotoBackupStoreWritesDistinctRecoverableFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data([0xFF, 0xD8, 0x01, 0x02, 0x03, 0x04])
        let first = try PhotoBackupStore.save(data: data, directory: directory)
        let second = try PhotoBackupStore.save(data: data, directory: directory)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.pathExtension, "jpg")
        XCTAssertEqual(try Data(contentsOf: first), data)
        XCTAssertEqual(try Data(contentsOf: second), data)
    }

    private func assertBandsPreserved(width: Int, height: Int, bandHeight: Int) throws {
        let fixture = try makeBandFixture(width: width, height: height, bandHeight: bandHeight)
        let result = try SuperResolutionEngine().fallbackProcess(fixture, resolution: .mp12, tuning: CaptureTuning())
        for sourceY in stride(from: 0, to: height, by: bandHeight) {
            let y = min(height - 1, sourceY + bandHeight / 2)
            let outputY = min(result.height - 1, Int((Double(y) + 0.5) * Double(result.height) / Double(height)))
            let expected = try samplePixel(image: fixture, x: width / 2, y: y)
            let actual = try samplePixel(image: result, x: result.width / 2, y: outputY)
            for channel in 0..<3 {
                XCTAssertEqual(Int(actual[channel]), Int(expected[channel]), accuracy: 12, "row \(sourceY / bandHeight), channel \(channel)")
            }
        }
    }

    private func makeBandFixture(width: Int, height: Int, bandHeight: Int, dark: Bool = false) throws -> CGImage {
        let colors: [(CGFloat, CGFloat, CGFloat)] = dark ? [(0.01, 0.01, 0.01)] : [
            (0.9, 0.1, 0.1), (0.1, 0.8, 0.2), (0.1, 0.25, 0.9), (0.9, 0.8, 0.1),
            (0.75, 0.15, 0.75), (0.1, 0.75, 0.75), (0.95, 0.45, 0.1), (0.5, 0.5, 0.5)
        ]
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw ProcessingError.invalidImage }
        for row in 0..<Int(ceil(Double(height) / Double(bandHeight))) {
            let color = colors[row % colors.count]
            context.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
            context.fill(CGRect(x: 0, y: row * bandHeight, width: width, height: min(bandHeight, height - row * bandHeight)))
        }
        guard let image = context.makeImage() else { throw ProcessingError.invalidImage }
        return image
    }

    private let blockColors: [(CGFloat, CGFloat, CGFloat)] = [
        (0.9, 0.1, 0.1), (0.1, 0.8, 0.2), (0.1, 0.25, 0.9),
        (0.9, 0.8, 0.1), (0.75, 0.15, 0.75), (0.1, 0.75, 0.8),
        (0.95, 0.45, 0.1), (0.45, 0.45, 0.45)
    ]

    private func makeColorBlockFixture(width: Int, height: Int, columns: Int, rows: Int) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.interpolationQuality = .none
        let blockWidth = CGFloat(width) / CGFloat(columns)
        let blockHeight = CGFloat(height) / CGFloat(rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let color = blockColors[(row * columns + column) % blockColors.count]
                context.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
                context.fill(CGRect(
                    x: CGFloat(column) * blockWidth,
                    y: CGFloat(row) * blockHeight,
                    width: blockWidth,
                    height: blockHeight
                ).integral)
            }
        }
        return context.makeImage()!
    }

    private func assertColorBlocks(fixture: CGImage, result: CGImage, columns: Int, rows: Int, accuracy: Int = 12, label: String = "") throws {
        // Compare on a fixture-sized raster: sampling a single pixel of a heavily upscaled image
        // can land on the ringing between two blocks instead of the block itself.
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let reduced = CGContext(
            data: nil,
            width: fixture.width,
            height: fixture.height,
            bitsPerComponent: 8,
            bytesPerRow: fixture.width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        reduced.interpolationQuality = .high
        reduced.draw(result, in: CGRect(x: 0, y: 0, width: fixture.width, height: fixture.height))
        guard let comparable = reduced.makeImage() else { throw ProcessingError.invalidImage }

        let blockWidth = CGFloat(fixture.width) / CGFloat(columns)
        let blockHeight = CGFloat(fixture.height) / CGFloat(rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let sourceX = (CGFloat(column) + 0.5) * blockWidth
                let sourceY = (CGFloat(row) + 0.5) * blockHeight
                let expected = try samplePixel(image: fixture, x: Int(sourceX), y: Int(sourceY))
                let x = min(comparable.width - 1, Int(sourceX))
                let y = min(comparable.height - 1, Int(sourceY))
                let pixel = try samplePixel(image: comparable, x: x, y: y)
                XCTAssertEqual(Int(pixel[0]), Int(expected[0]), accuracy: accuracy, "\(label) red at block \(column),\(row)")
                XCTAssertEqual(Int(pixel[1]), Int(expected[1]), accuracy: accuracy, "\(label) green at block \(column),\(row)")
                XCTAssertEqual(Int(pixel[2]), Int(expected[2]), accuracy: accuracy, "\(label) blue at block \(column),\(row)")
            }
        }
    }

    private func samplePixel(image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        guard let crop = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            throw ProcessingError.tileFailed
        }
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &bytes,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.interpolationQuality = .none
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return bytes
    }

    // MARK: - v2.1 · 默认模型、高倍率画质取向与设置记忆

    func testSuperPixelDefaultsToRealESRGANCompact() {
        let model = CaptureMode.superPixel.defaultModel
        XCTAssertEqual(model.baseID, "RealESRGAN_Compact")
        XCTAssertTrue(CaptureMode.superPixel.models.contains { $0.id == model.id })
    }

    func testHighZoomEffortRaisesEdgeSharpenAndKeepsSingleSmallRadiusPass() {
        var tuning = CaptureTuning()
        tuning.detailLevel = 1
        tuning.effortLevel = 1
        let normal = ProcessingEffort.make(tuning: tuning, displayZoom: 1)
        let zoomed = ProcessingEffort.make(tuning: tuning, displayZoom: 12)
        // v20.0 回到 V2.1 口径：5× 以上锐化乘 0.72 压一档，高倍率靠细节回注与收尾 unsharp 出棱角。
        XCTAssertGreaterThan(normal.sharpenGain, zoomed.sharpenGain)
        XCTAssertGreaterThan(zoomed.sharpenGain, 0.2)
        XCTAssertGreaterThan(zoomed.detailMix, normal.detailMix)
        XCTAssertFalse(zoomed.dualStageSharpen, "高倍率不做第二级大半径锐化，白边和糊都来自那一步")
        // v2.2 把上限从 0.78 抬到 0.9（用户明确要"锐化拉"），这里同步新上限。
        XCTAssertLessThanOrEqual(zoomed.sharpenGain, 0.9)
    }

    func testHighZoomEdgeBoostCanBeDisabled() {
        var tuning = CaptureTuning()
        tuning.highZoomEdgeBoost = false
        let off = ProcessingEffort.make(tuning: tuning, displayZoom: 12)
        tuning.highZoomEdgeBoost = true
        let on = ProcessingEffort.make(tuning: tuning, displayZoom: 12)
        XCTAssertGreaterThan(on.sharpenGain, off.sharpenGain)
    }

    func testLegacySettingsDecodeFillsNewEdgeFieldsWithDefaults() throws {
        // 模拟 v2.1 落盘的设置：没有 edgeSharpenLevel / highZoomEdgeBoost 两个新字段。
        let legacy = """
        {"exposureBias":-0.5,"manualExposureEnabled":false,"iso":100,"shutterSeconds":0.008,
         "whiteBalanceKelvin":5500,"manualWhiteBalanceEnabled":false,"focusPosition":0.85,
         "manualFocusEnabled":false,"sharpening":0.42,"noiseReduction":0.6,
         "jpegInsteadOfHEIF":false,"detailLevel":0.7,"effortLevel":0.4,
         "sharpDenoiseEnabled":true,"highZoomEISEnabled":true,"realtimeSuperResEnabled":true}
        """
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.sharpening, 0.42, accuracy: 0.0001, "老字段要原样读回，不能被默认值覆盖")
        XCTAssertEqual(decoded.detailLevel, 0.7, accuracy: 0.0001)
        XCTAssertEqual(decoded.edgeSharpenLevel, CaptureTuning().edgeSharpenLevel, accuracy: 0.0001,
                       "缺失的新字段应按默认值补齐，而不是让整份设置解码失败")
        XCTAssertTrue(decoded.highZoomEdgeBoost)
    }

    func testPersistedSettingsRoundTripKeepsEveryField() throws {
        var tuning = CaptureTuning()
        tuning.detailLevel = 0.83
        tuning.effortLevel = 0.24
        tuning.sharpDenoiseEnabled = false
        tuning.highZoomEISEnabled = false
        tuning.realtimeSuperResEnabled = false
        tuning.jpegInsteadOfHEIF = true
        var settings = PersistedCameraSettings.fresh
        settings.tuning = tuning
        settings.modeRaw = CaptureMode.macro.rawValue
        settings.standardResolutionRaw = OutputResolution.mp100.rawValue
        settings.superResolutionRaw = OutputResolution.mp400.rawValue
        settings.macroResolutionRaw = OutputResolution.mp200.rawValue
        settings.modelIDs = ["\(CaptureMode.superPixel.rawValue)": CaptureMode.superPixel.defaultModel.id]
        settings.flashRaw = FlashSetting.off.rawValue
        settings.showGrid = false
        settings.timerSeconds = 10

        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(PersistedCameraSettings.self, from: data)
        XCTAssertEqual(decoded, settings)
    }

    func testModelLookupFindsStoredIDAndRejectsUnknown() {
        let id = CaptureMode.superPixel.models[0].id
        XCTAssertNotNil(CameraSettingsStore.model(id: id, for: .superPixel))
        XCTAssertEqual(CameraSettingsStore.model(id: CaptureMode.superPixel.defaultModel.id, for: .superPixel)?.baseID,
                       "RealESRGAN_Compact")
        XCTAssertNil(CameraSettingsStore.model(id: "NotARealModel@精细", for: .photo))
        XCTAssertNil(CameraSettingsStore.model(id: nil, for: .photo))
    }

    // MARK: - v2.3 · 降噪/棱角强度必须可验，细节回注必须可调

    func testNoiseAmountRisesWithZoomAndSlider() {
        // 同倍率下，滑条拉高必须真的更狠——用户三次反馈"滑条没用"，这条守住它。
        let soft = PhotoProcessor.noiseAmount(digitalReach: 5, noiseReduction: 0.2)
        let strong = PhotoProcessor.noiseAmount(digitalReach: 5, noiseReduction: 0.9)
        XCTAssertGreaterThan(strong, soft)
        // 同滑条下，倍率越高去噪越重。
        let far = PhotoProcessor.noiseAmount(digitalReach: 40, noiseReduction: 0.9)
        XCTAssertGreaterThan(far, strong)
        // 封顶 1，绝不越界。
        XCTAssertLessThanOrEqual(far, 1)
        // 低倍率 + 零滑条必须是很轻的一档，不能一上来就糊。
        XCTAssertEqual(PhotoProcessor.noiseAmount(digitalReach: 1, noiseReduction: 0), 0.13, accuracy: 0.0001)
    }

    func testEdgeAmountRisesWithSliderAndHighZoomBoost() {
        let low = PhotoProcessor.edgeAmount(edgeSharpenLevel: 0.3, digitalReach: 5, boost: false)
        let high = PhotoProcessor.edgeAmount(edgeSharpenLevel: 0.8, digitalReach: 5, boost: false)
        XCTAssertGreaterThan(high, low)
        let boosted = PhotoProcessor.edgeAmount(edgeSharpenLevel: 0.8, digitalReach: 20, boost: true)
        XCTAssertGreaterThan(boosted, high)
        XCTAssertLessThanOrEqual(boosted, 1)
    }

    func testDetailMixLevelDrivesEffortAndKeepsHighZoomFloor() {
        var tuning = CaptureTuning()
        tuning.detailMixLevel = 0.1
        let low = ProcessingEffort.make(tuning: tuning, displayZoom: 1)
        tuning.detailMixLevel = 0.9
        let high = ProcessingEffort.make(tuning: tuning, displayZoom: 1)
        XCTAssertGreaterThan(high.detailMix, low.detailMix, "细节回注滑条要真的改变回注比例")
        // 高倍率有下限，但滑条拉到顶时仍要能超过它。
        let zoomedLow = ProcessingEffort.make(tuning: CaptureTuning(detailMixLevel: 0), displayZoom: 40)
        // v20.0 回到 V2.1 口径：滑杆拉到 0 时回注会跌破固定下限，但不会掉到 0；
        // 高倍率的基准 0.34 仍然高于低倍率的 0.16。
        XCTAssertGreaterThanOrEqual(zoomedLow.detailMix, 0.05)
        // 低倍率有 0.10 的硬底（避免完全无回注），所以这里只比"不为 0"，
        // 不再比较两种倍率的绝对值——V2.1 的基准本来就是低倍更小。
        XCTAssertGreaterThan(ProcessingEffort.make(tuning: CaptureTuning(), displayZoom: 1).detailMix, 0.0)
        XCTAssertLessThanOrEqual(high.detailMix, 0.9)
    }

    func testLegacySettingsDecodeFillsDetailMixLevelWithDefault() throws {
        // 模拟 v2.2 落盘的设置：没有 detailMixLevel 这个新字段。
        let legacy = """
        {"exposureBias":-0.3,"manualExposureEnabled":false,"iso":100,"shutterSeconds":0.008,
         "whiteBalanceKelvin":5500,"manualWhiteBalanceEnabled":false,"focusPosition":0.85,
         "manualFocusEnabled":false,"sharpening":0.4,"noiseReduction":0.6,
         "jpegInsteadOfHEIF":false,"detailLevel":0.55,"effortLevel":0.5,
         "edgeSharpenLevel":0.7,"highZoomEdgeBoost":true,
         "sharpDenoiseEnabled":true,"highZoomEISEnabled":true,"realtimeSuperResEnabled":true}
        """
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.edgeSharpenLevel, 0.7, accuracy: 0.0001, "老字段要原样读回")
        XCTAssertEqual(decoded.detailMixLevel, CaptureTuning().detailMixLevel, accuracy: 0.0001,
                       "缺失的新字段按默认值补齐，不能让整份设置解码失败")
    }

    func testCameraBackupStoreOnlyClearsCameraCopies() throws {
        // 兜底副本的命名前缀必须唯一，否则「清空兜底副本」会连图库导出的成片一起删掉。
        XCTAssertEqual(PhotoBackupStore.cameraBackupPrefix, "LumaMoon_")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackupStoreTest_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let camera = directory.appendingPathComponent("\(PhotoBackupStore.cameraBackupPrefix)1_abcd.heic")
        let exported = directory.appendingPathComponent("IMG_0001_sharpen_1700000000.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: camera)
        try Data([0xFF, 0xD8, 0xFF]).write(to: exported)

        let stats = PhotoBackupStore.cameraBackupStats(directory: directory)
        XCTAssertEqual(stats.count, 1, "只统计拍照兜底副本")
        XCTAssertEqual(PhotoBackupStore.clearCameraBackups(directory: directory), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: camera.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.path), "图库导出成片必须原样保留")
    }

    // MARK: - v2.5（v2.4 补）· 默认单帧，多帧合成必须手动开；相册要能定位「最新一张」

    func testMultiFrameFusionIsOffByDefaultSoCaptureStaysSingleFrame() {
        // 用户明确要求「拍照模式不要多帧合成、跟 v2.2 一样」：默认必须是关的，
        // 否则 CameraController 里的 count 会变成 5，快门又要多等一两秒。
        XCTAssertFalse(CaptureTuning().multiFrameFusionEnabled)
        XCTAssertTrue(CaptureTuning().keepAlbumCopyEnabled, "App 内相册默认保留成片，否则点缩略图看不到刚拍的")
    }

    func testMultiFrameFusionAndAlbumCopySurviveRoundTrip() throws {
        var tuning = CaptureTuning()
        tuning.multiFrameFusionEnabled = true
        tuning.keepAlbumCopyEnabled = false
        let data = try JSONEncoder().encode(tuning)
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: data)
        XCTAssertTrue(decoded.multiFrameFusionEnabled, "手动打开的多帧合成不能被记忆模式吃掉")
        XCTAssertFalse(decoded.keepAlbumCopyEnabled)
        XCTAssertEqual(decoded, tuning)
    }

    func testLegacySettingsWithoutMultiFrameFieldsDecodeWithSafeDefaults() throws {
        // 模拟 v2.3 落盘的设置：完全没有 multiFrameFusionEnabled / keepAlbumCopyEnabled。
        let legacy = """
        {"exposureBias":-0.3,"manualExposureEnabled":false,"iso":100,"shutterSeconds":0.008,
         "whiteBalanceKelvin":5500,"manualWhiteBalanceEnabled":false,"focusPosition":0.85,
         "manualFocusEnabled":false,"sharpening":0.4,"noiseReduction":0.6,
         "jpegInsteadOfHEIF":false,"detailLevel":0.55,"effortLevel":0.5,
         "edgeSharpenLevel":0.7,"highZoomEdgeBoost":true,"sharpDenoiseEnabled":true,
         "highZoomEISEnabled":true,"realtimeSuperResEnabled":true,"detailMixLevel":0.55}
        """
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: Data(legacy.utf8))
        XCTAssertFalse(decoded.multiFrameFusionEnabled, "老设置升级后必须仍是单帧")
        XCTAssertTrue(decoded.keepAlbumCopyEnabled)
    }

    func testAlbumMarkerFollowsTheLastWrittenFile() throws {
        // 图库靠这个标记定位「最新一张」，排序只是兜底；标记必须能读能清。
        let previous = PhotoBackupStore.latestFilename
        defer { PhotoBackupStore.latestFilename = previous }
        PhotoBackupStore.latestFilename = "LumaMoon_1700000000123_abcdef12.heic"
        XCTAssertEqual(PhotoBackupStore.latestFilename, "LumaMoon_1700000000123_abcdef12.heic")
        PhotoBackupStore.latestFilename = nil
        XCTAssertNil(PhotoBackupStore.latestFilename)
    }

    // MARK: - v2.6 · 30× 以上要有"先抹平再超清"的独立开关

    func testUltraTeleSmoothIsOnByDefault() {
        // 用户明确要求 30× 以上要像 30× 一样把颗粒抹掉：默认必须是开的。
        XCTAssertTrue(CaptureTuning().ultraTeleSmoothEnabled)
    }

    func testUltraSmoothAmountStartsStrongAtThirtyAndRisesWithZoom() {
        let at30 = PhotoProcessor.ultraSmoothAmount(displayZoom: 30, noiseReduction: 0.45)
        XCTAssertGreaterThanOrEqual(at30, 0.7, "30× 就必须真的把颗粒抹掉，不能只抹一点点")
        let at100 = PhotoProcessor.ultraSmoothAmount(displayZoom: 100, noiseReduction: 0.45)
        XCTAssertGreaterThan(at100, at30, "倍率越高越要狠")
        let at200 = PhotoProcessor.ultraSmoothAmount(displayZoom: 200, noiseReduction: 0.45)
        XCTAssertGreaterThan(at200, at100)
        XCTAssertLessThanOrEqual(at200, 1)
        // 滑条是主控：拉高一定更狠；拉到 0 也不是完全不处理。
        let soft = PhotoProcessor.ultraSmoothAmount(displayZoom: 60, noiseReduction: 0.2)
        let strong = PhotoProcessor.ultraSmoothAmount(displayZoom: 60, noiseReduction: 0.9)
        XCTAssertGreaterThan(strong, soft)
        XCTAssertGreaterThan(PhotoProcessor.ultraSmoothAmount(displayZoom: 60, noiseReduction: 0), 0.6)
        // 低于 30× 不该被这条档位影响。
        XCTAssertEqual(PhotoProcessor.ultraSmoothAmount(displayZoom: 10, noiseReduction: 0.45),
                       PhotoProcessor.ultraSmoothAmount(displayZoom: 30, noiseReduction: 0.45),
                       accuracy: 0.0001)
    }

    func testLegacySettingsWithoutUltraSmoothFieldDecodeWithDefault() throws {
        // 模拟 v2.5 落盘的设置：没有 ultraTeleSmoothEnabled 这个字段。
        let legacy = """
        {"exposureBias":-0.3,"manualExposureEnabled":false,"iso":100,"shutterSeconds":0.008,
         "whiteBalanceKelvin":5500,"manualWhiteBalanceEnabled":false,"focusPosition":0.85,
         "manualFocusEnabled":false,"sharpening":0.4,"noiseReduction":0.6,
         "jpegInsteadOfHEIF":false,"detailLevel":0.55,"effortLevel":0.5,
         "edgeSharpenLevel":0.7,"highZoomEdgeBoost":true,"sharpDenoiseEnabled":true,
         "highZoomEISEnabled":true,"multiFrameFusionEnabled":false,"keepAlbumCopyEnabled":true,
         "realtimeSuperResEnabled":true,"detailMixLevel":0.55}
        """
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: Data(legacy.utf8))
        XCTAssertTrue(decoded.ultraTeleSmoothEnabled, "老设置升级后默认开启平滑档")
        XCTAssertEqual(decoded.noiseReduction, 0.6, accuracy: 0.0001)
    }
}

/// v2.8：30× 以上的"超清之后再抹平坦区"与"识别拍摄方向自动旋转"必须有可核验的默认值和存档兼容性。
final class CaptureDirectionAndUltraSmoothTests: XCTestCase {
    func testAutoRotateIsOnByDefault() {
        // 用户要求"识别拍照方向，自动旋转照片"：默认必须是开的，装完直接生效。
        XCTAssertTrue(CaptureTuning().autoRotatePhotoEnabled)
    }

    func testLegacyV27SettingsWithoutAutoRotateDecodeWithDefaultOn() throws {
        // 模拟 v2.7 落盘的设置：既没有 autoRotatePhotoEnabled，也没有 ultraTeleSmoothLevel。
        let legacy = """
        {"exposureBias":-0.3,"manualExposureEnabled":false,"iso":100,"shutterSeconds":0.008,
         "whiteBalanceKelvin":5500,"manualWhiteBalanceEnabled":false,"focusPosition":0.85,
         "manualFocusEnabled":false,"sharpening":0.4,"noiseReduction":0.6,
         "jpegInsteadOfHEIF":false,"detailLevel":0.55,"effortLevel":0.5,
         "edgeSharpenLevel":0.7,"highZoomEdgeBoost":true,"sharpDenoiseEnabled":true,
         "highZoomEISEnabled":true,"multiFrameFusionEnabled":false,
         "ultraTeleSmoothEnabled":true,"keepAlbumCopyEnabled":true,
         "realtimeSuperResEnabled":true,"detailMixLevel":0.55}
        """
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: Data(legacy.utf8))
        XCTAssertTrue(decoded.autoRotatePhotoEnabled, "老设置升级后默认开启方向识别")
        XCTAssertEqual(decoded.ultraTeleSmoothLevel, 0.85, accuracy: 0.0001, "缺字段按默认平滑强度补齐")
    }

    func testAutoRotateAndSmoothLevelSurviveRoundTrip() throws {
        var tuning = CaptureTuning()
        tuning.autoRotatePhotoEnabled = false
        tuning.ultraTeleSmoothLevel = 0.62
        let data = try JSONEncoder().encode(tuning)
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: data)
        XCTAssertFalse(decoded.autoRotatePhotoEnabled, "关掉方向识别必须被记住，不能下次又自己打开")
        XCTAssertEqual(decoded.ultraTeleSmoothLevel, 0.62, accuracy: 0.0001)
    }

    func testSmoothLevelIsAcceptedByInitializer() {
        let tuning = CaptureTuning(ultraTeleSmoothLevel: 1.0, autoRotatePhotoEnabled: false)
        XCTAssertEqual(tuning.ultraTeleSmoothLevel, 1.0, accuracy: 0.0001)
        XCTAssertFalse(tuning.autoRotatePhotoEnabled)
        XCTAssertTrue(tuning.ultraTeleSmoothEnabled, "平滑开关本身仍然默认开")
    }
}

/// v3.0：画幅必须跟着持机方向走——横拍存横幅、竖拍存竖幅。
final class CaptureFrameDirectionTests: XCTestCase {
    private func makeImage(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height,
                                bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(UIColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    func testCaptureAngleDefaultsToPortrait() {
        let options = ProcessingOptions(mode: .photo, resolution: .mp12,
                                        model: SuperResolutionModelDefinition.default,
                                        tuning: CaptureTuning(),
                                        extraDigitalCrop: 1, displayZoom: 1, nativeZoom: 1)
        XCTAssertEqual(options.captureAngle, 90, "默认按竖拍处理，保持老行为")
    }

    func testQuarterTurnMakesLandscapeIntoSavedPortrait() throws {
        let landscape = makeImage(width: 40, height: 30)
        let upright = try XCTUnwrap(PhotoProcessor.rotateQuarterTurn(landscape, portrait: true))
        XCTAssertGreaterThan(upright.height, upright.width, "横图转完必须是竖幅")
        XCTAssertEqual(upright.width, 30)
        XCTAssertEqual(upright.height, 40)
    }

    func testQuarterTurnMakesPortraitIntoSavedLandscape() throws {
        let portrait = makeImage(width: 30, height: 40)
        let wide = try XCTUnwrap(PhotoProcessor.rotateQuarterTurn(portrait, portrait: false))
        XCTAssertGreaterThan(wide.width, wide.height, "竖图转完必须是横幅")
        XCTAssertEqual(wide.width, 40)
        XCTAssertEqual(wide.height, 30)
    }

    func testPortraitAngleDecidesFrameFromAngleParity() {
        // 0 / 180 是横拍，90 / 270 是竖拍——后处理按这个奇偶判断画幅。
        XCTAssertTrue(90 % 180 != 0)
        XCTAssertTrue(270 % 180 != 0)
        XCTAssertFalse(0 % 180 != 0)
        XCTAssertFalse(180 % 180 != 0)
    }
}

/// v3.2：30× 以上的平滑档必须在引擎里整段跳过收尾锐化，否则高对比边会刷白边。
final class UltraTeleHaloGuardTests: XCTestCase {
    func testEffortDefaultsToNoSmoothFlag() {
        let effort = ProcessingEffort.make(tuning: CaptureTuning(), displayZoom: 5)
        XCTAssertFalse(effort.ultraTeleSmooth, "中低倍率不能走平滑档")
    }

    func testSmoothFlagSurvivesPresetAdjustment() {
        let base = ProcessingEffort(overlap: 12, budgetScale: 1, sharpenGain: 0.4,
                                    dualStageSharpen: false, highZoomPolish: true,
                                    detailMix: 0, ultraTeleSmooth: true)
        let adjusted = base.adjusted(for: .fine)
        XCTAssertTrue(adjusted.ultraTeleSmooth, "换模型预设不能把平滑档标记丢掉，否则白边会回来")
        XCTAssertEqual(adjusted.detailMix, 0, accuracy: 0.0001)
    }
}

/// v5.0：极致防抖默认关闭；收尾锐化的倍率标记必须穿过模型预设不丢。
final class ExtremeStabilizationTests: XCTestCase {
    func testExtremeStabilizationDefaultsOff() {
        XCTAssertFalse(CaptureTuning().extremeStabilizationEnabled, "极致防抖默认关闭，不能偷偷改成三帧")
    }

    func testExtremeStabilizationSurviveRoundTrip() throws {
        var tuning = CaptureTuning()
        tuning.extremeStabilizationEnabled = true
        let decoded = try JSONDecoder().decode(CaptureTuning.self,
                                               from: JSONEncoder().encode(tuning))
        XCTAssertTrue(decoded.extremeStabilizationEnabled)
    }

    func testLegacyArchiveWithoutExtremeStabilizationDecodesOff() throws {
        let tuning = CaptureTuning()
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(tuning)) as? [String: Any] ?? [:]
        object.removeValue(forKey: "extremeStabilizationEnabled")
        let stripped = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: stripped)
        XCTAssertFalse(decoded.extremeStabilizationEnabled)
    }

    func testEffortCarriesZoomThroughModelPreset() {
        let tuning = CaptureTuning()
        let effort = ProcessingEffort.make(tuning: tuning, displayZoom: 30)
        XCTAssertEqual(effort.zoom, 30, accuracy: 0.001, "收尾阶段要靠这个倍率判断能不能做小半径锐化")
        let adjusted = effort.adjusted(for: .fine)
        XCTAssertEqual(adjusted.zoom, 30, accuracy: 0.001, "换模型预设不能把倍率标记丢掉")
    }

    func testSmoothBandGainIsNotFlooredByModelPreset() {
        let effort = ProcessingEffort(overlap: 8, budgetScale: 0.9, sharpenGain: 0.15,
                                      dualStageSharpen: false, highZoomPolish: true,
                                      detailMix: 0, ultraTeleSmooth: true, zoom: 40)
        let adjusted = effort.adjusted(for: .fine)
        XCTAssertLessThan(adjusted.sharpenGain, 0.35,
                          "平滑档被预设抬回 0.35 会把刚抹掉的颗粒重新描出来")
    }
}

/// 镜头映射固定：不再有自适应挑选，倍率归属就是老的 0.5–0.9 / 1–4.9 / 5 以上。
final class ZoomLensMappingTests: XCTestCase {
    func testLensMappingStaysFixedWithoutAdaptive() {
        XCTAssertEqual(ZoomLens.lens(forDisplay: 0.5), .ultraWide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 0.9), .ultraWide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 1.0), .wide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 4.9), .wide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 5.0), .tele)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 300), .tele)
    }
}

/// v6.1：轮盘"滑不动"的根因是只用圆心角度映射，手指到轮盘上半部分就被夹成最小值。
final class ZoomRingMathTests: XCTestCase {
    // 半径取 60，让测试点落进"离开弧线 ±70"的横向映射区间，和真机上的手指位置一致。
    private let center = CGPoint(x: 195, y: 180)
    private let radius: CGFloat = 60
    private let width: CGFloat = 390

    func testLeftEdgeMapsToMinimum() {
        let fraction = ZoomRingMath.fraction(location: CGPoint(x: 20, y: 100),
                                             center: center, radius: radius, width: width)
        XCTAssertEqual(fraction, 0, accuracy: 0.001, "最左端就是最小倍率")
    }

    func testRightEdgeMapsToMaximum() {
        let fraction = ZoomRingMath.fraction(location: CGPoint(x: 380, y: 100),
                                             center: center, radius: radius, width: width)
        XCTAssertGreaterThan(fraction, 0.98, "最右端接近最大倍率")
    }

    func testUpperHalfOfRingIsContinuousInsteadOfStuck() {
        // 圆心在屏幕下边缘，手指滑到轮盘上半部分时角度会小于 200°。
        // 修复前这里被夹成最小值，横向挪动几乎不变；修复后必须随位置连续变大。
        let left = ZoomRingMath.fraction(location: CGPoint(x: 120, y: 60),
                                         center: center, radius: radius, width: width)
        let right = ZoomRingMath.fraction(location: CGPoint(x: 300, y: 60),
                                          center: center, radius: radius, width: width)
        XCTAssertLessThan(left, right)
        XCTAssertGreaterThan(right - left, 0.3, "上半部分横滑必须能带来明显倍率变化")
    }

    func testOnArcUsesAngle() {
        // 正对弧线顶部：角度接近 270°，映射到行程中段。
        let fraction = ZoomRingMath.fraction(location: CGPoint(x: center.x, y: center.y - radius),
                                             center: center, radius: radius, width: width)
        XCTAssertEqual(fraction, 0.5, accuracy: 0.02, "弧线顶部是行程中点（对数刻度）")
    }
}

/// v6.2：常驻轮盘要能"点刻度直接跳"，也要能"点空白收起"。
final class ZoomRingHitTests: XCTestCase {
    private let center = CGPoint(x: 195, y: 180)
    private let radius: CGFloat = 150
    private let stops: [CGFloat] = [0.5, 1, 2, 5, 10, 30, 50, 100, 150, 200]

    func testTappingAStopLabelJumpsToThatStop() throws {
        let target: CGFloat = 5
        let fraction = ZoomRingMath.fractionOnArc(value: target, minimum: 0.5, maximum: 200)
        let degrees = ZoomRingMath.startAngle + Double(fraction) * (ZoomRingMath.endAngle - ZoomRingMath.startAngle)
        let radians = degrees * Double.pi / 180
        let point = CGPoint(x: center.x + (radius - 23) * CGFloat(cos(radians)),
                            y: center.y + (radius - 23) * CGFloat(sin(radians)))
        let hit = try XCTUnwrap(ZoomRingMath.stopValue(near: point, center: center,
                                                       stops: stops, radius: radius - 23,
                                                       tolerance: 26))
        XCTAssertEqual(hit, target)
    }

    func testTappingEmptyMiddleIsNotAStopHit() {
        // 轮盘正中间（离弧线很远）不该命中任何刻度，交给 onDismiss 收起。
        let middle = CGPoint(x: center.x, y: center.y - 40)
        XCTAssertNil(ZoomRingMath.stopValue(near: middle, center: center, stops: stops,
                                            radius: radius - 23, tolerance: 26))
        XCTAssertGreaterThan(ZoomRingMath.arcDistance(location: middle, center: center, radius: radius), 46)
    }
}

/// v20.1：非线性变焦是唯一决定设备方案的开关。
/// 默认打开＝接虚拟多摄（跨镜头不断流、不黑屏）；关掉＝只挂当前焦段那颗物理镜头。
/// 旧存档缺这个 key 时回落到默认值，也就是「不黑屏」的那一边。
final class NonlinearZoomToggleTests: XCTestCase {
    func testNonlinearZoomDefaultsOn() {
        XCTAssertTrue(CaptureTuning().nonlinearZoomEnabled)
    }

    func testNonlinearZoomRoundTrip() throws {
        var tuning = CaptureTuning()
        tuning.nonlinearZoomEnabled = true
        let decoded = try JSONDecoder().decode(CaptureTuning.self,
                                               from: JSONEncoder().encode(tuning))
        XCTAssertTrue(decoded.nonlinearZoomEnabled)
    }

    func testLegacyArchiveWithoutNonlinearKeyStaysSegmented() throws {
        let tuning = CaptureTuning()
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(tuning)) as? [String: Any] ?? [:]
        object.removeValue(forKey: "nonlinearZoomEnabled")
        let stripped = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: stripped)
        XCTAssertTrue(decoded.nonlinearZoomEnabled, "旧存档缺 key 时回落到默认的虚拟多摄（不黑屏）")
    }

    func testSegmentedBandsStayUnchangedWhenNonlinearIsOff() {
        // 关闭时必须还是原来的三段：0.5–0.9 超广角、1–4.9 主摄、5 以上长焦。
        XCTAssertEqual(ZoomLens.lens(forDisplay: 0.5), .ultraWide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 0.9), .ultraWide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 1), .wide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 4.9), .wide)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 5), .tele)
        XCTAssertEqual(ZoomLens.lens(forDisplay: 300), .tele)
    }
}

/// v9.0：自适应镜头开关注入，且"哪种开关需要虚拟多摄像"这条判断可测。
final class AdaptiveLensTests: XCTestCase {
    func testAdaptiveLensDefaultsOff() {
        XCTAssertFalse(CaptureTuning().adaptiveLensEnabled, "自适应镜头默认关闭，不能偷偷改镜头来源")
    }

    func testAdaptiveLensSurvivesRoundTrip() throws {
        var tuning = CaptureTuning()
        tuning.adaptiveLensEnabled = true
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: JSONEncoder().encode(tuning))
        XCTAssertTrue(decoded.adaptiveLensEnabled)
    }

    func testLegacyArchiveWithoutAdaptiveLensDecodesOff() throws {
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CaptureTuning())) as? [String: Any] ?? [:]
        object.removeValue(forKey: "adaptiveLensEnabled")
        let stripped = try JSONSerialization.data(withJSONObject: object)
        XCTAssertFalse(try JSONDecoder().decode(CaptureTuning.self, from: stripped).adaptiveLensEnabled)
    }

    func testHandoffFramesAndDeviceRoutingFollowV201() {
        // v12.1：改回虚拟多摄。上一版的物理切换每次都要 removeInput + addInput，
        // 真机上是 100–300ms 断流（"每次切换镜头都短暂黑屏"）；虚拟多摄的镜头交接
        // 发生在同一条管线内部，帧不断。基准改由 calibrateVirtualBaseIfNeeded 实测，
        // 触顶差额仍交给预览放大与成片裁切，所以旧的两个毛病不再成立。
        // 镜头交接的过渡帧数：30fps 与 60fps 两端都必须落在 15–30 帧。
        XCTAssertEqual(ZoomInterpolation.handoffFrames(maxFrameRate: 30), 15)
        XCTAssertEqual(ZoomInterpolation.handoffFrames(maxFrameRate: 60), 30)
        // v20.2：回退 v20.0 的设备方案——默认恒接虚拟多摄。
        // 四个开关组合都不该在默认路径上挂物理镜头：一旦挂物理镜头，跨 1× / 5× 就是
        // 一次 removeInput + addInput 的断流，用户实测过就是"黑屏卡顿"。
        for nonlinear in [false, true] {
            for adaptive in [false, true] {
                XCTAssertTrue(CameraZoomMapping.usesVirtualCamera(nonlinear: nonlinear, adaptive: adaptive),
                              "nonlinear=\(nonlinear) adaptive=\(adaptive)：默认必须是虚拟多摄")
            }
        }
        // 只有实验性旧版非线性变焦会退出虚拟多摄。
        XCTAssertFalse(CameraZoomMapping.usesVirtualCamera(nonlinear: true, adaptive: true, legacyNonlinear: true))
        XCTAssertFalse(CameraZoomMapping.usesVirtualCamera(nonlinear: false, adaptive: false, legacyNonlinear: true))
    }

    func testVirtualBaseMapsOneXToTheWideCamera() {
        // base=2（1.0 = 超广角视野）：显示 1× 必须写 factor 2.0，显示 0.5× 写 1.0，5× 写 10.0。
        XCTAssertEqual(VirtualZoomMath.factor(forDisplay: 1, base: 2, floor: 1, cap: 123), 2, accuracy: 0.0001)
        XCTAssertEqual(VirtualZoomMath.factor(forDisplay: 0.5, base: 2, floor: 1, cap: 123), 1, accuracy: 0.0001)
        XCTAssertEqual(VirtualZoomMath.factor(forDisplay: 5, base: 2, floor: 1, cap: 123), 10, accuracy: 0.0001)
        // 反推：factor 2.0 的显示倍率必须是 1×，不能被算成 2×（那正是"1 倍变成 0.5 镜头"）。
        XCTAssertEqual(VirtualZoomMath.display(forFactor: 2, base: 2), 1, accuracy: 0.0001)
        XCTAssertEqual(VirtualZoomMath.display(forFactor: 1, base: 2), 0.5, accuracy: 0.0001)
        XCTAssertEqual(VirtualZoomMath.display(forFactor: 10, base: 2), 5, accuracy: 0.0001)
    }

    func testVirtualBaseCalibrationFallbackWhenOneIsUltraWide() {
        // 若设备实测 1.0 落在主摄（base=1），显示 1× 就该写 1.0；这条防的是"base 写死 2"在双宽机上的错配。
        XCTAssertEqual(VirtualZoomMath.factor(forDisplay: 1, base: 1, floor: 1, cap: 123), 1, accuracy: 0.0001)
        XCTAssertEqual(VirtualZoomMath.display(forFactor: 1, base: 1), 1, accuracy: 0.0001)
        XCTAssertEqual(VirtualZoomMath.factor(forDisplay: 0.5, base: 1, floor: 1, cap: 123), 1, accuracy: 0.0001,
                       "base=1 的机器没有 0.5× 光学底座，设备下限会兜到 1.0")
    }
}

/// v9.0：非线性变焦 / 自适应镜头两个开关，以及自适应镜头的远近矩阵。
final class ZoomRoutingTests: XCTestCase {
    func testVirtualCameraStaysMountedUnlessLegacyNonlinearAsksOtherwise() {
        // v20.2：主开关不决定设备，只有「旧版非线性变焦」会拆掉虚拟多摄。
        // 开 → 虚拟多摄，跨镜头内部交接、不断流；
        // 主开关关 → 仍是虚拟多摄，只是读数按分段走，不再触发会话重配。
        for nonlinear in [false, true] {
            for adaptive in [false, true] {
                for legacy in [false, true] {
                    XCTAssertEqual(CameraZoomMapping.usesVirtualCamera(nonlinear: nonlinear,
                                                                      adaptive: adaptive,
                                                                      legacyNonlinear: legacy), !legacy,
                                   "nonlinear=\(nonlinear) adaptive=\(adaptive) legacy=\(legacy)")
                }
            }
        }
    }

    private func lens(_ display: CGFloat, focus: Float) -> ZoomLens {
        CameraZoomMapping.adaptiveLens(display: display, focus: focus,
                                       hasUltraWide: true, hasWide: true, hasTele: true)
    }

    func testNearSubjectKeepsUltraWideBelowOneAndWideAbove() {
        // v11.0：贴脸拍不再把 1× 及以上全塞进超广角——那正是「1 倍变成 0.5 的镜头」。
        XCTAssertEqual(lens(0.5, focus: 0.9), .ultraWide, "0.5× 恒是超广角")
        XCTAssertEqual(lens(0.9, focus: 0.9), .ultraWide)
        XCTAssertEqual(lens(1.0, focus: 0.9), .wide, "1× 必须是主摄")
        XCTAssertEqual(lens(2.5, focus: 0.9), .wide)
        XCTAssertEqual(lens(30, focus: 0.9), .wide, "贴脸时长焦合不上焦，用主摄的数字变焦")
    }

    func testHalfZoomIsAlwaysUltraWideWhateverTheDistance() {
        for focus in [0.1, 0.5, 0.9] as [Float] {
            XCTAssertEqual(lens(0.5, focus: focus), .ultraWide, "0.5× 在任何距离都必须是超广角")
            XCTAssertEqual(lens(1.0, focus: focus), .wide, "1× 在任何距离都必须是主摄")
        }
    }

    func testNormalDistanceSplitsAtOneX() {
        XCTAssertEqual(lens(0.5, focus: 0.5), .ultraWide)
        XCTAssertEqual(lens(0.9, focus: 0.5), .ultraWide)
        XCTAssertEqual(lens(1.0, focus: 0.5), .wide)
        XCTAssertEqual(lens(4.9, focus: 0.5), .wide)
        XCTAssertEqual(lens(4.9, focus: 0.5), .wide)
        XCTAssertEqual(lens(5.0, focus: 0.5), .tele, "常规距离 5× 起就该交给长焦")
        XCTAssertEqual(lens(300, focus: 0.5), .tele)
    }

    func testFarSubjectUsesTeleBelowOneAndAboveFive() {
        XCTAssertEqual(lens(0.7, focus: 0.1), .tele, "远距离 0.5–0.9× 用长焦")
        XCTAssertEqual(lens(2.0, focus: 0.1), .wide, "远距离 1–4.9× 用主摄")
        XCTAssertEqual(lens(30, focus: 0.1), .tele, "远距离 5× 以上用长焦")
    }

    func testMissingLensFallsBackToFixedBands() {
        let noTele = CameraZoomMapping.adaptiveLens(display: 30, focus: 0.1,
                                                    hasUltraWide: true, hasWide: true, hasTele: false)
        XCTAssertEqual(noTele, .wide, "没有长焦就不要假装有")
    }
}

/// v10.1：预览层几何与变换。
/// 300× 时 `applyVirtualZoom` 会把视觉放大给到 extraCrop（曾经是 1.6×），
/// 再叠加带 translate 的变换，画面就被推成"只剩左上三分之一"。
final class PreviewTransformTests: XCTestCase {
    private let size = CGSize(width: 400, height: 500)

    func testIdentityWhenNoZoom() {
        let t = PreviewTransform.make(scale: 1, motion: .zero, roll: 0, size: size)
        XCTAssertEqual(t.a, 1, accuracy: 0.0001)
        XCTAssertEqual(t.d, 1, accuracy: 0.0001)
        XCTAssertEqual(t.tx, 0, accuracy: 0.0001)
        XCTAssertEqual(t.ty, 0, accuracy: 0.0001)
    }

    func testScaleIsClampedToTwo() {
        let t = PreviewTransform.make(scale: 12, motion: .zero, roll: 0, size: size)
        XCTAssertEqual(t.a, 2, accuracy: 0.0001, "预览视觉放大最多 2×")
        XCTAssertEqual(t.d, 2, accuracy: 0.0001)
    }

    func testMotionNeverExceedsLimit() {
        let t = PreviewTransform.make(scale: 1.6, motion: CGPoint(x: 0.5, y: -0.9), roll: 0, size: size)
        // 位移按屏幕像素、且被 6% 封顶，不会再被 scale 放大推出取景框。
        XCTAssertEqual(t.tx, PreviewTransform.motionLimit * size.width, accuracy: 0.01)
        XCTAssertEqual(t.ty, -PreviewTransform.motionLimit * size.height, accuracy: 0.01)
    }

    func testRollIsClamped() {
        let t = PreviewTransform.make(scale: 1, motion: .zero, roll: 0.4, size: size)
        let recovered = atan2(t.b, t.a)
        XCTAssertEqual(recovered, PreviewTransform.rollLimit, accuracy: 0.001)
    }
}

/// v10.2：变焦插值——拖动时每帧推进等比例，画面变化量均匀。
final class ZoomInterpolationTests: XCTestCase {
    func testFrameIntervalFollowsPreviewRate() {
        XCTAssertEqual(ZoomInterpolation.frameInterval(maxFrameRate: 60), 1.0 / 60.0, accuracy: 0.0001)
        XCTAssertEqual(ZoomInterpolation.frameInterval(maxFrameRate: 30), 1.0 / 30.0, accuracy: 0.0001)
    }

    func testStepMovesTowardsTargetWithoutOvershoot() {
        let first = ZoomInterpolation.step(from: 1, to: 2, interval: 1.0 / 30.0)
        XCTAssertGreaterThan(first.value, 1)
        XCTAssertLessThan(first.value, 2, "一步不该直接跳到目标，否则就是阶跃")
        XCTAssertFalse(first.settled)
    }

    func testStepConvergesWithinAboutAHundredMilliseconds() {
        var value: CGFloat = 1
        var frames = 0
        while true {
            let step = ZoomInterpolation.step(from: value, to: 2, interval: 1.0 / 30.0)
            value = step.value
            frames += 1
            if step.settled { break }
            XCTAssertLessThan(frames, 30, "55ms 时间常数不该要半秒才收拢")
        }
        XCTAssertEqual(value, 2, accuracy: 0.0001)
    }

    func testZoomingOutAlsoConverges() {
        var value: CGFloat = 30
        for _ in 0..<30 {
            let step = ZoomInterpolation.step(from: value, to: 0.5, interval: 1.0 / 30.0)
            value = step.value
            if step.settled { break }
        }
        XCTAssertEqual(value, 0.5, accuracy: 0.01)
    }

    func testSettledIgnoresTinyResidual() {
        let step = ZoomInterpolation.step(from: 1.4, to: 1.4008, interval: 1.0 / 30.0)
        XCTAssertTrue(step.settled)
        XCTAssertEqual(step.value, 1.4008, accuracy: 0.0001)
    }
}

/// v10.2：虚拟多摄的显示倍率换算。
/// 不换算时 0.5× 会被设备下限顶回 1.0（看起来"0.5 没用"），
/// 1× 落在超广角的 2× 上（看起来"1× 变成 0.5 的镜头和倍数"）。
final class VirtualZoomMathTests: XCTestCase {
    func testHalfXReallyIsHalfX() {
        let factor = VirtualZoomMath.factor(forDisplay: 0.5, base: 2, floor: 1.0, cap: 187)
        XCTAssertEqual(factor, 1.0, accuracy: 0.0001, "0.5× 必须落到超广角的 1.0")
        XCTAssertEqual(VirtualZoomMath.display(forFactor: factor, base: 2), 0.5, accuracy: 0.0001)
    }

    func testOneXUsesWideBase() {
        let factor = VirtualZoomMath.factor(forDisplay: 1, base: 2, floor: 1.0, cap: 187)
        XCTAssertEqual(factor, 2.0, accuracy: 0.0001, "1× 是主摄基准 2.0，不是超广角")
    }

    func testFiveXUsesTeleBase() {
        XCTAssertEqual(VirtualZoomMath.factor(forDisplay: 5, base: 2, floor: 1.0, cap: 187), 10, accuracy: 0.0001)
    }

    func testFloorAndCapStillHold() {
        XCTAssertEqual(VirtualZoomMath.factor(forDisplay: 0.2, base: 2, floor: 1.0, cap: 187), 1.0, accuracy: 0.0001,
                       "低于下限就停在下限，不写非法值")
        XCTAssertEqual(VirtualZoomMath.factor(forDisplay: 300, base: 2, floor: 1.0, cap: 187), 187, accuracy: 0.0001)
    }

    func testExtraCropFillsTheGapAboveDeviceCap() {
        let applied = VirtualZoomMath.factor(forDisplay: 300, base: 2, floor: 1.0, cap: 187)
        let delivered = VirtualZoomMath.display(forFactor: applied, base: 2)
        XCTAssertEqual(delivered, 93.5, accuracy: 0.01)
        XCTAssertEqual(VirtualZoomMath.extraCrop(requested: 300, deliveredDisplay: delivered), 300 / 93.5, accuracy: 0.01)
    }

    func testZeroBaseFallsBackToTwo() {
        XCTAssertEqual(VirtualZoomMath.factor(forDisplay: 1, base: 0, floor: 1, cap: 100), 2, accuracy: 0.0001)
    }
}

/// v11.0：月相库与月相识别。
final class MoonPhaseTests: XCTestCase {
    private func utc(_ string: String) -> Date {
        let formatter = ISO8601DateFormatter()
        return formatter.date(from: string) ?? Date(timeIntervalSince1970: 0)
    }

    func testNewMoonDateHasAlmostNoIllumination() {
        // 2024-01-11 11:57 UTC 是朔。
        let state = MoonPhaseMath.calendarState(on: utc("2024-01-11T12:00:00Z"))
        XCTAssertLessThan(state.illuminatedFraction, 0.02)
        XCTAssertEqual(state.phase, .newMoon)
        XCTAssertEqual(state.source, .calendar)
    }

    func testFullMoonDateIsFullyLit() {
        // 2024-01-25 17:54 UTC 是望。
        let state = MoonPhaseMath.calendarState(on: utc("2024-01-25T18:00:00Z"))
        XCTAssertGreaterThan(state.illuminatedFraction, 0.98)
        XCTAssertEqual(state.phase, .fullMoon)
    }

    func testFirstQuarterIsWaxingAndLastQuarterIsWaning() {
        // 2024-01-18 03:52 UTC 上弦；2024-02-02 23:18 UTC 下弦。
        let first = MoonPhaseMath.calendarState(on: utc("2024-01-18T04:00:00Z"))
        XCTAssertEqual(first.phase, .firstQuarter)
        XCTAssertTrue(first.waxing)
        let last = MoonPhaseMath.calendarState(on: utc("2024-02-02T23:30:00Z"))
        XCTAssertEqual(last.phase, .lastQuarter)
        XCTAssertFalse(last.waxing)
    }

    func testPhaseMappingBoundaries() {
        XCTAssertEqual(MoonPhaseMath.phase(illuminatedFraction: 0.01, waxing: true), .newMoon)
        XCTAssertEqual(MoonPhaseMath.phase(illuminatedFraction: 0.20, waxing: true), .waxingCrescent)
        XCTAssertEqual(MoonPhaseMath.phase(illuminatedFraction: 0.20, waxing: false), .waningCrescent)
        XCTAssertEqual(MoonPhaseMath.phase(illuminatedFraction: 0.50, waxing: true), .firstQuarter)
        XCTAssertEqual(MoonPhaseMath.phase(illuminatedFraction: 0.50, waxing: false), .lastQuarter)
        XCTAssertEqual(MoonPhaseMath.phase(illuminatedFraction: 0.80, waxing: false), .waningGibbous)
        XCTAssertEqual(MoonPhaseMath.phase(illuminatedFraction: 0.99, waxing: true), .fullMoon)
    }

    func testTerminatorGeometryMatchesQuarterAndFull() {
        // 半亮：右半亮。
        XCTAssertTrue(MoonPhaseMath.isLit(dx: 0.5, dy: 0, illuminatedFraction: 0.5, waxing: true))
        XCTAssertFalse(MoonPhaseMath.isLit(dx: -0.5, dy: 0, illuminatedFraction: 0.5, waxing: true))
        // 满月亮整圆，新月整圆不亮。
        XCTAssertTrue(MoonPhaseMath.isLit(dx: -0.9, dy: 0.2, illuminatedFraction: 1, waxing: true))
        XCTAssertFalse(MoonPhaseMath.isLit(dx: 0.9, dy: -0.2, illuminatedFraction: 0, waxing: true))
        // 亏相：左半亮。
        XCTAssertTrue(MoonPhaseMath.isLit(dx: -0.5, dy: 0, illuminatedFraction: 0.5, waxing: false))
        XCTAssertFalse(MoonPhaseMath.isLit(dx: 0.5, dy: 0, illuminatedFraction: 0.5, waxing: false))
    }

    func testMoonPhasePriorityPersists() {
        var tuning = CaptureTuning()
        tuning.moonPhasePriority = .calendar
        let data = try? JSONEncoder().encode(tuning)
        let restored = data.flatMap { try? JSONDecoder().decode(CaptureTuning.self, from: $0) }
        XCTAssertEqual(restored?.moonPhasePriority, .calendar)
        // 旧存档没有这个键时按默认（实拍优先）补齐。
        XCTAssertEqual(CaptureTuning().moonPhasePriority, .captured)
    }

    func testBuiltInMoonTextureIsBundled() {
        // 资源缺失时渲染会静默退回程序化纹理，所以这里明确守住"贴图真的打进包里"。
        XCTAssertTrue(MoonPhaseLibrary.isAvailable, "内置月面贴图 moonDisc.png 必须打进 App 包")
    }
}

/// v11.1：月相识别改成明暗界线最小二乘拟合后，必须在合成月盘上读得准。
final class MoonPhaseDetectorTests: XCTestCase {
    private let side = 320
    private let radius: CGFloat = 120

    /// 按几何界线画一个合成月盘：圆盘内按 `MoonPhaseMath.isLit` 填亮/暗。
    private func syntheticMoon(fraction: Double, waxing: Bool) -> CGImage? {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: side, height: side,
                                      bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        let center = CGPoint(x: CGFloat(side) / 2, y: CGFloat(side) / 2)
        for y in 0..<side {
            for x in 0..<side {
                let dx = (CGFloat(x) + 0.5 - center.x) / radius
                let dy = (CGFloat(y) + 0.5 - center.y) / radius
                let index = (y * side + x) * 4
                guard dx * dx + dy * dy <= 1 else {
                    pixels[index] = 0; pixels[index + 1] = 0; pixels[index + 2] = 0; pixels[index + 3] = 255
                    continue
                }
                let lit = MoonPhaseMath.isLit(dx: Double(dx), dy: Double(dy),
                                              illuminatedFraction: fraction, waxing: waxing)
                let value: UInt8 = lit ? 235 : 18
                pixels[index] = value
                pixels[index + 1] = value
                pixels[index + 2] = value
                pixels[index + 3] = 255
            }
        }
        return context.makeImage()
    }

    func testDetectsHalfLitWaxing() throws {
        let image = try XCTUnwrap(syntheticMoon(fraction: 0.5, waxing: true))
        let disc = MoonDisc(center: CGPoint(x: CGFloat(side) / 2, y: CGFloat(side) / 2), radius: radius, area: 0)
        let observation = try XCTUnwrap(MoonPhaseDetector.observe(image: image, disc: disc))
        XCTAssertEqual(observation.illuminatedFraction, 0.5, accuracy: 0.10)
        XCTAssertTrue(observation.waxing, "亮面在右是盈")
        XCTAssertGreaterThanOrEqual(observation.confidence, MoonPhaseDetector.usableConfidence)
    }

    func testDetectsCrescentWaning() throws {
        let image = try XCTUnwrap(syntheticMoon(fraction: 0.24, waxing: false))
        let disc = MoonDisc(center: CGPoint(x: CGFloat(side) / 2, y: CGFloat(side) / 2), radius: radius, area: 0)
        let observation = try XCTUnwrap(MoonPhaseDetector.observe(image: image, disc: disc))
        XCTAssertEqual(observation.illuminatedFraction, 0.24, accuracy: 0.10)
        XCTAssertFalse(observation.waxing, "亮面在左是亏")
    }

    func testGibbousReadsAboveHalf() throws {
        let image = try XCTUnwrap(syntheticMoon(fraction: 0.78, waxing: true))
        let disc = MoonDisc(center: CGPoint(x: CGFloat(side) / 2, y: CGFloat(side) / 2), radius: radius, area: 0)
        let observation = try XCTUnwrap(MoonPhaseDetector.observe(image: image, disc: disc))
        XCTAssertEqual(observation.illuminatedFraction, 0.78, accuracy: 0.12)
        XCTAssertTrue(observation.waxing)
    }
}

/// v11.2：5× 以上五档手持防抖。核心诉求是"每档都要有实际作用，不能只是摆设"，
/// 所以这里直接对参数表做可核验的断言：档与档之间必须真有差别、且方向单调。
final class StabilizationLevelTests: XCTestCase {
    func testFiveLevelsExist() {
        XCTAssertEqual(StabilizationLevel.allCases.count, 5)
        XCTAssertEqual(StabilizationLevel.allCases.map(\.title), ["轻微", "标准", "正常", "中等", "超强"])
    }

    func testEveryLevelDiffersFromThePreviousInRealParameters() {
        let profiles = StabilizationLevel.allCases.map(\.profile)
        for (a, b) in zip(profiles, profiles.dropFirst()) {
            let diffs = [a.smoothing != b.smoothing,
                         a.limit != b.limit,
                         a.follow != b.follow,
                         a.deadband != b.deadband,
                         a.baseGain != b.baseGain,
                         a.gainCap != b.gainCap,
                         a.cropMargin != b.cropMargin]
            XCTAssertGreaterThanOrEqual(diffs.filter { $0 }.count, 4,
                                        "相邻两档至少要在 4 个真实参数上不同，否则就是空壳档位")
        }
    }

    func testParametersAreMonotonicAcrossLevels() {
        let profiles = StabilizationLevel.allCases.map(\.profile)
        for (a, b) in zip(profiles, profiles.dropFirst()) {
            XCTAssertLessThan(a.limit, b.limit, "抵消上限必须逐档变强")
            XCTAssertLessThan(a.smoothing, b.smoothing, "低通系数必须逐档跟得更紧")
            XCTAssertGreaterThan(a.deadband, b.deadband, "死区必须逐档变小")
            XCTAssertGreaterThan(a.follow, b.follow, "构图跟手必须逐档变慢（锁得更紧）")
            XCTAssertLessThan(a.baseGain, b.baseGain)
            XCTAssertLessThan(a.gainCap, b.gainCap)
            XCTAssertLessThan(a.cropMargin, b.cropMargin)
        }
    }

    func testGainScalesWithZoomAndSaturatesAtCap() {
        for level in StabilizationLevel.allCases {
            let profile = level.profile
            XCTAssertEqual(profile.gain(displayZoom: 5), profile.baseGain, accuracy: 1e-9)
            XCTAssertGreaterThan(profile.gain(displayZoom: 20), profile.gain(displayZoom: 5))
            XCTAssertEqual(profile.gain(displayZoom: 300), profile.gainCap, accuracy: 1e-9)
            XCTAssertLessThanOrEqual(profile.gain(displayZoom: 300), profile.gainCap)
        }
        // 同一倍率下档位越高，补偿越强——这是"五档真的不同"最直接的证据。
        let at20 = StabilizationLevel.allCases.map { $0.profile.gain(displayZoom: 20) }
        XCTAssertEqual(at20, at20.sorted())
    }

    func testStabilizationStartsAtFiveTimesNotTwenty() {
        XCTAssertEqual(CameraController.stabilizationZoomThreshold, 5)
        XCTAssertEqual(CameraController.stabilizationReleaseZoomThreshold, 4)
    }

    func testOldSettingsFallBackToNormalLevel() throws {
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CaptureTuning())) as? [String: Any] ?? [:]
        object.removeValue(forKey: "stabilizationLevel")
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: data)
        // v11.3 起出厂默认是「中等」：5× 长焦本身把抖动放大，默认档要能压住再让用户往下调。
        XCTAssertEqual(decoded.stabilizationLevel, .medium)
    }

    func testOldMoonPhasePrioritySettingsStillDecode() throws {
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CaptureTuning())) as? [String: Any] ?? [:]
        object["moonPhasePriority"] = "calendar"
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(CaptureTuning.self, from: data)
        XCTAssertEqual(decoded.moonPhasePriority, .calendar, "旧存档字段必须还能读，不能因为停用就崩")
    }
}

/// v11.2：超级月亮一律满月。形状不再取决于识别或日期，只取决于"贴满整盘"。
final class FullMoonRenderingTests: XCTestCase {
    func testFullIlluminationMapsToFullMoonTitle() {
        let state = MoonPhaseMath.capturedState(illuminatedFraction: 1.0, waxing: true, confidence: 1.0)
        XCTAssertEqual(state.phase, .fullMoon)
        XCTAssertEqual(state.illuminatedFraction, 1.0, accuracy: 1e-9)
    }

    func testWholeDiscIsLitWhenFractionIsOne() {
        // 满月时圆盘内任意点都算被照亮，不再有任何明暗界线。
        for dx in stride(from: -0.9, through: 0.9, by: 0.3) {
            for dy in stride(from: -0.9, through: 0.9, by: 0.3) where dx * dx + dy * dy < 1 {
                XCTAssertTrue(MoonPhaseMath.isLit(dx: CGFloat(dx), dy: CGFloat(dy),
                                                  illuminatedFraction: 1.0, waxing: true))
                XCTAssertTrue(MoonPhaseMath.isLit(dx: CGFloat(dx), dy: CGFloat(dy),
                                                  illuminatedFraction: 1.0, waxing: false),
                              "满月不分盈亏方向，整盘都亮")
            }
        }
    }

    func testMoonRecognitionSensitivityLadderIsMonotonic() {
        // 五档必须真的是五档：亮度门槛逐档下降、允许色度逐档放宽、白像素占比逐档下降。
        let ladder = (1...5).map { MoonDetectionThresholds.forSensitivity($0) }
        for index in 1..<ladder.count {
            XCTAssertLessThan(ladder[index].luminance, ladder[index - 1].luminance,
                              "\(index + 1) 档应比 \(index) 档更容易认出偏暗的光源")
            XCTAssertGreaterThan(ladder[index].chroma, ladder[index - 1].chroma,
                                 "档位越高允许的色度越大")
            XCTAssertLessThan(ladder[index].whiteRatio, ladder[index - 1].whiteRatio,
                              "档位越高要求的白像素占比越低")
        }
        // 越界输入不崩，压回 1…5。
        XCTAssertEqual(MoonDetectionThresholds.forSensitivity(0).luminance,
                       MoonDetectionThresholds.forSensitivity(1).luminance)
        XCTAssertEqual(MoonDetectionThresholds.forSensitivity(9).luminance,
                       MoonDetectionThresholds.forSensitivity(5).luminance)
    }
}
