import AppKit
import ApplicationServices
import Carbon.HIToolbox
import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor
final class AutocompletePreviewTests: XCTestCase {
    func testExistingLocalAutomaticOptInDoesNotBecomeOnlineConsent() {
        let suite = "tinybrain-auto-egress-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        preferences.set(true, forKey: "automaticExternalPreviewEnabled")
        preferences.set("codex:gpt-6-luna", forKey: "assistant.shortRoute")
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false)
        XCTAssertTrue(model.automaticExternalPreviewEnabled)
        XCTAssertFalse(model.automaticOnlinePreviewEnabled)

        model.setAutomaticOnlinePreviewEnabled(true)
        XCTAssertTrue(preferences.bool(forKey: "automaticOnlinePreviewEnabled"))
    }

    func testBufferedOnlineSuggestionIsShownOnlyAfterLocalResult() {
        let local = CompletionSuggestion(text: "локально", origin: "local")
        let online = CompletionSuggestion(text: "online", origin: "codex")
        XCTAssertEqual(AutocompleteController.automaticPreviewOrder(local: local, bufferedOnline: online), [local, online])
        XCTAssertEqual(AutocompleteController.automaticPreviewOrder(local: nil, bufferedOnline: online), [online])
    }

    func testOnlineAutomaticPreviewEscapesStalledLocalAfterGraceAndCancelsWork() async {
        let onlineReturned = expectation(description: "online proposer returned")
        let graceExpired = expectation(description: "local grace expired")
        let localCancelled = expectation(description: "stalled local proposer was cancelled")
        let streamFinished = expectation(description: "preview result stream finished")
        var received: [AutocompleteController.AutomaticSuggestionResult] = []
        let startedAt = ProcessInfo.processInfo.systemUptime
        let stream = AutocompleteController.automaticSuggestionResults(
            local: { () async -> CompletionSuggestion? in
                do {
                    try await Task.sleep(for: .seconds(30))
                    return CompletionSuggestion(text: "late local", origin: "local")
                } catch {
                    localCancelled.fulfill()
                    return nil
                }
            },
            external: {
                onlineReturned.fulfill()
                return CompletionSuggestion(text: "online", origin: "codex")
            },
            localGraceDeadline: startedAt + 1
        )
        let consumer = Task { @MainActor in
            for await event in stream {
                received.append(event)
                if case .localGraceExpired = event { graceExpired.fulfill() }
            }
            streamFinished.fulfill()
        }
        defer { consumer.cancel() }

        await fulfillment(of: [onlineReturned, graceExpired], timeout: 3)
        await fulfillment(of: [localCancelled, streamFinished], timeout: 1)

        guard let externalIndex = received.firstIndex(where: {
            if case .external(let suggestion, _) = $0 { return suggestion?.text == "online" }
            return false
        }), let graceIndex = received.firstIndex(where: {
            if case .localGraceExpired = $0 { return true }
            return false
        }) else {
            XCTFail("The immediate online result and local grace event must both be delivered")
            return
        }
        XCTAssertLessThan(externalIndex, graceIndex)
        XCTAssertFalse(received.contains {
            if case .local(let suggestion, _) = $0 { return suggestion?.text == "late local" }
            return false
        })
    }

    func testCancellingPreviewRequestCancelsBothProposers() async {
        let localStarted = expectation(description: "local proposer started")
        let externalStarted = expectation(description: "external proposer started")
        let localCancelled = expectation(description: "local proposer cancelled")
        let externalCancelled = expectation(description: "external proposer cancelled")
        let startedAt = ProcessInfo.processInfo.systemUptime
        let stream = AutocompleteController.automaticSuggestionResults(
            local: {
                localStarted.fulfill()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    localCancelled.fulfill()
                }
                return nil
            },
            external: {
                externalStarted.fulfill()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    externalCancelled.fulfill()
                }
                return nil
            },
            localGraceDeadline: startedAt + 10
        )
        let consumer = Task { @MainActor in
            for await _ in stream {}
        }

        await fulfillment(of: [localStarted, externalStarted], timeout: 1)
        consumer.cancel()
        await fulfillment(of: [localCancelled, externalCancelled], timeout: 1)
    }

    func testExplicitLocalProposerDoesNotChangeAutomaticRouteAndFallsBackWhenUnbound() async {
        let target = AutomaticTargetContext(bundleID: "com.apple.TextEdit", windowID: 42)
        let automatic: AutocompleteController.AutomaticSuggestionProposer = { _, _, _ in
            CompletionSuggestion(text: "automatic", origin: "automatic-route")
        }
        let explicit: AutocompleteController.AutomaticSuggestionProposer = { _, _, _ in
            CompletionSuggestion(text: "explicit", origin: "explicit-route")
        }

        let passiveProposer = AutocompleteController.localProposerForRequest(
            explicit: false,
            explicitLocalPropose: explicit,
            automaticPropose: automatic
        )
        let explicitProposer = AutocompleteController.localProposerForRequest(
            explicit: true,
            explicitLocalPropose: explicit,
            automaticPropose: automatic
        )
        let fallbackProposer = AutocompleteController.localProposerForRequest(
            explicit: true,
            explicitLocalPropose: nil,
            automaticPropose: automatic
        )

        let passive = await passiveProposer?("draft", "", target)
        let explicitResult = await explicitProposer?("draft", "", target)
        let fallback = await fallbackProposer?("draft", "", target)
        XCTAssertEqual(passive?.origin, "automatic-route")
        XCTAssertEqual(explicitResult?.origin, "explicit-route")
        XCTAssertEqual(fallback?.origin, "automatic-route")
    }

    func testMissingExplicitSuggestionPreservesSpecificProviderFailure() {
        let providerFailure = "Обрана модель зараз недоступна. Оновіть канали або змініть маршрут."
        XCTAssertEqual(
            AutocompleteController.statusAfterLocalMiss(currentStatus: providerFailure),
            providerFailure
        )
        XCTAssertEqual(
            AutocompleteController.statusAfterLocalMiss(
                currentStatus: AutocompleteController.localPreparingStatus
            ),
            AutocompleteController.onlinePreparingStatus
        )
        XCTAssertEqual(
            AutocompleteController.finalNoSuggestionStatus(currentStatus: providerFailure, explicit: true),
            providerFailure
        )
        XCTAssertEqual(
            AutocompleteController.finalNoSuggestionStatus(
                currentStatus: AutocompleteController.localPreparingStatus,
                explicit: true
            ),
            "Немає підказки"
        )
        XCTAssertEqual(
            AutocompleteController.finalNoSuggestionStatus(
                currentStatus: AutocompleteController.onlinePreparingStatus,
                explicit: false
            ),
            "Немає автоматичної підказки"
        )
    }

    func testExplicitPreviewOrderingPolicyAndTimingFormatting() {
        let local = CompletionSuggestion(text: "локально", origin: "local")
        let online = CompletionSuggestion(text: "online", origin: "codex")
        XCTAssertTrue(AutocompleteController.shouldBufferOnlinePreview(localFinished: false, withinLocalGrace: true))
        XCTAssertFalse(AutocompleteController.shouldBufferOnlinePreview(localFinished: false, withinLocalGrace: false))
        XCTAssertFalse(AutocompleteController.shouldBufferOnlinePreview(localFinished: true, withinLocalGrace: true))
        XCTAssertTrue(AutocompleteController.isLocalPreviewWithinGrace(finishedAt: 0.9, deadline: 1))
        XCTAssertFalse(AutocompleteController.isLocalPreviewWithinGrace(finishedAt: 1.0, deadline: 1))

        XCTAssertEqual(AutocompleteController.automaticPreviewOrder(local: local, bufferedOnline: online), [local, online])
        XCTAssertEqual(AutocompleteController.automaticPreviewOrder(local: nil, bufferedOnline: online), [online])
        XCTAssertEqual(
            AutocompleteController.automaticPreviewOrder(
                local: local, bufferedOnline: nil, onlineAlreadyShown: true
            ),
            []
        )
        XCTAssertEqual(AutocompleteController.explicitPreviewTiming(source: "локально", elapsedMilliseconds: 420),
                       "Перша підказка: локально, 420 мс")
    }

    func testSavedSystemShortcutResumesOnlyWhenAccessibilityReturns() {
        XCTAssertFalse(AutocompleteController.shouldResume(savedEnabled: true, trusted: false, enabled: false))
        XCTAssertFalse(AutocompleteController.shouldResume(savedEnabled: false, trusted: true, enabled: false))
        XCTAssertFalse(AutocompleteController.shouldResume(savedEnabled: true, trusted: true, enabled: true))
        XCTAssertTrue(AutocompleteController.shouldResume(savedEnabled: true, trusted: true, enabled: false))
    }

    func testAutomaticPreviewIsOffByDefaultAndUsesAnIndependentCallback() {
        let controller = AutocompleteController()
        var explicitCalls = 0
        controller.propose = { _, _ in
            explicitCalls += 1
            return CompletionSuggestion(text: "remote", origin: "remote")
        }

        XCTAssertFalse(controller.automaticEnabled)
        XCTAssertNil(controller.automaticPropose)
        XCTAssertNil(controller.automaticExternalPropose)
        controller.setAutomaticEnabled(true)
        XCTAssertTrue(controller.automaticEnabled)
        XCTAssertNil(controller.automaticPropose, "The passive route must not fall back to the explicit callback")

        controller.automaticPropose = { _, _, _ in
            CompletionSuggestion(text: "local", origin: "local")
        }
        XCTAssertNotNil(controller.automaticPropose)
        controller.automaticExternalPropose = { _, _, _ in
            CompletionSuggestion(text: "online", origin: "online")
        }
        XCTAssertNotNil(controller.automaticExternalPropose)
        XCTAssertEqual(explicitCalls, 0)
        controller.setAutomaticEnabled(false)
        XCTAssertFalse(controller.automaticEnabled)
    }

    func testAutomaticPromotionRequiresUnchangedTargetAndLocalPreview() {
        let expected = snapshot(prefix: "hello", after: "", selection: CFRange(location: 5, length: 0))
        let local = CompletionSuggestion(text: " world", origin: "local")

        XCTAssertTrue(AutocompleteController.canPromoteAutomaticSuggestion(
            expected: expected,
            current: snapshot(prefix: "hello", after: "", selection: CFRange(location: 5, length: 0)),
            localSuggestion: local,
            activeSuggestion: local,
            activeRemaining: local.text
        ))
        XCTAssertFalse(AutocompleteController.canPromoteAutomaticSuggestion(
            expected: expected,
            current: snapshot(
                prefix: "hello", after: "", selection: CFRange(location: 5, length: 0),
                caretRect: CGRect(x: 101, y: 100, width: 1, height: 18)
            ),
            localSuggestion: local,
            activeSuggestion: local,
            activeRemaining: local.text
        ), "Caret movement must reject a late online result")
        XCTAssertFalse(AutocompleteController.canPromoteAutomaticSuggestion(
            expected: expected,
            current: snapshot(prefix: "hello!", after: "", selection: CFRange(location: 6, length: 0)),
            localSuggestion: local,
            activeSuggestion: local,
            activeRemaining: local.text
        ), "Text changes must reject a late online result")
        XCTAssertFalse(AutocompleteController.canPromoteAutomaticSuggestion(
            expected: expected,
            current: snapshot(
                prefix: "hello", after: "", selection: CFRange(location: 5, length: 0), windowID: 43
            ),
            localSuggestion: local,
            activeSuggestion: local,
            activeRemaining: local.text
        ), "Window changes must reject a late online result")
        XCTAssertFalse(AutocompleteController.canPromoteAutomaticSuggestion(
            expected: expected,
            current: snapshot(
                prefix: "hello", after: "", selection: CFRange(location: 5, length: 0), elementID: "other-editor"
            ),
            localSuggestion: local,
            activeSuggestion: local,
            activeRemaining: local.text
        ), "Focus changes must reject a late online result")
        XCTAssertFalse(AutocompleteController.canPromoteAutomaticSuggestion(
            expected: expected,
            current: snapshot(prefix: "hello", after: "", selection: CFRange(location: 4, length: 0)),
            localSuggestion: local,
            activeSuggestion: local,
            activeRemaining: local.text
        ), "Caret selection changes must reject a late online result")
        XCTAssertFalse(AutocompleteController.canPromoteAutomaticSuggestion(
            expected: expected,
            current: snapshot(prefix: "hello", after: "", selection: CFRange(location: 5, length: 0)),
            localSuggestion: local,
            activeSuggestion: CompletionSuggestion(text: "other", origin: "local"),
            activeRemaining: "other"
        ), "A preview already changed by acceptance cannot be promoted")
    }

    func testTypingPolicyAcceptsTextEditsAndAllowsShiftTyping() {
        XCTAssertTrue(AutocompleteInputPolicy.shouldScheduleTypingPreview(
            keyCode: Int64(kVK_ANSI_A), flags: [], unicode: "a"
        ))
        XCTAssertTrue(AutocompleteInputPolicy.shouldScheduleTypingPreview(
            keyCode: Int64(kVK_ANSI_A), flags: .maskShift, unicode: "A"
        ))
        XCTAssertTrue(AutocompleteInputPolicy.shouldScheduleTypingPreview(
            keyCode: Int64(kVK_Delete), flags: [], unicode: "\u{8}"
        ))

        XCTAssertFalse(AutocompleteInputPolicy.shouldScheduleTypingPreview(
            keyCode: Int64(kVK_LeftArrow), flags: [], unicode: ""
        ))
        XCTAssertFalse(AutocompleteInputPolicy.shouldScheduleTypingPreview(
            keyCode: Int64(kVK_ANSI_A), flags: .maskCommand, unicode: "a"
        ))
        XCTAssertFalse(AutocompleteInputPolicy.shouldScheduleTypingPreview(
            keyCode: Int64(kVK_Tab), flags: [], unicode: "\t"
        ))
        XCTAssertFalse(AutocompleteInputPolicy.shouldScheduleTypingPreview(
            keyCode: Int64(kVK_Return), flags: [], unicode: "\r"
        ))
    }

    func testExternalExplicitRouteCanDisableRepeatOnLaterTyping() {
        let controller = AutocompleteController()
        XCTAssertTrue(controller.repeatExplicitCompletionAfterTyping)
        XCTAssertTrue(AutocompleteInputPolicy.shouldRepeatExplicitCompletion(armed: true, settingEnabled: true))

        controller.repeatExplicitCompletionAfterTyping = false
        XCTAssertFalse(AutocompleteInputPolicy.shouldRepeatExplicitCompletion(
            armed: true,
            settingEnabled: controller.repeatExplicitCompletionAfterTyping
        ))
        XCTAssertFalse(AutocompleteInputPolicy.shouldRepeatExplicitCompletion(armed: false, settingEnabled: true))
    }

    func testAutomaticTargetContextExposesOnlyBundleAndWindowIdentity() {
        let context = AutomaticTargetContext(bundleID: "com.apple.TextEdit", windowID: 42)
        XCTAssertEqual(context, AutomaticTargetContext(bundleID: "com.apple.TextEdit", windowID: 42))
        XCTAssertNotEqual(context, AutomaticTargetContext(bundleID: "com.apple.Notes", windowID: 42))
        XCTAssertNotEqual(context, AutomaticTargetContext(bundleID: "com.apple.TextEdit", windowID: 43))
    }

    func testAutomaticPreviewStateHasPlainAccessibilityLabels() {
        for state in [AutomaticPreviewState.idle, .preparing, .ready, .cancelled, .blocked] {
            XCTAssertFalse(state.accessibilityLabel.isEmpty)
        }
        XCTAssertTrue(AutomaticPreviewState.ready.accessibilityLabel.contains("Tab"))
        XCTAssertTrue(AutomaticPreviewState.cancelled.accessibilityLabel.contains("ціль змінилася"))
    }

    func testDuplicateInputNotificationPreservesPendingAutomaticPreview() async {
        let probe = SuspendedSuggestionProbe()
        let suggestion = CompletionSuggestion(text: " completion", origin: "synthetic")
        let current = controllerSnapshot(
            prefix: "draft", after: "", selection: CFRange(location: 5, length: 0)
        )
        let controller = AutocompleteController()
        controller.enabled = true
        controller.eventFlagsForTesting = []
        controller.focusedSnapshotReaderForTesting = { current }
        controller.setAutomaticEnabled(true)
        controller.automaticPropose = { _, _, _ in await probe.propose() }

        controller.observedInputChanged()
        let automaticStarted = await waitUntil { probe.calls == 1 }
        XCTAssertTrue(automaticStarted, "The automatic request should reach its proposer")
        controller.observedInputChanged()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(probe.cancellations, 0, "An unchanged pending target must survive duplicate AX events")

        probe.release(with: suggestion)
        let previewAppeared = await waitForPreview(controller, text: suggestion.text)
        XCTAssertTrue(previewAppeared, "The pending request should still display its synthetic completion")
        XCTAssertEqual(probe.calls, 1, "The unchanged notification must not replace the pending request")
        XCTAssertEqual(controller.automaticPreviewState, .ready)
        controller.setAutomaticEnabled(false)
        _ = await waitUntil { !probe.hasPending }
    }

    func testDuplicateInputNotificationPreservesPendingSingleTapCompletion() async {
        let probe = SuspendedSuggestionProbe()
        let suggestion = CompletionSuggestion(text: " single-tap completion", origin: "synthetic")
        let current = controllerSnapshot(
            prefix: "draft", after: "", selection: CFRange(location: 5, length: 0)
        )
        let controller = AutocompleteController()
        controller.enabled = true
        controller.eventFlagsForTesting = []
        controller.focusedSnapshotReaderForTesting = { current }
        controller.setAutomaticEnabled(true)
        controller.automaticPropose = { _, _, _ in await probe.propose() }

        controller.refresh(action: .complete)
        let requestStarted = await waitUntil { probe.calls == 1 }
        XCTAssertTrue(requestStarted, "The single-tap request should reach its proposer")
        controller.observedInputChanged()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(probe.cancellations, 0, "An unchanged pending completion must survive duplicate AX events")

        probe.release(with: suggestion)
        let previewAppeared = await waitForPreview(controller, text: suggestion.text)
        XCTAssertTrue(previewAppeared, "The pending single-tap request should display its synthetic completion")
        XCTAssertEqual(probe.calls, 1, "The unchanged notification must not replace the pending completion")
        controller.setAutomaticEnabled(false)
        _ = await waitUntil { !probe.hasPending }
    }

    func testDuplicateInputNotificationPreservesPendingReply() async {
        let probe = SuspendedSuggestionProbe()
        let suggestion = CompletionSuggestion(text: "synthetic reply", origin: "synthetic")
        let current = controllerSnapshot(
            prefix: "draft", after: "", selection: CFRange(location: 5, length: 0)
        )
        let controller = AutocompleteController()
        controller.enabled = true
        controller.eventFlagsForTesting = []
        controller.focusedSnapshotReaderForTesting = { current }
        controller.setAutomaticEnabled(true)
        controller.reply = { _, _, _ in await probe.propose() }

        controller.refresh(action: .reply)
        let replyStarted = await waitUntil { probe.calls == 1 }
        XCTAssertTrue(replyStarted, "The reply request should reach its proposer")
        controller.observedInputChanged()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(probe.cancellations, 0, "An unchanged pending reply must survive duplicate AX events")

        probe.release(with: suggestion)
        let previewAppeared = await waitForPreview(controller, text: suggestion.text)
        XCTAssertTrue(previewAppeared, "The pending Fn×2 reply should still display its synthetic completion")
        controller.setAutomaticEnabled(false)
        _ = await waitUntil { !probe.hasPending }
    }

    func testDuplicateInputNotificationCancelsPendingRequestForChangedOrMissingSnapshot() async {
        let textTarget = controllerSnapshot(
            prefix: "draft", after: "", selection: CFRange(location: 5, length: 0)
        )
        let textChanged = controllerSnapshot(
            prefix: "draft!", after: "", selection: CFRange(location: 6, length: 0)
        )
        let caretChanged = controllerSnapshot(
            prefix: "draft", after: "", selection: CFRange(location: 5, length: 0),
            caretRect: CGRect(x: 101, y: 100, width: 1, height: 18)
        )
        let selectionChanged = controllerSnapshot(
            prefix: "draft", after: "", selection: CFRange(location: 4, length: 0)
        )
        let windowChanged = controllerSnapshot(
            prefix: "draft", after: "", selection: CFRange(location: 5, length: 0), windowID: 43
        )
        let focusChanged = controllerSnapshot(
            prefix: "draft", after: "", selection: CFRange(location: 5, length: 0),
            element: AXUIElementCreateSystemWide()
        )
        let browserURL = URL(string: "https://example.com/document")!
        let publicBrowserTarget = controllerSnapshot(
            prefix: "draft", after: "", selection: CFRange(location: 5, length: 0),
            bundleID: "com.apple.Safari", appName: "Safari", isBrowser: true,
            browserURL: browserURL, isPrivateWindow: false, privateWindowKnown: true
        )
        let privacyChanged = controllerSnapshot(
            prefix: "draft", after: "", selection: CFRange(location: 5, length: 0),
            bundleID: "com.apple.Safari", appName: "Safari", isBrowser: true,
            browserURL: browserURL, isPrivateWindow: true, privateWindowKnown: true
        )
        let cases: [(String, AutocompleteController.Snapshot, AutocompleteController.Snapshot?)] = [
            ("text", textTarget, textChanged),
            ("caret", textTarget, caretChanged),
            ("selection", textTarget, selectionChanged),
            ("window", textTarget, windowChanged),
            ("focus", textTarget, focusChanged),
            ("browser privacy", publicBrowserTarget, privacyChanged),
            ("missing safe snapshot", textTarget, nil)
        ]

        for (name, initial, changed) in cases {
            let probe = SuspendedSuggestionProbe()
            let controller = AutocompleteController()
            var current: AutocompleteController.Snapshot? = initial
            controller.enabled = true
            controller.eventFlagsForTesting = []
            controller.focusedSnapshotReaderForTesting = { current }
            controller.setAutomaticEnabled(true)
            controller.automaticPropose = { _, _, _ in await probe.propose() }

            controller.observedInputChanged()
            let requestStarted = await waitUntil { probe.calls == 1 }
            XCTAssertTrue(requestStarted, "\(name): request should be pending")
            current = changed
            controller.observedInputChanged()
            let wasCancelled = await waitUntil { probe.cancellations == 1 }
            XCTAssertTrue(wasCancelled, "\(name): a changed or missing snapshot must cancel the pending request")
            controller.setAutomaticEnabled(false)
            _ = await waitUntil { !probe.hasPending }
        }
    }

    func testReduceMotionDisablesPreviewEntranceAnimation() {
        XCTAssertTrue(PreviewMotionPolicy.shouldAnimate(reduceMotion: false))
        XCTAssertFalse(PreviewMotionPolicy.shouldAnimate(reduceMotion: true))
    }

    func testStaleTextSelectionAndFocusCancelPreviewTargets() {
        let expected = snapshot(prefix: "hello", after: "", selection: CFRange(location: 5, length: 0))

        let changedText = snapshot(prefix: "hello!", after: "", selection: CFRange(location: 6, length: 0))
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: changedText),
            .staleContent(expectedPrefix: "hello", actualPrefix: "hello!")
        )

        let changedSelection = snapshot(prefix: "hello", after: "", selection: CFRange(location: 4, length: 0))
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: changedSelection),
            .staleSelection(expectedLocation: 5, actualLocation: 4)
        )

        let changedFocus = snapshot(
            prefix: "hello",
            after: "",
            selection: CFRange(location: 5, length: 0),
            elementID: "another-editor"
        )
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: changedFocus),
            .focusChanged(reason: "Element identifier changed")
        )
    }

    func testDistantEditInLongFieldCancelsInsertionEvenWhenCaretSlicesMatch() {
        let localPrefix = String(repeating: "x", count: 1_200)
        let selection = CFRange(location: 1_501, length: 0)
        let expected = snapshot(
            prefix: localPrefix, after: "tail", selection: selection,
            fullValue: "A" + String(repeating: "x", count: 1_500) + "tail"
        )
        let changed = snapshot(
            prefix: localPrefix, after: "tail", selection: selection,
            fullValue: "B" + String(repeating: "x", count: 1_500) + "tail"
        )
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: changed),
            .staleContent(expectedPrefix: localPrefix, actualPrefix: localPrefix)
        )
    }

    func testIMEAndSecureFieldsAreRejectedBeforePreviewAcceptance() {
        let expected = snapshot(prefix: "hello", after: "", selection: CFRange(location: 5, length: 0))
        let composing = snapshot(
            prefix: "hello",
            after: "",
            selection: CFRange(location: 5, length: 0),
            markedText: true
        )
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: composing),
            .activeIMECompositionDetected
        )

        let secure = snapshot(
            prefix: "hello",
            after: "",
            selection: CFRange(location: 5, length: 0),
            secure: true
        )
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: secure),
            .secureFieldDetected
        )
    }

    func testPrivateOrUnverifiedBrowserTargetsAreRejected() {
        let url = URL(string: "https://example.com/document")!
        let expected = snapshot(
            prefix: "hello",
            after: "",
            selection: CFRange(location: 5, length: 0),
            isBrowser: true,
            browserURL: url,
            isPrivate: false,
            privateWindowKnown: true
        )
        let privateWindow = snapshot(
            prefix: "hello",
            after: "",
            selection: CFRange(location: 5, length: 0),
            isBrowser: true,
            browserURL: url,
            isPrivate: true,
            privateWindowKnown: true
        )
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: privateWindow),
            .focusChanged(reason: "Browser context changed")
        )

        let unknownWindow = snapshot(
            prefix: "hello",
            after: "",
            selection: CFRange(location: 5, length: 0),
            isBrowser: true,
            browserURL: url,
            isPrivate: false,
            privateWindowKnown: false
        )
        XCTAssertEqual(
            TargetSafetyValidator.validateForInsertion(expected: expected, current: unknownWindow),
            .focusChanged(reason: "Browser context changed")
        )
    }

    func testTabShiftTabEscapeAndEnterKeepExplicitAcceptanceRules() {
        XCTAssertEqual(
            GhostKeyInterpreter.interpret(keyCode: Int64(kVK_Tab), flags: [], suggestion: "hello there"),
            .acceptWord(accepted: "hello", remainder: " there")
        )
        XCTAssertEqual(
            GhostKeyInterpreter.interpret(keyCode: Int64(kVK_Tab), flags: .maskShift, suggestion: "hello there"),
            .acceptFull(accepted: "hello there")
        )
        XCTAssertEqual(
            GhostKeyInterpreter.interpret(keyCode: Int64(kVK_Escape), flags: [], suggestion: "hello"),
            .cancel(reason: "User pressed Escape")
        )
        XCTAssertEqual(
            GhostKeyInterpreter.interpret(keyCode: Int64(kVK_Return), flags: [], suggestion: "hello"),
            .passThrough(reason: "Enter does not accept suggestion; dismisses ghost without insertion")
        )
    }

    private func snapshot(
        prefix: String,
        after: String,
        selection: CFRange,
        fullValue: String? = nil,
        elementID: String = "editor",
        secure: Bool = false,
        markedText: Bool = false,
        isBrowser: Bool = false,
        browserURL: URL? = nil,
        isPrivate: Bool? = nil,
        privateWindowKnown: Bool? = nil,
        windowID: UInt32 = 42,
        caretRect: CGRect = CGRect(x: 100, y: 100, width: 1, height: 18)
    ) -> TargetSnapshot {
        let app = TargetAppIdentity(pid: 123, bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let window = TargetWindowIdentity(
            windowID: windowID,
            windowTitle: "Untitled",
            isBrowser: isBrowser,
            browserURL: browserURL,
            isPrivateWindow: isPrivate,
            privateWindowKnown: privateWindowKnown
        )
        let element = TargetElementIdentity(
            role: "AXTextArea",
            identifier: elementID,
            isFocused: true,
            isEditable: true
        )
        let content = TargetContentSnapshot(
            textValue: fullValue ?? prefix + after,
            prefix: prefix,
            after: after,
            selectedRange: selection,
            caretRect: caretRect,
            isSecureField: secure,
            hasMarkedText: markedText
        )
        return TargetSnapshot(app: app, window: window, element: element, content: content)
    }

    private func controllerSnapshot(
        prefix: String,
        after: String,
        selection: CFRange,
        pid: pid_t = 123,
        bundleID: String = "com.apple.TextEdit",
        appName: String = "TextEdit",
        windowID: UInt32 = 42,
        windowTitle: String = "Untitled",
        isBrowser: Bool = false,
        browserURL: URL? = nil,
        isPrivateWindow: Bool? = nil,
        privateWindowKnown: Bool? = nil,
        caretRect: CGRect = CGRect(x: 100, y: 100, width: 1, height: 18),
        element suppliedElement: AXUIElement? = nil
    ) -> AutocompleteController.Snapshot {
        let element = suppliedElement ?? AXUIElementCreateApplication(pid)
        let fullValue = prefix + after
        let app = TargetAppIdentity(pid: pid, bundleID: bundleID, appName: appName)
        let window = TargetWindowIdentity(
            windowID: windowID,
            windowTitle: windowTitle,
            isBrowser: isBrowser,
            browserURL: browserURL,
            isPrivateWindow: isPrivateWindow,
            privateWindowKnown: privateWindowKnown
        )
        let targetElement = TargetElementIdentity(
            role: "AXTextArea", identifier: "editor", isFocused: true, isEditable: true,
            axElement: element
        )
        let content = TargetContentSnapshot(
            textValue: fullValue,
            prefix: prefix,
            after: after,
            selectedRange: selection,
            caretRect: caretRect
        )
        let target = TargetSnapshot(app: app, window: window, element: targetElement, content: content)
        return AutocompleteController.Snapshot(
            element: element,
            pid: pid,
            bundleID: bundleID,
            windowID: windowID,
            windowTitle: windowTitle,
            browserURL: browserURL,
            isPrivateWindow: isPrivateWindow,
            privateWindowKnown: privateWindowKnown,
            selection: selection,
            fullValue: fullValue,
            prefix: prefix,
            after: after,
            caretRect: caretRect,
            targetSnapshotForTesting: target
        )
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func waitForPreview(_ controller: AutocompleteController, text: String) async -> Bool {
        await waitUntil { controller.lastSuggestion == text }
    }

    @MainActor
    private final class SuspendedSuggestionProbe {
        private var continuation: CheckedContinuation<CompletionSuggestion?, Never>?
        private(set) var calls = 0
        private(set) var cancellations = 0
        var hasPending: Bool { continuation != nil }

        func propose() async -> CompletionSuggestion? {
            calls += 1
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation = $0 }
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, let continuation = self.continuation else { return }
                    self.cancellations += 1
                    self.continuation = nil
                    continuation.resume(returning: nil)
                }
            }
        }

        func release(with suggestion: CompletionSuggestion?) {
            continuation?.resume(returning: suggestion)
            continuation = nil
        }
    }
}
