import XCTest
import AppKit
@testable import TinyBrain

@MainActor final class ShortcutFeedbackTests:XCTestCase {
    func testHeadlessPreviewFlagSuppressesOnlyWindowPresentation() {
        XCTAssertFalse(AutocompleteController.shouldPresentPreviewOverlay(
            environment: ["TINYBRAIN_HEADLESS_TESTS": "1"]
        ))
        XCTAssertTrue(AutocompleteController.shouldPresentPreviewOverlay(environment: [:]))
    }

    func testNativeChatFieldExceptionDoesNotWhitelistBrowsers() {
        XCTAssertTrue(AutocompleteController.isNativeChatClient("com.openai.codex"))
        XCTAssertFalse(AutocompleteController.isNativeChatClient("com.google.Chrome"))
        XCTAssertFalse(AutocompleteController.isNativeChatClient("company.thebrowser.Browser"))
        XCTAssertFalse(AutocompleteController.isNativeChatClient("unverified.browser"))
        XCTAssertTrue(TerminalWindowSafety.isPrivateChatMetadata(["Temporary Chat"]))
        XCTAssertTrue(TerminalWindowSafety.isPrivateChatMetadata(["Приватний чат"]))
        XCTAssertTrue(TerminalWindowSafety.isPrivateChatMetadata(["ChatGPT","temporaryChat-window"]))
        XCTAssertTrue(TerminalWindowSafety.isPrivateChatMetadata(["ChatGPT","private_chat"]))
        XCTAssertFalse(TerminalWindowSafety.isPrivateChatMetadata(["ChatGPT"]))
    }
    func testFieldEdgeFallbackRequiresVisibleNonemptyFieldGeometry() throws {
        let screen=CGRect(x:0,y:0,width:1440,height:900)
        let field=CGRect(x:100,y:100,width:600,height:180)
        let anchor=try XCTUnwrap(AutocompleteController.previewAnchor(fieldBounds:field,screenBounds:screen))
        XCTAssertTrue(field.contains(anchor))
        XCTAssertEqual(anchor.minX,field.maxX-4)
        XCTAssertNil(AutocompleteController.previewAnchor(fieldBounds:.zero,screenBounds:screen))
        XCTAssertNil(AutocompleteController.previewAnchor(fieldBounds:CGRect(x:1600,y:10,width:300,height:200),screenBounds:screen))
    }
    func testStatusCannotBeAcceptedWithTabAndEscapeDismissesIt() throws {
        _ = NSApplication.shared
        let controller=AutocompleteController()
        controller.enabled=true
        defer { controller.stop() }
        controller.showShortcutFeedback("Fixture app is not allowed",failure:true,at:CGRect(x:80,y:80,width:1,height:18))
        XCTAssertTrue(controller.shortcutFeedbackVisible)
        XCTAssertTrue(controller.lastSuggestion.isEmpty)
        let tab=try XCTUnwrap(CGEvent(keyboardEventSource:nil,virtualKey:48,keyDown:true))
        XCTAssertFalse(controller.handleEvent(type:.keyDown,event:tab))
        XCTAssertFalse(controller.shortcutFeedbackVisible)
        controller.showShortcutFeedback("Preparing fixture",failure:false,at:CGRect(x:80,y:80,width:1,height:18))
        let escape=try XCTUnwrap(CGEvent(keyboardEventSource:nil,virtualKey:53,keyDown:true))
        XCTAssertTrue(controller.handleEvent(type:.keyDown,event:escape))
        XCTAssertFalse(controller.shortcutFeedbackVisible)
        XCTAssertTrue(controller.lastSuggestion.isEmpty)
    }

    func testPreviewStaysVisibleNearEveryScreenEdge() {
        let screen=CGRect(x:-1440,y:100,width:1440,height:900)
        for preferred in [CGRect(x:-10,y:995,width:440,height:80),CGRect(x:-1500,y:50,width:440,height:80),CGRect(x:-1300,y:200,width:2500,height:1400)] {
            let fitted=AutocompleteController.constrainedPreviewFrame(preferred,visibleFrame:screen)
            XCTAssertTrue(screen.contains(fitted))
            XCTAssertGreaterThan(fitted.width,0)
            XCTAssertGreaterThan(fitted.height,0)
        }
    }
}
