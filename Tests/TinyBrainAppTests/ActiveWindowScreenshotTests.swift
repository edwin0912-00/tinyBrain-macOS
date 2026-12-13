import Foundation
import XCTest
@testable import TinyBrain

@MainActor
final class ActiveWindowScreenshotTests: XCTestCase {
    func testAppGateHonorsAllowlistSensitiveExclusionsAndBrowserOptIn() {
        let config = TargetAllowlistConfig(
            allowedBundleIDs: ["com.apple.Notes", "com.apple.Terminal", "com.google.Chrome"],
            allowVerifiedBrowsers: false
        )
        XCTAssertNoThrow(try ActiveWindowScreenshot.validateApp(
            bundleID: "com.apple.Notes", appName: "Notes", allowlist: config
        ))
        assertDenied("com.apple.Terminal", appName: "Terminal", allowlist: config)
        assertDenied("com.google.Chrome", appName: "Google Chrome", allowlist: config)
        assertDenied("com.example.editor", appName: "Editor", allowlist: config)

        var browserEnabled = config
        browserEnabled.allowVerifiedBrowsers = true
        XCTAssertNoThrow(try ActiveWindowScreenshot.validateApp(
            bundleID: "com.google.Chrome", appName: "Google Chrome", allowlist: browserEnabled
        ))
    }

    func testPNGWriteUsesPrivateDirectoryAndFileModes() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("active-window-screenshot-test-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("screenshots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }

        let expected = Data("png fixture".utf8)
        let output = try ActiveWindowScreenshot.writePNGData(expected, to: directory)
        let fileMode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions] as? NSNumber)
        let directoryMode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)

        XCTAssertEqual(try Data(contentsOf: output), expected)
        XCTAssertEqual(fileMode.intValue, 0o600)
        XCTAssertEqual(directoryMode.intValue, 0o700)
        XCTAssertTrue(output.lastPathComponent.hasSuffix(".png"))
    }

    func testPNGWriteRejectsSymlinkDirectory() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("active-window-screenshot-link-test-\(UUID().uuidString)", isDirectory: true)
        let realDirectory = parent.appendingPathComponent("real", isDirectory: true)
        let link = parent.appendingPathComponent("screenshots", isDirectory: true)
        try FileManager.default.createDirectory(at: realDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realDirectory)

        XCTAssertThrowsError(try ActiveWindowScreenshot.writePNGData(Data("png".utf8), to: link)) { error in
            XCTAssertEqual(error as? ActiveWindowScreenshot.Failure, .unsafeStoragePath)
        }
    }

    func testScreenshotFailureRemainsVisibleWithoutAFileAndClearsOnSuccess() async throws {
        let name="screenshot-state-"+UUID().uuidString
        let preferences=UserDefaults(suiteName:name)!
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            preferences.removePersistentDomain(forName:name)
            try? FileManager.default.removeItem(at:directory)
        }
        let model=BrainModel(dataRoot:directory,preferences:preferences,startsServices:false)
        model.screenshotCapture={ _ in throw ActiveWindowScreenshot.Failure.screenshotEncodingFailed }
        model.captureScreenshot()
        for _ in 0..<30 where model.isCapturingScreenshot { await Task.yield() }
        XCTAssertTrue(model.screenshotFailed)
        XCTAssertNil(model.lastScreenshotURL)
        XCTAssertTrue(model.screenshotStatus.contains("не зроблено"))
        let fixture=directory.appendingPathComponent("fixture.png")
        model.screenshotCapture={ _ in fixture }
        model.captureScreenshot()
        for _ in 0..<30 where model.isCapturingScreenshot { await Task.yield() }
        XCTAssertFalse(model.screenshotFailed)
        XCTAssertEqual(model.lastScreenshotURL,fixture)
    }

    private func assertDenied(
        _ bundleID: String,
        appName: String,
        allowlist: TargetAllowlistConfig,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try ActiveWindowScreenshot.validateApp(bundleID: bundleID, appName: appName, allowlist: allowlist),
            file: file,
            line: line
        ) { error in
            guard let failure = error as? ActiveWindowScreenshot.Failure,
                  case .applicationDenied = failure else {
                return XCTFail("Expected application denial, got \(error)", file: file, line: line)
            }
        }
    }
}
