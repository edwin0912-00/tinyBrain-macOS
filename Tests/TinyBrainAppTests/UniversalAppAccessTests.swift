import XCTest
import AppKit
import ApplicationServices
@testable import TinyBrain

@MainActor final class UniversalAppAccessTests:XCTestCase {
    func testOnlyAbsentNativeTextDescriptionsPermitGenericAXFailure() {
        XCTAssertTrue(TerminalWindowSafety.acceptsMetadataResult(.failure, attribute:kAXDescriptionAttribute, role:"AXTextArea"))
        XCTAssertTrue(TerminalWindowSafety.acceptsMetadataResult(.failure, attribute:kAXDescriptionAttribute, role:"AXTextField"))
        XCTAssertFalse(TerminalWindowSafety.acceptsMetadataResult(.failure, attribute:kAXDescriptionAttribute, role:"AXWebArea"))
        XCTAssertFalse(TerminalWindowSafety.acceptsMetadataResult(.failure, attribute:kAXDescriptionAttribute, role:"AXGroup"))
        XCTAssertFalse(TerminalWindowSafety.acceptsMetadataResult(.failure, attribute:kAXRoleAttribute, role:"AXTextArea"))
        XCTAssertFalse(TerminalWindowSafety.acceptsMetadataResult(.cannotComplete, attribute:kAXDescriptionAttribute, role:"AXTextArea"))
        XCTAssertFalse(TerminalWindowSafety.acceptsMetadataResult(.failure, attribute:kAXDescriptionAttribute, role:"AXTextArea", withinWebContent:true))
        XCTAssertFalse(TerminalWindowSafety.acceptsMetadataResult(.failure, attribute:kAXDescriptionAttribute, role:"AXTextField", withinWebContent:true))
        XCTAssertTrue(TerminalWindowSafety.acceptsMetadataResult(.attributeUnsupported, attribute:kAXDescriptionAttribute, role:"AXTextField", withinWebContent:true))
    }
    func testWholeWindowScanRejectsCredentialSiblingsNotJustFocusedFields() {
        XCTAssertTrue(TerminalWindowSafety.isSensitiveContainer(role:"AXSecureTextField",labels:[]))
        XCTAssertTrue(TerminalWindowSafety.isSensitiveContainer(role:"AXTextField",labels:["AXSecureTextField"]))
        XCTAssertTrue(TerminalWindowSafety.isSensitiveContainer(role:"AXTextField",labels:["Password"]))
        XCTAssertTrue(TerminalWindowSafety.isSensitiveContainer(role:"AXTextField",labels:["код підтвердження"]))
        XCTAssertTrue(TerminalWindowSafety.isSensitiveContainer(role:"AXTextArea",labels:["Integrated Terminal"]))
        XCTAssertFalse(TerminalWindowSafety.isSensitiveContainer(role:"AXStaticText",labels:["Password help"]))
        XCTAssertFalse(TerminalWindowSafety.isSensitiveContainer(role:"AXButton",labels:["Open terminal tool"]))
        XCTAssertFalse(TerminalWindowSafety.isSensitiveContainer(role:"AXTextArea",labels:["Reply"]))
    }
    func testOptInFocusedComposerAncestryWithoutReadingItsText() throws {
        guard let bundle=ProcessInfo.processInfo.environment["TINYBRAIN_TEST_FIELD_BUNDLE"] else {
            throw XCTSkip("Explicit opt-in for metadata-only real field verification")
        }
        let app=try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier:bundle).first)
        let application=AXUIElementCreateApplication(app.processIdentifier)
        var fieldValue:CFTypeRef?, windowValue:CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(application,kAXFocusedUIElementAttribute as CFString,&fieldValue),.success)
        XCTAssertEqual(AXUIElementCopyAttributeValue(application,kAXFocusedWindowAttribute as CFString,&windowValue),.success)
        let field=try XCTUnwrap(fieldValue) as! AXUIElement
        let window=try XCTUnwrap(windowValue) as! AXUIElement
        let start=ProcessInfo.processInfo.systemUptime
        XCTAssertTrue(TerminalWindowSafety.isFieldSafe(field,window:window))
        print("BENCH FIELD_ANCESTRY_MS=\((ProcessInfo.processInfo.systemUptime-start)*1000)")
        print("WINDOW_CAPTURE_ALLOWED=\(TerminalWindowSafety.isSafe(window))")
    }
    func testEmbeddedTerminalMetadataAndUnknownWindowAreDenied() {
        for label in ["Integrated Terminal", "xterm-container", "Термінал", "Shell prompt"] {
            XCTAssertTrue(TerminalWindowSafety.containsTerminalMetadata([label]))
        }
        XCTAssertFalse(TerminalWindowSafety.containsTerminalMetadata(["Reply", "TextEdit document"]))
        XCTAssertFalse(TerminalWindowSafety.isSafe(nil))
        XCTAssertFalse(TerminalWindowSafety.isTerminalContainer(role:"AXCheckBox",labels:["terminal"]))
        XCTAssertFalse(TerminalWindowSafety.isTerminalContainer(role:"AXButton",labels:["Open terminal tool"]))
        XCTAssertTrue(TerminalWindowSafety.isTerminalContainer(role:"AXTextArea",labels:["Integrated Terminal"]))
    }
    func testOptInReadOnlyTextEditWindowInspection() throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_TEST_AX_WINDOW"] == "1" else {
            throw XCTSkip("Requires explicit read-only live Accessibility check")
        }
        let bundle = ProcessInfo.processInfo.environment["TINYBRAIN_TEST_AX_BUNDLE"] ?? "com.apple.TextEdit"
        let app = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier:bundle).first)
        let application = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(application,kAXFocusedWindowAttribute as CFString,&value),.success)
        let windowValue = try XCTUnwrap(value)
        XCTAssertEqual(CFGetTypeID(windowValue),AXUIElementGetTypeID())
        let window = windowValue as! AXUIElement
        let start = Date()
        XCTAssertTrue(TerminalWindowSafety.isSafe(window))
        print("BENCH AX_WINDOW_INSPECTION_MS=\(Date().timeIntervalSince(start)*1000)")
    }
    func testUniversalModeRequiresExplicitOptInAndKeepsSensitiveExclusions() {
        let name="universal-access-"+UUID().uuidString
        let preferences=UserDefaults(suiteName:name)!
        defer { preferences.removePersistentDomain(forName:name) }
        let manager=TargetAllowlistManager(preferences:preferences)
        XCTAssertFalse(manager.config.allowAllNonSensitiveApps)
        XCTAssertNotEqual(manager.config.isAllowed(bundleID:"com.anthropic.claudefordesktop"),.allowed)
        manager.setAllowAllNonSensitiveApps(true)
        manager.setAllowVerifiedBrowsers(true)
        let reopened=TargetAllowlistConfig.load(from:preferences)
        for id in ["com.anthropic.claudefordesktop","com.openai.codex","com.google.antigravity","com.example.future-editor"] {
            XCTAssertEqual(reopened.isAllowed(bundleID:id),.allowed)
            XCTAssertNoThrow(try ActiveWindowScreenshot.validateApp(bundleID:id,appName:id,allowlist:reopened))
        }
        for id in ["com.apple.Terminal","com.agilebits.onepassword","com.apple.ScreenSharing","com.local.tinybrain"] {
            XCTAssertNotEqual(reopened.isAllowed(bundleID:id),.allowed)
        }
    }

    func testPerAppExceptionOverridesUniversalModeAndSurvivesReload() {
        let name="universal-exception-"+UUID().uuidString
        let preferences=UserDefaults(suiteName:name)!
        defer { preferences.removePersistentDomain(forName:name) }
        let manager=TargetAllowlistManager(preferences:preferences)
        manager.setAllowAllNonSensitiveApps(true)
        manager.remove("com.anthropic.claudefordesktop")
        XCTAssertNotEqual(TargetAllowlistConfig.load(from:preferences).isAllowed(bundleID:"com.anthropic.claudefordesktop"),.allowed)
        manager.add("com.anthropic.claudefordesktop")
        XCTAssertEqual(TargetAllowlistConfig.load(from:preferences).isAllowed(bundleID:"com.anthropic.claudefordesktop"),.allowed)
    }

    func testReplyContextUsesUniversalPolicyWithoutExpandingTheIDSet() {
        let context=OnDemandScreenContext()
        let fixture=SyntheticWindowFixture(bundleID:"com.anthropic.claudefordesktop",appName:"Claude",windowTitle:"Synthetic conversation",rawScreenText:"Alex: Can we review the draft?\nYou: Yes, let us review it.")
        if case .success = context.captureContext(from:fixture,allowedBundleIDs:[]) { XCTFail("Legacy empty list must deny the app") }
        let policy=TargetAllowlistConfig(allowVerifiedBrowsers:true,allowAllNonSensitiveApps:true)
        if case .failure(let reason) = context.captureContext(from:fixture,allowedBundleIDs:[],allowlist:policy) { XCTFail(reason.description) }
        let privateBrowser=SyntheticWindowFixture(bundleID:"com.apple.Safari",appName:"Safari",windowTitle:"Private",browserURL:URL(string:"https://example.com"),privateWindowKnown:true,isPrivateWindow:true,rawScreenText:"Private fixture")
        if case .success = context.captureContext(from:privateBrowser,allowedBundleIDs:[],allowlist:policy) { XCTFail("Universal mode must not permit private windows") }
    }
}
