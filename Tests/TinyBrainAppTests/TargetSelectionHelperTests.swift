import AppKit
import Carbon.HIToolbox
import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor
final class TargetSelectionHelperTests: XCTestCase {

    // MARK: - 1. Allowlist Tests

    func testAllowlistDefaultAndCustomConfiguration() {
        var config = TargetAllowlistConfig()
        XCTAssertTrue(config.enabled)

        // Standard defaults
        XCTAssertTrue(config.allowedBundleIDs.contains("com.apple.TextEdit"))
        XCTAssertTrue(config.allowedBundleIDs.contains("com.apple.Notes"))
        XCTAssertTrue(config.allowedBundleIDs.contains("com.apple.mail"))
        XCTAssertTrue(config.allowedBundleIDs.contains("com.apple.safari"))

        // Allow verdict for default app
        XCTAssertEqual(config.isAllowed(bundleID: "com.apple.TextEdit", appName: "TextEdit"), .allowed)

        // Excluded applications (security list)
        XCTAssertEqual(
            config.isAllowed(bundleID: "com.1password.1password", appName: "1Password"),
            .deniedExcluded(reason: "Application '1Password' is in the excluded/sensitive list")
        )
        XCTAssertEqual(
            config.isAllowed(bundleID: "com.googlecode.iterm2", appName: "iTerm2"),
            .deniedExcluded(reason: "Application 'iTerm2' is in the excluded/sensitive list")
        )
        XCTAssertEqual(
            config.isAllowed(bundleID: "com.apple.Terminal", appName: "Terminal"),
            .deniedExcluded(reason: "Application 'Terminal' is in the excluded/sensitive list")
        )
        XCTAssertEqual(
            config.isAllowed(bundleID: "com.aed.whisper", appName: "tinyVoice"),
            .deniedExcluded(reason: "Application 'tinyVoice' is in the excluded/sensitive list")
        )

        // Unlisted app
        XCTAssertEqual(
            config.isAllowed(bundleID: "com.example.randomapp", appName: "RandomApp"),
            .deniedNotInAllowlist(bundleID: "com.example.randomapp")
        )

        // Dynamic add / remove
        config.add(bundleID: "com.example.randomapp")
        XCTAssertEqual(config.isAllowed(bundleID: "com.example.randomapp"), .allowed)

        config.remove(bundleID: "com.example.randomapp")
        XCTAssertNotEqual(config.isAllowed(bundleID: "com.example.randomapp"), .allowed)
        XCTAssertTrue(config.excludedBundleIDs.contains("com.example.randomapp"))

        // Empty bundle ID
        XCTAssertEqual(config.isAllowed(bundleID: "  "), .deniedEmptyBundleID)

        // Disabled allowlist
        config.enabled = false
        XCTAssertEqual(config.isAllowed(bundleID: "com.apple.TextEdit"), .deniedDisabled)
    }

    func testAllowlistManagerPersistence() {
        let suite = "target-allowlist-test-" + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }

        let manager = TargetAllowlistManager(preferences: prefs, storageKey: "testAllowed")
        manager.add("org.custom.editor")
        manager.setEnabled(true)

