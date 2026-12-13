import XCTest
@testable import TinyBrainCore

final class ChassisTapDetectorTests: XCTestCase {
    func testSingleTapWaitsAndIgnoresSensorEcho() {
        var detector = ChassisTapDetector(requiredTaps: 1, thresholdG: 0.12)
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1, at: 0))
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1.20, at: 0.10))
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1.21, at: 0.12))
        XCTAssertFalse(detector.advance(to: 0.40))
        XCTAssertTrue(detector.advance(to: 0.56))
        XCTAssertFalse(detector.advance(to: 0.60))
    }

    func testDoubleTapRequiresSecondDistinctImpulse() {
        var detector = ChassisTapDetector(requiredTaps: 2, thresholdG: 0.12)
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1, at: 0))
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1.20, at: 0.10))
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1.22, at: 0.12))
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1, at: 0.18))
        XCTAssertTrue(detector.sample(x: 0, y: 0, z: 1.22, at: 0.38))
        XCTAssertFalse(detector.advance(to: 0.8))
    }

    func testSensitivityAndExpiredDoubleTap() {
        var detector = ChassisTapDetector(requiredTaps: 2, thresholdG: 0.30)
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1, at: 0))
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1.20, at: 0.1))
        XCTAssertLessThan(detector.lastImpulseG, detector.thresholdG)
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1.50, at: 0.2))
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1, at: 0.4))
        XCTAssertFalse(detector.sample(x: 0, y: 0, z: 1.50, at: 0.9))
    }
}
