import XCTest
import CoreGraphics
@testable import LumaMoonCamera

final class CameraLogicTests: XCTestCase {
    func testModelCatalogContainsTenUniqueModels() {
        XCTAssertEqual(SuperResolutionModelDefinition.all.count, 10)
        XCTAssertEqual(Set(SuperResolutionModelDefinition.all.map(\.id)).count, 10)
        XCTAssertTrue(SuperResolutionModelDefinition.default.displayName.contains("Compact"))
    }

    func testResolutionChoices() {
        XCTAssertEqual(OutputResolution.standard.map(\.rawValue), [12, 24, 48])
        XCTAssertEqual(OutputResolution.superPixel.map(\.rawValue), [100, 200])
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
        XCTAssertEqual(available.count, 10)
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
        XCTAssertEqual(available.count, 10)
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

    func testHalfZoomRestoresNativeOneWithoutPreviewCrop() {
        let half = CameraZoomMapping.plan(requested: 0.5, virtualMultiplier: 2, maximumNative: 10)
        XCTAssertEqual(half, CameraZoomPlan(nativeFactor: 1, extraCrop: 1))
        let high = CameraZoomMapping.plan(requested: 200, virtualMultiplier: 2, maximumNative: 10)
        XCTAssertEqual(high, CameraZoomPlan(nativeFactor: 10, extraCrop: 40))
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

    func testMoonUsesIndependentNonGenerativeModel() {
        XCTAssertEqual(SuperResolutionModelDefinition.moonModel.id, "RealESRNet_x4plus")
        XCTAssertNotEqual(SuperResolutionModelDefinition.moonModel.id, SuperResolutionModelDefinition.default.id)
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
        let blockWidth = CGFloat(fixture.width) / CGFloat(columns)
        let blockHeight = CGFloat(fixture.height) / CGFloat(rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let sourceX = (CGFloat(column) + 0.5) * blockWidth
                let sourceY = (CGFloat(row) + 0.5) * blockHeight
                let expected = try samplePixel(image: fixture, x: Int(sourceX), y: Int(sourceY))
                let x = min(result.width - 1, Int(sourceX / CGFloat(fixture.width) * CGFloat(result.width)))
                let y = min(result.height - 1, Int(sourceY / CGFloat(fixture.height) * CGFloat(result.height)))
                let pixel = try samplePixel(image: result, x: x, y: y)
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