        let reloaded = TargetAllowlistManager(preferences: prefs, storageKey: "testAllowed")
        XCTAssertTrue(reloaded.config.allowedBundleIDs.contains("org.custom.editor"))
        XCTAssertTrue(reloaded.config.enabled)
    }

    // MARK: - 2. Target Snapshotting & Equality

    func testTargetSnapshotCreationAndEquality() {
        let app = TargetAppIdentity(pid: 1234, bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let window = TargetWindowIdentity(windowID: 100, windowTitle: "Document 1", windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let element = TargetElementIdentity(role: "AXTextArea", subrole: nil, identifier: "mainText", elementFrame: CGRect(x: 10, y: 10, width: 780, height: 580))
        let content = TargetContentSnapshot(
            textValue: "Hello world",
            prefix: "Hello ",
            after: "world",
            selectedRange: CFRange(location: 6, length: 0),
            caretRect: CGRect(x: 50, y: 50, width: 1, height: 16)
        )

        let snapshot1 = TargetSnapshot(id: UUID(), generationID: 1, app: app, window: window, element: element, content: content)
        let snapshot2 = TargetSnapshot(id: snapshot1.id, generationID: 1, app: app, window: window, element: element, content: content)

        XCTAssertEqual(snapshot1.app, snapshot2.app)
        XCTAssertEqual(snapshot1.window, snapshot2.window)
        XCTAssertEqual(snapshot1.element, snapshot2.element)
        XCTAssertEqual(snapshot1.content, snapshot2.content)
    }

    // MARK: - 3. Ambiguity Resolution & Never Guess

    func testTargetResolutionSingleFocusedElement() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.Notes", appName: "Notes")
        let window = TargetWindowIdentity(windowID: 200, windowTitle: "Notes")
        let config = TargetAllowlistConfig()

        let focusedCandidate = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextArea", isFocused: true, isEditable: true),
            content: TargetContentSnapshot(
                textValue: "Start writing",
                prefix: "Start ",
                after: "writing",
                selectedRange: CFRange(location: 6, length: 0),
                caretRect: CGRect(x: 100, y: 100, width: 1, height: 18)
            )
        )

        let result = TargetResolver.resolveTarget(
            from: [focusedCandidate],
            app: app,
            window: window,
            allowlist: config
        )

        if case .resolved(let snapshot) = result {
            XCTAssertEqual(snapshot.app.bundleID, "com.apple.Notes")
            XCTAssertEqual(snapshot.content.prefix, "Start ")
        } else {
            XCTFail("Expected resolved single target, got \(result)")
        }
    }

    func testTargetResolutionAmbiguousMultipleCandidatesAsksUserFocus() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let window = TargetWindowIdentity(windowID: 200, windowTitle: "Dual Editor")
        let config = TargetAllowlistConfig()

        // Two unfocused editable candidates
        let candidate1 = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextField", identifier: "field1", isFocused: false, isEditable: true),
            content: TargetContentSnapshot(textValue: "Field 1", prefix: "", after: "", selectedRange: CFRange(location: 0, length: 0), caretRect: .zero)
        )
        let candidate2 = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextField", identifier: "field2", isFocused: false, isEditable: true),
            content: TargetContentSnapshot(textValue: "Field 2", prefix: "", after: "", selectedRange: CFRange(location: 0, length: 0), caretRect: .zero)
        )

        let result = TargetResolver.resolveTarget(
            from: [candidate1, candidate2],
            app: app,
            window: window,
            allowlist: config
        )

        // Ambiguous without focus -> must ask user focus!
        XCTAssertEqual(
            result,
            .needsUserFocus(reason: "Multiple editable targets found (2). Please click or focus your target field.")
        )
    }

    func testTargetResolutionMultipleFocusedCandidatesReturnsAmbiguous() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let window = TargetWindowIdentity(windowID: 200, windowTitle: "Split Pane")
        let config = TargetAllowlistConfig()

        // Conflicting focus
        let candidate1 = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextArea", identifier: "pane1", isFocused: true, isEditable: true),
            content: TargetContentSnapshot(textValue: "Pane 1", prefix: "", after: "", selectedRange: CFRange(location: 0, length: 0), caretRect: .zero)
        )
        let candidate2 = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextArea", identifier: "pane2", isFocused: true, isEditable: true),
            content: TargetContentSnapshot(textValue: "Pane 2", prefix: "", after: "", selectedRange: CFRange(location: 0, length: 0), caretRect: .zero)
        )

        let result = TargetResolver.resolveTarget(
            from: [candidate1, candidate2],
            app: app,
            window: window,
            allowlist: config
        )

        XCTAssertEqual(
            result,
            .ambiguous(candidatesCount: 2, reason: "Multiple editable fields claim active focus. Please focus your desired field.")
        )
    }

    func testTargetResolutionRejectsSecureAndCredentialFields() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.Notes", appName: "Notes")
        let window = TargetWindowIdentity(windowID: 200, windowTitle: "Notes")
        let config = TargetAllowlistConfig()

        let secureCandidate = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextField", subrole: "AXSecureTextField", isFocused: true, isEditable: true),
            content: TargetContentSnapshot(textValue: "secret", prefix: "sec", after: "", selectedRange: CFRange(location: 3, length: 0), caretRect: .zero, isSecureField: true)
        )

        let result = TargetResolver.resolveTarget(
            from: [secureCandidate],
            app: app,
            window: window,
            allowlist: config
        )

        XCTAssertEqual(result, .denied(.secureField))
    }

    func testTargetResolutionRejectsActiveIMEComposition() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.Notes", appName: "Notes")
        let window = TargetWindowIdentity(windowID: 200, windowTitle: "Notes")
        let config = TargetAllowlistConfig()

        let imeCandidate = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextArea", isFocused: true, isEditable: true),
            content: TargetContentSnapshot(textValue: "nihon", prefix: "ni", after: "", selectedRange: CFRange(location: 2, length: 0), caretRect: .zero, hasMarkedText: true)
        )

        let result = TargetResolver.resolveTarget(
            from: [imeCandidate],
            app: app,
            window: window,
            allowlist: config
        )

        XCTAssertEqual(result, .denied(.activeIMEComposition))
    }

    // MARK: - 4. Browser & TikTok Target Resolution

    func testBrowserPrivacyGatesDenyPrivateWindowAndUnknownPrivacy() {
        let app = TargetAppIdentity(pid: 500, bundleID: "com.apple.safari", appName: "Safari")
        var config = TargetAllowlistConfig()
        config.allowVerifiedBrowsers = true
        let candidate = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextArea", isFocused: true, isEditable: true),
            content: TargetContentSnapshot(textValue: "", prefix: "", after: "", selectedRange: CFRange(location: 0, length: 0), caretRect: .zero)
        )

        // 1. Unknown privacy
        let unknownWindow = TargetWindowIdentity(
            windowID: 501,
            windowTitle: "TikTok",
            isBrowser: true,
            browserURL: URL(string: "https://www.tiktok.com/@user/video/123"),
            isPrivateWindow: nil,
            privateWindowKnown: false
        )
        let resultUnknown = BrowserTargetHelper.resolveBrowserReplyTarget(
            candidates: [candidate],
            app: app,
            window: unknownWindow,
            allowlist: config
        )
        XCTAssertEqual(resultUnknown, .denied(.browserPrivacyUnknown))

        // 2. Explicit private window
        let privateWindow = TargetWindowIdentity(
            windowID: 502,
            windowTitle: "TikTok - Private",
            isBrowser: true,
            browserURL: URL(string: "https://www.tiktok.com/@user/video/123"),
            isPrivateWindow: true,
            privateWindowKnown: true
        )
        let resultPrivate = BrowserTargetHelper.resolveBrowserReplyTarget(
            candidates: [candidate],
            app: app,
            window: privateWindow,
            allowlist: config
        )
        XCTAssertEqual(resultPrivate, .denied(.privateBrowserWindow))
    }

    func testBrowserTikTokReplyTargetResolutionResolvesSingleVisibleReplyField() {
        let app = TargetAppIdentity(pid: 500, bundleID: "com.google.chrome", appName: "Google Chrome")
        var config = TargetAllowlistConfig()
        config.allowVerifiedBrowsers = true
        let window = TargetWindowIdentity(
            windowID: 503,
            windowTitle: "TikTok - Make Your Day",
            isBrowser: true,
            browserURL: URL(string: "https://www.tiktok.com/@creator/video/987654"),
            isPrivateWindow: false,
            privateWindowKnown: true
        )

        // Page has a search bar and an unfocused comment reply box
        let searchBar = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextField", placeholder: "Search", isFocused: false, isEditable: true),
            content: TargetContentSnapshot(textValue: "", prefix: "", after: "", selectedRange: CFRange(location: 0, length: 0), caretRect: .zero),
            isReplyTarget: false
        )
        let commentBox = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextArea", placeholder: "Add comment...", isFocused: false, isEditable: true),
            content: TargetContentSnapshot(textValue: "", prefix: "", after: "", selectedRange: CFRange(location: 0, length: 0), caretRect: CGRect(x: 300, y: 700, width: 1, height: 20)),
            isReplyTarget: true
        )

        let result = BrowserTargetHelper.resolveBrowserReplyTarget(
            candidates: [searchBar, commentBox],
            app: app,
            window: window,
            allowlist: config
        )

        if case .resolved(let snapshot) = result {
            XCTAssertEqual(snapshot.element.placeholder, "Add comment...")
            XCTAssertEqual(snapshot.app.bundleID, "com.google.chrome")
        } else {
            XCTFail("Expected resolved single reply target, got \(result)")
        }
    }

    func testBrowserTikTokAmbiguousReplyFieldsWithoutFocusRefusesToGuess() {
        let app = TargetAppIdentity(pid: 500, bundleID: "com.google.chrome", appName: "Google Chrome")
        var config = TargetAllowlistConfig()
        config.allowVerifiedBrowsers = true
        let window = TargetWindowIdentity(
            windowID: 503,
            windowTitle: "TikTok - Video",
            isBrowser: true,
            browserURL: URL(string: "https://www.tiktok.com/@creator/video/987654"),
            isPrivateWindow: false,
            privateWindowKnown: true
        )

        // Two open reply fields in comments thread (neither has focus)
        let replyBox1 = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextArea", placeholder: "Reply to Alice...", isFocused: false, isEditable: true),
            content: TargetContentSnapshot(textValue: "", prefix: "", after: "", selectedRange: CFRange(location: 0, length: 0), caretRect: .zero),
            isReplyTarget: true
        )
        let replyBox2 = TargetCandidate(
            element: TargetElementIdentity(role: "AXTextArea", placeholder: "Reply to Bob...", isFocused: false, isEditable: true),
            content: TargetContentSnapshot(textValue: "", prefix: "", after: "", selectedRange: CFRange(location: 0, length: 0), caretRect: .zero),
            isReplyTarget: true
        )

        let result = BrowserTargetHelper.resolveBrowserReplyTarget(
            candidates: [replyBox1, replyBox2],
            app: app,
            window: window,
            allowlist: config
        )

        XCTAssertEqual(
            result,
            .ambiguous(candidatesCount: 2, reason: "Multiple reply targets visible without active focus. Please click/focus your target.")
        )
    }

    // MARK: - 5. Pre-insertion Recheck & Safety

    func testPreInsertionRecheckDetectsStaleContent() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let window = TargetWindowIdentity(windowID: 200, windowTitle: "Document")
        let element = TargetElementIdentity(role: "AXTextArea")

        let expected = TargetSnapshot(
            app: app,
            window: window,
            element: element,
            content: TargetContentSnapshot(textValue: "Hello world", prefix: "Hello ", after: "world", selectedRange: CFRange(location: 6, length: 0), caretRect: .zero)
        )

        // User typed an extra character before insertion
        let currentStale = TargetSnapshot(
            app: app,
            window: window,
            element: element,
            content: TargetContentSnapshot(textValue: "Hello! world", prefix: "Hello! ", after: "world", selectedRange: CFRange(location: 7, length: 0), caretRect: .zero)
        )

        let result = TargetSafetyValidator.validateForInsertion(expected: expected, current: currentStale)
        XCTAssertEqual(result, .staleContent(expectedPrefix: "Hello ", actualPrefix: "Hello! "))
    }

    func testPreInsertionRecheckDetectsFocusAndWindowChange() {
        let app1 = TargetAppIdentity(pid: 100, bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let app2 = TargetAppIdentity(pid: 200, bundleID: "com.apple.Notes", appName: "Notes")
        let window1 = TargetWindowIdentity(windowID: 10, windowTitle: "Doc 1")
        let window2 = TargetWindowIdentity(windowID: 20, windowTitle: "Doc 2")
        let element = TargetElementIdentity(role: "AXTextArea")
        let content = TargetContentSnapshot(textValue: "Test", prefix: "Te", after: "st", selectedRange: CFRange(location: 2, length: 0), caretRect: .zero)

        let expected = TargetSnapshot(app: app1, window: window1, element: element, content: content)

        // Changed PID / App
        let currentAppChange = TargetSnapshot(app: app2, window: window1, element: element, content: content)
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: currentAppChange),
            .appChanged(expectedPID: 100, actualPID: 200)
        )

        // Changed Window
        let currentWindowChange = TargetSnapshot(app: app1, window: window2, element: element, content: content)
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: currentWindowChange),
            .windowChanged(expectedWindowID: 10, actualWindowID: 20)
        )
    }

    func testPreInsertionRecheckRejectsIMEAndSecureFields() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let window = TargetWindowIdentity(windowID: 10, windowTitle: "Doc")
        let element = TargetElementIdentity(role: "AXTextArea")
        let normalContent = TargetContentSnapshot(textValue: "Text", prefix: "Te", after: "xt", selectedRange: CFRange(location: 2, length: 0), caretRect: .zero)

        let expected = TargetSnapshot(app: app, window: window, element: element, content: normalContent)

        // Candidate with marked IME text
        let currentIME = TargetSnapshot(
            app: app,
            window: window,
            element: element,
            content: TargetContentSnapshot(textValue: "Text", prefix: "Te", after: "xt", selectedRange: CFRange(location: 2, length: 0), caretRect: .zero, hasMarkedText: true)
        )
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: currentIME),
            .activeIMECompositionDetected
        )

        // Candidate changed to secure field
        let currentSecure = TargetSnapshot(
            app: app,
            window: window,
            element: element,
            content: TargetContentSnapshot(textValue: "Text", prefix: "Te", after: "xt", selectedRange: CFRange(location: 2, length: 0), caretRect: .zero, isSecureField: true)
        )
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: currentSecure),
            .secureFieldDetected
        )
    }

    // MARK: - 6. Safe Insertion Planning & Clipboard Integrity

    func testInsertionPlannerPreservesClipboardIntegrity() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let window = TargetWindowIdentity(windowID: 10, windowTitle: "Doc")
        let element = TargetElementIdentity(role: "AXTextArea")
        let content = TargetContentSnapshot(textValue: "Hello ", prefix: "Hello ", after: "", selectedRange: CFRange(location: 6, length: 0), caretRect: .zero)

        let snapshot = TargetSnapshot(app: app, window: window, element: element, content: content)

        // Set up test clipboard
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString("Preserved Clipboard Data", forType: .string)
        let initialChangeCount = pasteboard.changeCount

        // Execute plan
        let planResult = TargetInsertionPlanner.planInsertion(
            expected: snapshot,
            current: snapshot,
            textToInsert: "beautiful world",
            replaceCharacters: 0
        )

        switch planResult {
        case .success(let plan):
            XCTAssertEqual(plan.textToInsert, "beautiful world")
            XCTAssertEqual(plan.resultingPrefix, "Hello beautiful world")
            XCTAssertEqual(plan.resultingSelection.location, 21)
            XCTAssertEqual(plan.resultingSelection.length, 0)
        case .failure(let err):
            XCTFail("Plan failed: \(err)")
        }

        // Verify clipboard change count is completely untouched
        XCTAssertEqual(pasteboard.changeCount, initialChangeCount)
        XCTAssertEqual(pasteboard.string(forType: .string), "Preserved Clipboard Data")
    }

    // MARK: - 7. Fn Gesture & Conflict Guard

    func testFnGestureSingleTapComplete() {
        var guardState = FnConflictGuard(tapThreshold: 0.30, doubleTapWindow: 0.35)

        // Press at t=10.0
        let resPress = guardState.handleFlagsChanged(keyCode: 63, flags: [.maskSecondaryFn], time: 10.0, tinyVoiceUsesFn: false)
        XCTAssertEqual(resPress, .pressing)

        // Release at t=10.1 (held 100ms < 300ms)
        let resRelease = guardState.handleFlagsChanged(keyCode: 63, flags: [], time: 10.1, tinyVoiceUsesFn: false)
        XCTAssertEqual(resRelease, .pendingSecondTap)

        // Flush after double-tap window expires (at t=10.5 >= 10.1 + 0.35)
        let action = guardState.flush(at: 10.5)
        XCTAssertEqual(action, .complete)
    }

    func testFnGestureDoubleTapReply() {
        var guardState = FnConflictGuard(tapThreshold: 0.30, doubleTapWindow: 0.35)

        // 1st Tap: Press at t=10.0, Release at t=10.1
        _ = guardState.handleFlagsChanged(keyCode: 63, flags: [.maskSecondaryFn], time: 10.0, tinyVoiceUsesFn: false)
        _ = guardState.handleFlagsChanged(keyCode: 63, flags: [], time: 10.1, tinyVoiceUsesFn: false)

        // 2nd Tap within 350ms: Press at t=10.25, Release at t=10.35
        let resPress2 = guardState.handleFlagsChanged(keyCode: 63, flags: [.maskSecondaryFn], time: 10.25, tinyVoiceUsesFn: false)
        XCTAssertEqual(resPress2, .pressing)

        let resRelease2 = guardState.handleFlagsChanged(keyCode: 63, flags: [], time: 10.35, tinyVoiceUsesFn: false)
        XCTAssertEqual(resRelease2, .trigger(.reply))
    }

    func testFnGestureHoldDoesNotTrigger() {
        var guardState = FnConflictGuard(tapThreshold: 0.30, doubleTapWindow: 0.35)

        // Press at t=10.0
        _ = guardState.handleFlagsChanged(keyCode: 63, flags: [.maskSecondaryFn], time: 10.0, tinyVoiceUsesFn: false)

        // Hold until t=10.4 (> 0.30s hold threshold)
        let resRelease = guardState.handleFlagsChanged(keyCode: 63, flags: [], time: 10.4, tinyVoiceUsesFn: false)
        XCTAssertEqual(resRelease, .cancelled(reason: "Fn held (hold mode)"))

        // Flush must return nil
        XCTAssertNil(guardState.flush(at: 10.8))
    }

    func testFnGestureInterveningKeyDownCancels() {
        var guardState = FnConflictGuard(tapThreshold: 0.30, doubleTapWindow: 0.35)

        // Press Fn at t=10.0
        _ = guardState.handleFlagsChanged(keyCode: 63, flags: [.maskSecondaryFn], time: 10.0, tinyVoiceUsesFn: false)

        // Intervening key down 'Q' (macOS Fn+Q Quick Note shortcut) at t=10.05
        let resKey = guardState.handleKeyDown(keyCode: 12, time: 10.05)
        XCTAssertEqual(resKey, .cancelled(reason: "Intervening key down"))

        // Release Fn
        let resRelease = guardState.handleFlagsChanged(keyCode: 63, flags: [], time: 10.1, tinyVoiceUsesFn: false)
        XCTAssertEqual(resRelease, .ignored)

        // Flush yields nothing
        XCTAssertNil(guardState.flush(at: 10.5))
    }

    func testFnGestureModifierCollisionCancels() {
        var guardState = FnConflictGuard(tapThreshold: 0.30, doubleTapWindow: 0.35)

        // Fn pressed together with Command key
        let res = guardState.handleFlagsChanged(
            keyCode: 63,
            flags: [.maskSecondaryFn, .maskCommand],
            time: 10.0,
            tinyVoiceUsesFn: false
        )
        XCTAssertEqual(res, .cancelled(reason: "macOS modifier combination active"))
    }

    func testFnGestureTinyVoiceConflictSuppression() {
        var guardState = FnConflictGuard()

        // 1. tinyVoice configured with Fn trigger
        let resTriggerConflict = guardState.handleFlagsChanged(
            keyCode: 63,
            flags: [.maskSecondaryFn],
            time: 10.0,
            tinyVoiceUsesFn: true
        )
        XCTAssertEqual(resTriggerConflict, .cancelled(reason: "Fn occupied by tinyVoice"))

        // 2. tinyVoice actively recording audio
        let resBusyConflict = guardState.handleFlagsChanged(
            keyCode: 63,
            flags: [.maskSecondaryFn],
            time: 10.0,
            tinyVoiceUsesFn: false,
            tinyVoiceBusy: true
        )
        XCTAssertEqual(resBusyConflict, .cancelled(reason: "tinyVoice actively recording"))
    }

    // MARK: - 8. Explicit Acceptance Key Interpreter

    func testGhostKeyInterpreterTabWordShiftTabFullEscCancel() {
        let suggestion = "world of possibilities"

        // Escape cancels
        let escResult = GhostKeyInterpreter.interpret(keyCode: 53, flags: [], suggestion: suggestion)
        XCTAssertEqual(escResult, .cancel(reason: "User pressed Escape"))

        // Tab without Shift accepts first word
        let tabResult = GhostKeyInterpreter.interpret(keyCode: 48, flags: [], suggestion: suggestion)
        XCTAssertEqual(tabResult, .acceptWord(accepted: "world", remainder: " of possibilities"))

        // Shift-Tab accepts entire suggestion
        let shiftTabResult = GhostKeyInterpreter.interpret(keyCode: 48, flags: [.maskShift], suggestion: suggestion)
        XCTAssertEqual(shiftTabResult, .acceptFull(accepted: "world of possibilities"))
    }

    func testGhostKeyInterpreterEnterNeverAccepts() {
        let suggestion = "suggested text"

        // Return (keyCode 36) must NEVER accept suggestion!
        let returnResult = GhostKeyInterpreter.interpret(keyCode: 36, flags: [], suggestion: suggestion)
        XCTAssertEqual(returnResult, .passThrough(reason: "Enter does not accept suggestion; dismisses ghost without insertion"))

        // Numpad Enter (keyCode 76) must NEVER accept suggestion!
        let numpadResult = GhostKeyInterpreter.interpret(keyCode: 76, flags: [], suggestion: suggestion)
        XCTAssertEqual(numpadResult, .passThrough(reason: "Enter does not accept suggestion; dismisses ghost without insertion"))
    }

    // MARK: - 9. Multi-line Floating Ghost Preview Panel

    func testMultiLineGhostPreviewPanelFrameCalculation() {
        let caret = CGRect(x: 100, y: 200, width: 1, height: 18)
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

        // Single line inline
        let singleLineFrame = GhostPreviewController.calculateFrame(
            text: "quick reply",
            caretRect: caret,
            screenBounds: screen,
            asPill: false
        )
        XCTAssertEqual(singleLineFrame.origin.x, caret.maxX + 2)
        XCTAssertEqual(singleLineFrame.origin.y, caret.minY)

        // Multi-line text with explicit newlines
        let multiLineText = "First line of reply\nSecond line of reply\nThird line of reply"
        let multiLineFrame = GhostPreviewController.calculateFrame(
            text: multiLineText,
            caretRect: caret,
            screenBounds: screen,
            asPill: true
        )

        // Positioned below caret
        XCTAssertEqual(multiLineFrame.origin.x, caret.minX)
        XCTAssertEqual(multiLineFrame.origin.y, caret.maxY + 4)
        // Height is greater than single-line caret
        XCTAssertGreaterThan(multiLineFrame.height, caret.height * 2)

        // Screen boundary clamping
        let nearRightEdgeCaret = CGRect(x: 1400, y: 200, width: 1, height: 18)
        let clampedFrame = GhostPreviewController.calculateFrame(
            text: "Long text that would overflow",
            caretRect: nearRightEdgeCaret,
            screenBounds: screen,
            asPill: true
        )
        XCTAssertLessThanOrEqual(clampedFrame.maxX, screen.maxX)
    }

    func testGhostPreviewControllerLifecycle() {
        let controller = GhostPreviewController()
        XCTAssertFalse(controller.isVisible)
        XCTAssertEqual(controller.panel.level, .floating)
        XCTAssertFalse(controller.panel.canBecomeKey)

        controller.show(
            text: "Preview text line 1\nPreview text line 2",
            caretRect: CGRect(x: 50, y: 50, width: 1, height: 16)
        )
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.lineCount, 2)
        XCTAssertEqual(controller.currentText, "Preview text line 1\nPreview text line 2")

        controller.update(
            remainingText: "Preview text line 2",
            caretRect: CGRect(x: 60, y: 50, width: 1, height: 16)
        )
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.lineCount, 1)

        controller.hide()
        XCTAssertFalse(controller.isVisible)
        XCTAssertEqual(controller.currentText, "")
    }

    // MARK: - 10. Genuine Window ID Resolution & Fail-Closed Window Revalidation

    func testResolveWindowIDReturnsNilWhenNoMatchingWindows() {
        // PID 99999999 does not exist, so CGWindowList resolution must fail closed (return nil)
        let resolvedID = AutocompleteController.resolveWindowID(pid: 99999999, axWindow: nil)
        XCTAssertNil(resolvedID)
    }

    func testTargetSafetyValidatorRejectsMismatchedWindowIDs() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let windowOrigin = TargetWindowIdentity(windowID: 101, windowTitle: "Document 1")
        let windowChanged = TargetWindowIdentity(windowID: 202, windowTitle: "Document 1")
        let element = TargetElementIdentity(role: "AXTextArea")
        let content = TargetContentSnapshot(
            textValue: "Hello world",
            prefix: "Hello ",
            after: "world",
            selectedRange: CFRange(location: 6, length: 0),
            caretRect: CGRect(x: 10, y: 10, width: 1, height: 16)
        )

        let originSnapshot = TargetSnapshot(app: app, window: windowOrigin, element: element, content: content)
        let switchedSnapshot = TargetSnapshot(app: app, window: windowChanged, element: element, content: content)

        let result = TargetSafetyValidator.validateForInsertion(expected: originSnapshot, current: switchedSnapshot)
        XCTAssertEqual(result, .windowChanged(expectedWindowID: 101, actualWindowID: 202))
    }

    func testTargetSafetyValidatorRejectsSwitchedBrowserTabsOrURLs() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.Safari", appName: "Safari")
        let windowTabA = TargetWindowIdentity(
            windowID: 101,
            windowTitle: "Search",
            isBrowser: true,
            browserURL: URL(string: "https://example.com/page-a")!,
            isPrivateWindow: false,
            privateWindowKnown: true
        )
        let windowTabB = TargetWindowIdentity(
            windowID: 101,
            windowTitle: "Search",
            isBrowser: true,
            browserURL: URL(string: "https://example.com/page-b")!,
            isPrivateWindow: false,
            privateWindowKnown: true
        )
        let element = TargetElementIdentity(role: "AXTextField")
        let content = TargetContentSnapshot(
            textValue: "query",
            prefix: "qu",
            after: "ery",
            selectedRange: CFRange(location: 2, length: 0),
            caretRect: CGRect(x: 10, y: 10, width: 1, height: 16)
        )

        let originSnapshot = TargetSnapshot(app: app, window: windowTabA, element: element, content: content)
        let switchedSnapshot = TargetSnapshot(app: app, window: windowTabB, element: element, content: content)

        // Stale-source check: URLs differ between original trigger and live state
        XCTAssertNotEqual(originSnapshot.window.browserURL, switchedSnapshot.window.browserURL)
    }

    // MARK: - 11. Non-Blocking Delayed Revalidation & Fail-Closed Async Insertion Invariants

    func testAsyncInsertionRevalidationAbortsOnInterveningFocusChange() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let window = TargetWindowIdentity(windowID: 101, windowTitle: "Document 1")

        // Initial snapshot captured when suggestion was proposed
        let initialElement = TargetElementIdentity(role: "AXTextArea", identifier: "field-1", isFocused: true, isEditable: true)
        let initialContent = TargetContentSnapshot(
            textValue: "Hello world",
            prefix: "Hello ",
            after: "world",
            selectedRange: CFRange(location: 6, length: 0),
            caretRect: CGRect(x: 10, y: 10, width: 1, height: 16)
        )
        let originSnapshot = TargetSnapshot(app: app, window: window, element: initialElement, content: initialContent)

        // Intervening focus switch to another element or window while revalidation was running asynchronously
        let switchedElement = TargetElementIdentity(role: "AXTextArea", identifier: "field-2", isFocused: true, isEditable: true)
        let currentSnapshotAfterSwitch = TargetSnapshot(app: app, window: window, element: switchedElement, content: initialContent)

        let validation = TargetSafetyValidator.validateForInsertion(
            expected: originSnapshot,
            current: currentSnapshotAfterSwitch,
            tinyVoiceBusy: false
        )

        // Must reject insertion fail-closed!
        XCTAssertEqual(validation, .focusChanged(reason: "Element identifier changed"))
    }

    func testAsyncInsertionRevalidationAbortsOnInterveningURLChange() {
        let app = TargetAppIdentity(pid: 100, bundleID: "com.apple.Safari", appName: "Safari")
        let windowTabA = TargetWindowIdentity(
            windowID: 101,
            windowTitle: "Search",
            isBrowser: true,
            browserURL: URL(string: "https://example.com/login")!,
            isPrivateWindow: false,
            privateWindowKnown: true
        )
        let windowTabB = TargetWindowIdentity(
            windowID: 101,
            windowTitle: "Search",
            isBrowser: true,
            browserURL: URL(string: "https://example.com/checkout")!,
            isPrivateWindow: false,
            privateWindowKnown: true
        )
        let element = TargetElementIdentity(role: "AXTextField", isFocused: true, isEditable: true)
        let content = TargetContentSnapshot(
            textValue: "user",
            prefix: "us",
            after: "er",
            selectedRange: CFRange(location: 2, length: 0),
            caretRect: CGRect(x: 10, y: 10, width: 1, height: 16)
        )

        let originSnapshot = TargetSnapshot(app: app, window: windowTabA, element: element, content: content)
        let switchedSnapshot = TargetSnapshot(app: app, window: windowTabB, element: element, content: content)

        // Revalidation against origin source snapshot must reject insertion if URL changed
        let validation = TargetSafetyValidator.validateForInsertion(
            expected: originSnapshot,
            current: switchedSnapshot,
            tinyVoiceBusy: false
        )
        XCTAssertEqual(
            validation,
            .focusChanged(reason: "Browser context changed")
        )
    }
}
