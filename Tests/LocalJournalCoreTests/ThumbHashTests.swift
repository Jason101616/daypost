import XCTest
@testable import LocalJournalCore

final class ThumbHashTests: XCTestCase {
    private func solid(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> [UInt8] {
        var pixels: [UInt8] = []
        pixels.reserveCapacity(width * height * 4)
        for _ in 0..<(width * height) {
            pixels += [r, g, b, 255]
        }
        return pixels
    }

    func testOpaqueHashIsCompact() throws {
        let hash = try ThumbHash.encode(
            width: 100, height: 75,
            rgba: solid(width: 100, height: 75, r: 200, g: 40, b: 40)
        )
        XCTAssertGreaterThanOrEqual(hash.count, 5)
        XCTAssertLessThanOrEqual(hash.count, 25)
    }

    func testSolidColourRoundTripsApproximately() throws {
        let hash = try ThumbHash.encode(
            width: 60, height: 60,
            rgba: solid(width: 60, height: 60, r: 30, g: 120, b: 220)
        )
        let decoded = try XCTUnwrap(ThumbHash.decode(hash))
        let center = (decoded.height / 2 * decoded.width + decoded.width / 2) * 4
        XCTAssertEqual(Double(decoded.rgba[center]), 30, accuracy: 20)
        XCTAssertEqual(Double(decoded.rgba[center + 1]), 120, accuracy: 20)
        XCTAssertEqual(Double(decoded.rgba[center + 2]), 220, accuracy: 20)
        XCTAssertEqual(decoded.rgba[center + 3], 255)
    }

    func testAspectRatioSurvivesForLandscapeAndPortrait() throws {
        let landscape = try ThumbHash.encode(
            width: 100, height: 50,
            rgba: solid(width: 100, height: 50, r: 10, g: 10, b: 10)
        )
        let portrait = try ThumbHash.encode(
            width: 50, height: 100,
            rgba: solid(width: 50, height: 100, r: 10, g: 10, b: 10)
        )
        XCTAssertGreaterThan(try XCTUnwrap(ThumbHash.approximateAspectRatio(landscape)), 1.5)
        XCTAssertLessThan(try XCTUnwrap(ThumbHash.approximateAspectRatio(portrait)), 0.75)
        let decoded = try XCTUnwrap(ThumbHash.decode(landscape))
        XCTAssertGreaterThan(decoded.width, decoded.height)
    }

    func testGradientKeepsLeftRightOrder() throws {
        let width = 64, height = 32
        var pixels: [UInt8] = []
        for _ in 0..<height {
            for x in 0..<width {
                let v = UInt8(x * 255 / (width - 1))
                pixels += [v, v, v, 255]
            }
        }
        let decoded = try XCTUnwrap(ThumbHash.decode(
            ThumbHash.encode(width: width, height: height, rgba: pixels)
        ))
        let row = decoded.height / 2 * decoded.width
        let left = decoded.rgba[(row + 1) * 4]
        let right = decoded.rgba[(row + decoded.width - 2) * 4]
        XCTAssertLessThan(Int(left) + 60, Int(right))
    }

    func testTransparentPixelsProduceAlphaHash() throws {
        var pixels = solid(width: 20, height: 20, r: 0, g: 200, b: 0)
        for i in stride(from: 3, to: pixels.count / 2, by: 4) {
            pixels[i] = 0
        }
        let hash = try ThumbHash.encode(width: 20, height: 20, rgba: pixels)
        XCTAssertNotEqual(hash[2] & 0x80, 0)
        XCTAssertNotNil(ThumbHash.decode(hash))
    }

    func testEncodingIsDeterministic() throws {
        let pixels = solid(width: 40, height: 30, r: 90, g: 60, b: 30)
        XCTAssertEqual(
            try ThumbHash.encode(width: 40, height: 30, rgba: pixels),
            try ThumbHash.encode(width: 40, height: 30, rgba: pixels)
        )
    }

    func testRejectsOversizedOrMismatchedInput() {
        XCTAssertThrowsError(try ThumbHash.encode(width: 101, height: 10, rgba: []))
        XCTAssertThrowsError(try ThumbHash.encode(width: 10, height: 10, rgba: [0, 0, 0]))
    }

    func testMalformedHashDecodesToNilInsteadOfTrapping() {
        XCTAssertNil(ThumbHash.decode(Data()))
        XCTAssertNil(ThumbHash.decode(Data([1, 2, 3, 4])))
        XCTAssertNil(ThumbHash.decode(Data([0xFF, 0xFF, 0xFF, 0x07, 0x00])))
    }
}
