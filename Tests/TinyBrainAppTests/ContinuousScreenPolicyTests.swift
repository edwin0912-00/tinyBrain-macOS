import XCTest
@testable import TinyBrain

@MainActor
final class ContinuousScreenPolicyTests: XCTestCase {
    func testLegacyOptInCannotStartContinuousCapture() {
        let suite = "tinybrain-screen-policy-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(true, forKey: "screenMemoryEnabled")
        let controller = ScreenMemoryController(preferences: preferences)
        XCTAssertFalse(controller.enabled)
        XCTAssertFalse(preferences.bool(forKey: "continuousScreenCaptureEnabled"))
    }

    func testScreenMemoryUsesTheSameExplicitAllowlistAsExternalSuggestions() {
        let policy = TargetAllowlistConfig()
        XCTAssertTrue(ScreenMemoryController.isAppAllowed("com.apple.TextEdit", allowlist: policy, excludedBundleIDs: []))
        XCTAssertFalse(ScreenMemoryController.isAppAllowed("com.example.Editor", allowlist: policy, excludedBundleIDs: []))
        XCTAssertFalse(ScreenMemoryController.isAppAllowed("com.apple.TextEdit", allowlist: policy, excludedBundleIDs: ["com.apple.textedit"]))
        XCTAssertFalse(ScreenMemoryController.isAppAllowed("com.google.chrome", allowlist: policy, excludedBundleIDs: []))
        XCTAssertFalse(ScreenMemoryController.isAppAllowed("", allowlist: policy, excludedBundleIDs: []))
        var suggestionsOff = policy
        suggestionsOff.enabled = false
        XCTAssertTrue(ScreenMemoryController.isAppAllowed("com.apple.TextEdit", allowlist: suggestionsOff, excludedBundleIDs: []),
                      "Screen capture has its own switch; disabling suggestions must not silently disable it")
    }
}
