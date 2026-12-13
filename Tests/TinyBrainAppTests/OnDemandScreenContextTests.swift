import AppKit
import CoreGraphics
import CoreText
import Foundation
import Vision
import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor
final class OnDemandScreenContextTests: XCTestCase {
    func testUnknownWebHandlerCannotMasqueradeAsTextEditor() throws {
        let appURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("unknown-browser-\(UUID().uuidString).app")
        let contents = appURL.appendingPathComponent("Contents")
        defer { try? FileManager.default.removeItem(at: appURL) }
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.example.editor",
            "CFBundlePackageType": "APPL",
            "CFBundleURLTypes": [["CFBundleURLSchemes": ["http", "https"]]]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))

        XCTAssertTrue(BrowserMetadataHelper.isUnverifiedBrowser(bundleID: "com.example.editor", bundleURL: appURL))
        XCTAssertFalse(BrowserMetadataHelper.isUnverifiedBrowser(bundleID: "com.apple.Safari", bundleURL: appURL))
        XCTAssertFalse(BrowserMetadataHelper.isUnverifiedBrowser(bundleID: "com.apple.TextEdit", bundleURL: nil))
    }


    // Helper to render text into a real CGImage for live Vision OCR testing
    private func renderTextImage(lines: [String], width: Int = 600, height: Int = 200) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica" as CFString, 20, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black
        ]

        var yPos = height - 40
        for line in lines {
            let attrString = NSAttributedString(string: line, attributes: attributes)
            let ctLine = CTLineCreateWithAttributedString(attrString)
            context.textPosition = CGPoint(x: 20, y: yPos)
            CTLineDraw(ctLine, context)
            yPos -= 30
        }

        return context.makeImage()
    }

    // MARK: - 1. TikTok and Browser Conversation Fixtures (ACCEPTANCE #2 & #3)

    func testTikTokBrowserFixtureYieldsContextAndEditableReplyField() {
        let controller = OnDemandScreenContext()
        let tikTokURL = URL(string: "https://www.tiktok.com/@cooking_chef/video/987654321")!

        let rawCommentFeed = """
        TikTok · @cooking_chef
        @alex_runner
        Does this work with oat milk?
        1d ago · Reply · 12

        @cooking_chef
        Yes! Just do not overheat it.
        18h ago · Reply · 5

        @sarah_m
        Tried it today and it was delicious!
        5h ago · Reply · 1

        Add comment...
        Thanks for the tip, will make it tonight!
        """

        let fixture = SyntheticWindowFixture(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            windowID: 401,
            windowTitle: "TikTok - Video by @cooking_chef",
            browserURL: tikTokURL,
            privateWindowKnown: true,
            isPrivateWindow: false,
            rawScreenText: rawCommentFeed
        )

        let result = controller.captureContext(from: fixture, allowedBundleIDs: ["com.apple.Safari"])

        switch result {
        case .success(let screenResult):
            let context = screenResult.conversationContext
            // Verify surrounding comments count
            XCTAssertEqual(context.surroundingMessages.count, 3)

            // Verify observed speaker labels (unverified optical observations)
            XCTAssertEqual(context.surroundingMessages[0].speakerObservation, "@alex_runner")
            XCTAssertTrue(context.surroundingMessages[0].text.contains("Does this work with oat milk?"))
            XCTAssertEqual(context.surroundingMessages[0].isDraft, false)

            XCTAssertEqual(context.surroundingMessages[1].speakerObservation, "@cooking_chef")
            XCTAssertTrue(context.surroundingMessages[1].text.contains("Yes! Just do not overheat it."))
            XCTAssertEqual(context.surroundingMessages[1].isDraft, false)

            XCTAssertEqual(context.surroundingMessages[2].speakerObservation, "@sarah_m")
            XCTAssertTrue(context.surroundingMessages[2].text.contains("Tried it today and it was delicious!"))
            XCTAssertEqual(context.surroundingMessages[2].isDraft, false)

            // Verify editable reply draft is separated from surrounding messages
            XCTAssertNotNil(context.editableDraft)
            XCTAssertEqual(context.editableDraft?.placeholder, "Add comment...")
            XCTAssertEqual(context.editableDraft?.text, "Thanks for the tip, will make it tonight!")

            // Verify surrounding messages DO NOT include the draft text
            for msg in context.surroundingMessages {
                XCTAssertFalse(msg.text.contains("Thanks for the tip"))
            }

            // Verify provenance
            XCTAssertEqual(screenResult.provenance.bundleID, "com.apple.Safari")
            XCTAssertEqual(screenResult.provenance.browserURL, tikTokURL)
            XCTAssertEqual(screenResult.provenance.isBrowserPrivateWindow, false)
            XCTAssertEqual(screenResult.provenance.browserPrivateWindowKnown, true)
            XCTAssertFalse(screenResult.provenance.citations.isEmpty)

        case .failure(let reason):
            XCTFail("Expected success but got failure: \(reason)")
        }
    }

    // MARK: - 2. Browser Privacy & Fail-Closed Behavior (ACCEPTANCE #1 & #3)

    func testBrowserPrivateWindowIsExplicitlyDenied() {
        let controller = OnDemandScreenContext()
        let url = URL(string: "https://www.tiktok.com/@user/video/1")!

        // Safari Private Window
        let safariPrivate = SyntheticWindowFixture(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "Private Browsing",
            browserURL: url,
            privateWindowKnown: true,
            isPrivateWindow: true,
            rawScreenText: "Visible text"
        )
        let res1 = controller.captureContext(from: safariPrivate, allowedBundleIDs: ["com.apple.Safari"])
        XCTAssertEqual(res1, .failure(.browserPrivacyPolicyDenied(.privateBrowserWindow)))

        // Chrome Incognito Window
        let chromeIncognito = SyntheticWindowFixture(
            bundleID: "com.google.Chrome",
            appName: "Google Chrome",
            windowTitle: "TikTok (Incognito)",
            browserURL: url,
            privateWindowKnown: true,
            isPrivateWindow: true,
            rawScreenText: "Visible text"
        )
        let res2 = controller.captureContext(from: chromeIncognito, allowedBundleIDs: ["com.google.Chrome"])
        XCTAssertEqual(res2, .failure(.browserPrivacyPolicyDenied(.privateBrowserWindow)))
    }

    func testBrowserUnknownPrivacyStateFailsClosed() {
        let controller = OnDemandScreenContext()
        let url = URL(string: "https://www.tiktok.com/@user/video/1")!

        // Missing / unverified privacy status
        let unverified = SyntheticWindowFixture(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "TikTok",
            browserURL: url,
            privateWindowKnown: false,
            isPrivateWindow: nil,
            rawScreenText: "Visible text"
        )
        let res = controller.captureContext(from: unverified, allowedBundleIDs: ["com.apple.Safari"])
        XCTAssertEqual(res, .failure(.browserPrivacyPolicyDenied(.browserPrivacyUnknown)))
    }

    func testBrowserURLValidationFailsClosedOnCredentialsOrSecrets() {
        let controller = OnDemandScreenContext()

        // Missing URL
        let missingURL = SyntheticWindowFixture(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "Empty Tab",
            browserURL: nil,
            privateWindowKnown: true,
            isPrivateWindow: false,
            rawScreenText: "Visible text"
        )
        let res1 = controller.captureContext(from: missingURL, allowedBundleIDs: ["com.apple.Safari"])
        XCTAssertEqual(res1, .failure(.browserPrivacyPolicyDenied(.browserURLUnknown)))

        // URL with embedded credentials
        let credURL = URL(string: "https://user:password@example.com/comments")!
        let credFixture = SyntheticWindowFixture(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "Protected page",
            browserURL: credURL,
            privateWindowKnown: true,
            isPrivateWindow: false,
            rawScreenText: "Visible text"
        )
        let res2 = controller.captureContext(from: credFixture, allowedBundleIDs: ["com.apple.Safari"])
        XCTAssertEqual(res2, .failure(.browserPrivacyPolicyDenied(.browserURLCredentials)))

        // URL with secret token
        let tokenURL = URL(string: "https://example.com/comments?access_token=secret123")!
        let tokenFixture = SyntheticWindowFixture(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "Comments",
            browserURL: tokenURL,
            privateWindowKnown: true,
            isPrivateWindow: false,
            rawScreenText: "Visible text"
        )
        let res3 = controller.captureContext(from: tokenFixture, allowedBundleIDs: ["com.apple.Safari"])
        XCTAssertEqual(res3, .failure(.browserPrivacyPolicyDenied(.browserURLSecret)))
    }

    // MARK: - 3. Allowlist & Sensitive Apps (ACCEPTANCE #1)

    func testAllowlistAndSensitiveAppDenials() {
        let controller = OnDemandScreenContext()

        // Disallowed app
        let disallowed = SyntheticWindowFixture(
            bundleID: "com.random.unallowed",
            appName: "RandomApp",
            windowTitle: "Editor",
            rawScreenText: "Sample text"
        )
        let res1 = controller.captureContext(from: disallowed, allowedBundleIDs: ["com.apple.TextEdit"])
        XCTAssertEqual(res1, .failure(.appNotAllowed(bundleID: "com.random.unallowed")))

        // Sensitive app - 1Password (even if caller allowed it)
        let onePass = SyntheticWindowFixture(
            bundleID: "com.agilebits.onepassword7",
            appName: "1Password",
            windowTitle: "Vault",
            rawScreenText: "Login items"
        )
        let res2 = controller.captureContext(from: onePass, allowedBundleIDs: ["com.agilebits.onepassword7"])
        XCTAssertEqual(res2, .failure(.sensitiveAppDenied(bundleID: "com.agilebits.onepassword7")))

        // Sensitive app - Terminal
        let term = SyntheticWindowFixture(
            bundleID: "com.apple.Terminal",
            appName: "Terminal",
            windowTitle: "bash",
            rawScreenText: "bash-3.2$"
        )
        let res3 = controller.captureContext(from: term, allowedBundleIDs: ["com.apple.Terminal"])
        XCTAssertEqual(res3, .failure(.sensitiveAppDenied(bundleID: "com.apple.Terminal")))

        // Sensitive app - tinyVoice
        let voice = SyntheticWindowFixture(
            bundleID: "com.aed.whisper",
            appName: "tinyVoice",
            windowTitle: "Transcribing",
            rawScreenText: "audio"
        )
        let res4 = controller.captureContext(from: voice, allowedBundleIDs: ["com.aed.whisper"])
        XCTAssertEqual(res4, .failure(.sensitiveAppDenied(bundleID: "com.aed.whisper")))
    }

    // MARK: - 4. Password and Secret Markers Protection (ACCEPTANCE #1)

    func testPasswordWindowOrSecureFieldDenied() {
        let controller = OnDemandScreenContext()

        let secureElement = SyntheticElementFixture(
            role: "AXTextField",
            subrole: "AXSecureTextField",
            value: "secretPass",
            isSecure: true
        )
        let secureWindow = SyntheticWindowFixture(
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowTitle: "Login",
            rootElement: secureElement,
            rawScreenText: "Password prompt"
        )

        let res = controller.captureContext(from: secureWindow, allowedBundleIDs: ["com.apple.TextEdit"])
        XCTAssertEqual(res, .failure(.secureWindowOrField))
    }

    func testWholeWindowRejectsSecureOrCredentialSiblingButAllowsOrdinarySibling() {
        let controller = OnDemandScreenContext()
        let editableReply = SyntheticElementFixture(
            role: "AXTextField", value: "Synthetic draft", placeholder: "Reply"
        )
        let secureSibling = SyntheticElementFixture(
            role: "AXTextField", subrole: "AXSecureTextField",
            value: "Synthetic secure value", isSecure: true
        )
        let credentialDescendant = SyntheticElementFixture(
            role: "AXGroup",
            children: [SyntheticElementFixture(role: "AXTextField", placeholder: "Password")]
        )

        for (name, children) in [
            ("secure sibling", [editableReply, secureSibling]),
            ("credential descendant", [editableReply, credentialDescendant])
        ] {
            let fixture = SyntheticWindowFixture(
                bundleID: "com.apple.TextEdit", appName: "TextEdit",
                windowTitle: "Conversation",
                rootElement: SyntheticElementFixture(role: "AXWindow", children: children),
                // The secret marker proves tree validation happens before OCR text filtering.
                rawScreenText: "Authorization: Bearer synthetic-secret"
            )
            XCTAssertEqual(
                controller.captureContext(from: fixture, allowedBundleIDs: ["com.apple.TextEdit"]),
                .failure(.secureWindowOrField),
                "A secure or credential control anywhere in the captured window must stop capture: \(name)"
            )
        }

        let ordinarySibling = SyntheticWindowFixture(
            bundleID: "com.apple.TextEdit", appName: "TextEdit",
            windowTitle: "Conversation",
            rootElement: SyntheticElementFixture(
                role: "AXWindow",
                children: [
                    editableReply,
                    SyntheticElementFixture(role: "AXStaticText", title: "Password reset help")
                ]
            ),
            rawScreenText: "@alex: Visible synthetic conversation"
        )
        guard case .success(let result) = controller.captureContext(
            from: ordinarySibling, allowedBundleIDs: ["com.apple.TextEdit"]
        ) else {
            XCTFail("An ordinary non-editable sibling must not block whole-window capture")
            return
        }
        XCTAssertEqual(result.rawObservation.text, "@alex: Visible synthetic conversation")
    }

    func testSecretMarkersInTitleOrTextAreSuppressed() {
        let controller = OnDemandScreenContext()

        // Secret marker in window title
        let secretTitle = SyntheticWindowFixture(
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowTitle: "-----BEGIN PRIVATE KEY-----",
            rawScreenText: "Normal text"
        )
        let res1 = controller.captureContext(from: secretTitle, allowedBundleIDs: ["com.apple.TextEdit"])
        XCTAssertEqual(res1, .failure(.knownSecretDetected(marker: "Заголовок")))

        // Secret marker in text
        let secretBody = SyntheticWindowFixture(
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowTitle: "Notes",
            rawScreenText: "Important credentials: sk-proj-ab12cd34ef56"
        )
        let res2 = controller.captureContext(from: secretBody, allowedBundleIDs: ["com.apple.TextEdit"])
        XCTAssertEqual(res2, .failure(.knownSecretDetected(marker: "Текст")))
    }

    // MARK: - 5. Live Vision OCR Text Recognition & Unsupported Language (ACCEPTANCE #1)

    func testLiveVisionOCRRecognitionOnRenderedImage() throws {
        let renderedImage = try XCTUnwrap(
            renderTextImage(lines: ["@reviewer: Verified live OCR", "Looks great!"])
        )

        let ocrResult = try OnDemandScreenContext.performOCR(
            on: renderedImage,
            languages: ["en-US"]
        )

        XCTAssertTrue(ocrResult.text.contains("Verified live OCR"))
        XCTAssertFalse(ocrResult.lines.isEmpty)
        XCTAssertGreaterThan(ocrResult.lines[0].confidence, 0.5)
    }

    func testOCRUnsupportedLanguageThrowsExplicitFailure() throws {
        let renderedImage = try XCTUnwrap(
            renderTextImage(lines: ["Test text"])
        )

        XCTAssertThrowsError(
            try OnDemandScreenContext.performOCR(on: renderedImage, languages: ["nonexistent-LANG-99"])
        ) { error in
            guard let failure = error as? ScreenCaptureFailureReason else {
                XCTFail("Expected ScreenCaptureFailureReason, got \(error)")
                return
            }
            XCTAssertEqual(failure, .unsupportedLanguage("nonexistent-LANG-99"))
        }
    }

    // MARK: - 6. Bounded Limits and Truncation (ACCEPTANCE #2)

    func testBoundedContextCapsOversizedMessages() {
        let controller = OnDemandScreenContext()

        // Generate 60 messages (limit is 50)
        var lines: [String] = []
        for i in 1...60 {
            lines.append("@user_\(i): Message number \(i)")
        }

        let fixture = SyntheticWindowFixture(
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowTitle: "Massive Thread",
            rawScreenText: lines.joined(separator: "\n")
        )

        let result = controller.captureContext(from: fixture, allowedBundleIDs: ["com.apple.TextEdit"])

        switch result {
        case .success(let screenResult):
            let context = screenResult.conversationContext
            XCTAssertEqual(context.surroundingMessages.count, ConversationContextParser.maxMessages)
            XCTAssertTrue(screenResult.provenance.isTruncated)
        case .failure(let reason):
            XCTFail("Expected success with truncation, got \(reason)")
        }
    }

    func testWindowOffscreenAndEmptyTextFailExplicitly() {
        let controller = OnDemandScreenContext()

        // Offscreen window
        let offscreen = SyntheticWindowFixture(
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowTitle: "Hidden",
            isOnScreen: false,
            rawScreenText: "Text"
        )
        let res1 = controller.captureContext(from: offscreen, allowedBundleIDs: ["com.apple.TextEdit"])
        XCTAssertEqual(res1, .failure(.windowOffscreenOrMinimized))

        // Empty text
        let empty = SyntheticWindowFixture(
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowTitle: "Blank",
            rawScreenText: "   \n  "
        )
        let res2 = controller.captureContext(from: empty, allowedBundleIDs: ["com.apple.TextEdit"])
        XCTAssertEqual(res2, .failure(.emptyCapturedText))
    }

    // MARK: - 7. Tab & Window Provenance Revalidation

    func testCaptureContextRetainsAccurateWindowIDAndURLProvenance() {
        let controller = OnDemandScreenContext()
        let url = URL(string: "https://example.com/discussion")!
        let fixture = SyntheticWindowFixture(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            windowID: 999,
            windowTitle: "Discussion Forum",
            browserURL: url,
            privateWindowKnown: true,
            isPrivateWindow: false,
            rawScreenText: "@alice: Good morning!\n@bob: Hello there!"
        )

        let result = controller.captureContext(from: fixture, allowedBundleIDs: ["com.apple.Safari"])
        switch result {
        case .success(let contextResult):
            XCTAssertEqual(contextResult.provenance.windowID, 999)
            XCTAssertEqual(contextResult.provenance.browserURL, url)
            XCTAssertEqual(contextResult.provenance.isBrowserPrivateWindow, false)
            XCTAssertEqual(contextResult.provenance.browserPrivateWindowKnown, true)
        case .failure(let reason):
            XCTFail("Expected success, got \(reason)")
        }
    }
}
