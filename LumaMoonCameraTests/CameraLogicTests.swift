import XCTest
import CoreGraphics
import ImageIO
@testable import LumaMoonCamera

final class CameraLogicTests: XCTestCase {
    func testModelCatalogContainsTwentyUniqueModelsWithModeLimits() {
        XCTAssertEqual(SuperResolutionModelDefinition.all.count, 20)
        XCTAssertEqual(Set(SuperResolutionModelDefinition.all.map(\.id)).count, 20)
        XCTAssertEqual(CaptureMode.photo.models.count, 20)
        XCTAssertEqual(CaptureMode.superPixel.models.count, 10)
        XCTAssertEqual(CaptureMode.moon.models.count, 10)
        XCTAssertTrue(SuperResolutionModelDefinition.default.displayName.contains("Compact"))
        XCTAssertTrue(CaptureMode.moon.defaultModel.isGenerative)
        XCTAssertTrue(CaptureMode.moon.models.contains(where: { !$0.isGenerative }))
    }

    func testResolutionChoices() {
        XCTAssertEqual(OutputResolution.standard.map(\.rawValue), [12, 24, 48, 50, 64, 100])
        XCTAssertEqual(OutputResolution.superPixel.map(\.rawValue), [200])
        XCTAssertEqual(OutputResolution.mp200.pixelCount, 200_000_000)
    }

    func testModeOrderSupportsHorizontalSwipe() {
        XCTAssertEqual(CaptureMode.allCases, [.moon, .photo, .superPixel])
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
        let result = MoonProcessor().process(images: [fixture, fixture, fixture])
        XCTAssertNotNil(result)
        XCTAssertLessThanOrEqual(max(result?.image.width ?? .max, result?.image.height ?? .max), 2048)
        XCTAssertFalse(result?.moonDetected ?? true)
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

    func testZoomMappingUsesFocalEquivalentLabelsOverVirtualDeviceFactors() {
        // 界面显示等效焦距倍率，虚拟三摄的 videoZoomFactor 以超广角为 1.0：
        // 显示 0.5× → 设备 1.0（超广角原生）；显示 1× → 设备 2.0（广角原生）。
        let half = CameraZoomMapping.plan(requested: 0.5, mode: .photo, maximumNative: 25)
        XCTAssertEqual(half, CameraZoomPlan(nativeFactor: 1, extraCrop: 1))
        let one = CameraZoomMapping.plan(requested: 1, mode: .photo, maximumNative: 25)
        XCTAssertEqual(one, CameraZoomPlan(nativeFactor: 2, extraCrop: 1))
        let two = CameraZoomMapping.plan(requested: 2, mode: .photo, maximumNative: 25)
        XCTAssertEqual(two, CameraZoomPlan(nativeFactor: 4, extraCrop: 1))
        // 显示 5× → 设备 10.0，正好是 5× 长焦原生，不做数码裁切。
        let five = CameraZoomMapping.plan(requested: 5, mode: .photo, maximumNative: 25)
        XCTAssertEqual(five, CameraZoomPlan(nativeFactor: 10, extraCrop: 1))
        // 超过长焦后固定长焦、靠裁切补足。
        let high = CameraZoomMapping.plan(requested: 200, mode: .photo, maximumNative: 25)
        XCTAssertEqual(high, CameraZoomPlan(nativeFactor: 10, extraCrop: 40))
        // 月亮模式现在也是 5× 长焦底座 + 可变裁切，200× 对应 40× 中心裁切。
        let moon = CameraZoomMapping.plan(requested: 200, mode: .moon, maximumNative: 25)
        XCTAssertEqual(moon, CameraZoomPlan(nativeFactor: 10, extraCrop: 40))
        let moonNear = CameraZoomMapping.plan(requested: 8, mode: .moon, maximumNative: 25)
        XCTAssertEqual(moonNear.nativeFactor, 10)
        XCTAssertEqual(moonNear.extraCrop, 1.6, accuracy: 0.001)
        // 设备上限低于长焦倍率时退到可用上限。
        let capped = CameraZoomMapping.plan(requested: 300, mode: .photo, maximumNative: 8)
        XCTAssertEqual(capped, CameraZoomPlan(nativeFactor: 8, extraCrop: 75))
    }

    func testZoomMappingFollowsWideBasedVirtualDevice() {
        // iPhone 16 Pro 系列的虚拟三摄以广角为 1.0：显示 1× 就是设备 1×，显示 5× 就是设备 5×。
        XCTAssertEqual(CameraZoomMapping.deviceUnit(ultraWideIsBase: true), 2)
        XCTAssertEqual(CameraZoomMapping.deviceUnit(ultraWideIsBase: false), 1)
        let ultraWideIsBase = CameraZoomMapping.deviceUnit(ultraWideIsBase: true)
        let wideIsBase = CameraZoomMapping.deviceUnit(ultraWideIsBase: false)
        XCTAssertEqual(CameraZoomMapping.plan(requested: 1, mode: .photo, maximumNative: 25, deviceUnit: wideIsBase),
                       CameraZoomPlan(nativeFactor: 1, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 0.5, mode: .photo, maximumNative: 25, deviceUnit: wideIsBase),
                       CameraZoomPlan(nativeFactor: 0.5, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 5, mode: .photo, maximumNative: 25, deviceUnit: wideIsBase),
                       CameraZoomPlan(nativeFactor: 5, extraCrop: 1))
        // 长焦之后只做软件裁切，光学段不再跟着倍率乱跳。
        XCTAssertEqual(CameraZoomMapping.plan(requested: 200, mode: .photo, maximumNative: 25, deviceUnit: wideIsBase),
                       CameraZoomPlan(nativeFactor: 5, extraCrop: 40))
        // 超级像素三档 0.5 / 1 / 5 各自落在对应的光学镜头。
        XCTAssertEqual(CameraZoomMapping.plan(requested: 0.5, mode: .superPixel, maximumNative: 25, deviceUnit: wideIsBase),
                       CameraZoomPlan(nativeFactor: 0.5, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 1, mode: .superPixel, maximumNative: 25, deviceUnit: wideIsBase),
                       CameraZoomPlan(nativeFactor: 1, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 5, mode: .superPixel, maximumNative: 25, deviceUnit: wideIsBase),
                       CameraZoomPlan(nativeFactor: 5, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 5, mode: .moon, maximumNative: 25, deviceUnit: ultraWideIsBase),
                       CameraZoomPlan(nativeFactor: 10, extraCrop: 1))
        XCTAssertEqual(CameraZoomMapping.plan(requested: 5, mode: .moon, maximumNative: 25, deviceUnit: wideIsBase),
                       CameraZoomPlan(nativeFactor: 5, extraCrop: 1))
    }

    func testSuperPixelSnapsToNativeLensesWithoutSoftwareCrop() {
        XCTAssertEqual(CameraZoomMapping.nearestNativeZoom(to: 0.8), 1)
        XCTAssertEqual(CameraZoomMapping.nearestNativeZoom(to: 4.9), 5)
        for requested in [0.5, 1, 5] as [CGFloat] {
            let plan = CameraZoomMapping.plan(requested: requested, mode: .superPixel, maximumNative: 25)
            XCTAssertEqual(plan.nativeFactor, requested * CameraZoomMapping.deviceFactorPerDisplayUnit)
            XCTAssertEqual(plan.extraCrop, 1)
        }
        let rejectedDigital = CameraZoomMapping.plan(requested: 3, mode: .superPixel, maximumNative: 25)
        XCTAssertEqual(rejectedDigital.extraCrop, 1)
        XCTAssertTrue([1, 2, 10].contains(rejectedDigital.nativeFactor))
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
}
