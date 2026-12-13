import XCTest
@testable import TinyBrain

@MainActor final class ChassisTapControllerTests: XCTestCase {
    func testStartsOffAndPersistsModeAndSensitivityWithoutArming() {
        let name = "tinybrain-chassis-tap-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: name)!
        defer { preferences.removePersistentDomain(forName: name) }
        let controller = ChassisTapController(preferences: preferences)
        XCTAssertFalse(controller.enabled)
        XCTAssertFalse(controller.requestedEnabled)
        XCTAssertEqual(controller.requiredTaps, 2)
        controller.requiredTaps = 1
        controller.sensitivity = 0.5
        let reopened = ChassisTapController(preferences: preferences)
        XCTAssertFalse(reopened.enabled)
        XCTAssertEqual(reopened.requiredTaps, 1)
        XCTAssertEqual(reopened.sensitivity, 0.5)
        XCTAssertEqual(reopened.thresholdG, 0.255, accuracy: 0.001)
    }

    func testExplicitOptInSurvivesShutdownAndWaitsForPermissions() {
        let name="tinybrain-chassis-opt-in-"+UUID().uuidString
        let preferences=UserDefaults(suiteName:name)!
        defer { preferences.removePersistentDomain(forName:name) }
        preferences.set(true,forKey:"chassisTap.enabled")
        let controller=ChassisTapController(preferences:preferences)
        XCTAssertTrue(controller.requestedEnabled)
        XCTAssertFalse(controller.enabled)
        controller.resumeIfRequested(permissionGranted:false)
        XCTAssertFalse(controller.enabled)
        XCTAssertTrue(controller.status.contains("потрібні"))
        controller.stop()
        XCTAssertTrue(ChassisTapController(preferences:preferences).requestedEnabled)
        controller.setEnabled(false)
        XCTAssertFalse(ChassisTapController(preferences:preferences).requestedEnabled)
    }

    func testLiveAccelerometerOnlyWhenHardwareTestRequested() throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_HARDWARE_TEST"] == "1" else {
            throw XCTSkip("Opt-in hardware test; set TINYBRAIN_HARDWARE_TEST=1 on an Apple Silicon MacBook")
        }
        let name="tinybrain-chassis-hardware-"+UUID().uuidString
        let preferences=UserDefaults(suiteName:name)!
        defer { preferences.removePersistentDomain(forName:name) }
        preferences.set(true,forKey:"chassisTap.enabled")
        let controller = ChassisTapController(preferences:preferences)
        controller.resumeIfRequested(permissionGranted:true)
        guard controller.enabled else { XCTFail(controller.status); return }
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        XCTAssertGreaterThan(controller.reportCount, 0, controller.status)
        controller.stop()
        XCTAssertFalse(controller.enabled)
    }
}
