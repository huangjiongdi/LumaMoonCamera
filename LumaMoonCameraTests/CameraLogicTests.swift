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
            }
        }
    }
}
