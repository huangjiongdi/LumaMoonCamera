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
}
