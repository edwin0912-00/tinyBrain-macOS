import AppKit
import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor final class AssistantEditorTests:XCTestCase {
    private enum ContextProviderFailure:Error { case denied }

    func testReplyContextProviderRunsOnlyForExplicitReplyWithEmptyContext() async throws {
        var calls=0
        let provider:AssistantSession.ReplyContextProvider = {
            calls += 1
            return "Visible conversation context"
        }
        let screenContext=try await AssistantSession.contextForRequest("",action:.reply,provider:provider)
        XCTAssertEqual(screenContext,"Visible conversation context")
        XCTAssertEqual(calls,1)

        let manualContext=try await AssistantSession.contextForRequest("Manual conversation context",action:.reply,provider:provider)
        let completionContext=try await AssistantSession.contextForRequest("",action:.complete,provider:provider)
        XCTAssertEqual(manualContext,"Manual conversation context")
        XCTAssertEqual(completionContext,"")
        XCTAssertEqual(calls,1)
    }

    func testInlineCompletionUsesCachedContextOnlyWhenManualContextIsEmpty() async throws {
        var calls = 0
        let cachedReceipt = CachedVisibleContext(
            text: "Verified visible context", sourceID: "synthetic-source", contentHash: "synthetic-hash",
            bundleID: "com.apple.TextEdit", windowID: 42, windowTitle: "Synthetic note",
            browserURL: nil, method: .ax, observedAt: Date()
        )
        let provider: AssistantSession.CompletionContextProvider = {
            calls += 1
            return cachedReceipt
        }
        let manual = try await AssistantSession.contextForRequest(
            "Manual context", action: .complete, provider: nil, completionProvider: provider
        )
        XCTAssertEqual(manual, "Manual context")
        XCTAssertEqual(calls, 0)

        let deniedOnlineCache = try await AssistantSession.contextForRequest(
            "", action: .complete, provider: nil, completionProvider: provider,
            allowCachedCompletionContext: false
        )
        XCTAssertEqual(deniedOnlineCache, "")
        XCTAssertEqual(calls, 0)
        let reviewedManual = try await AssistantSession.contextForRequest(
            "Reviewed manual context", action: .complete, provider: nil,
            completionProvider: provider, allowCachedCompletionContext: false
        )
        XCTAssertEqual(reviewedManual, "Reviewed manual context")
        XCTAssertEqual(calls, 0)

        let cached = try await AssistantSession.contextForRequest(
            "", action: .complete, provider: nil, completionProvider: provider,
            allowCachedCompletionContext: true
        )
        XCTAssertEqual(cached, "Verified visible context")
        XCTAssertEqual(calls, 1)
    }

    func testInternalCachedReplyContextRequiresConsentButReviewedManualContextWins() async throws {
        var calls = 0
        let cachedContext = CachedVisibleContext(
            text: "Prior application context with enough words to answer.",
            sourceID: "prior-source", contentHash: "prior-hash", bundleID: "com.apple.TextEdit",
            windowID: 42, windowTitle: "Synthetic note", browserURL: nil,
            method: .ax, observedAt: Date()
        )
        let cachedProvider: AssistantSession.CompletionContextProvider = {
            calls += 1
            return cachedContext
        }

        do {
            _ = try await AssistantSession.contextForRequest(
                "", action: .reply, provider: nil, cachedReplyProvider: cachedProvider,
                allowCachedReplyContext: false
            )
            XCTFail("An online internal reply must not consume prior-app cache without consent")
        } catch AssistantContextFailure.providerUnavailable { }
        XCTAssertEqual(calls, 0)

        let local = try await AssistantSession.contextForRequest(
            "", action: .reply, provider: nil, cachedReplyProvider: cachedProvider,
            allowCachedReplyContext: true
        )
        XCTAssertTrue(local.contains("Prior application context"))
        XCTAssertEqual(calls, 1)

        let manual = try await AssistantSession.contextForRequest(
            "Reviewed manual conversation context with enough words.",
            action: .reply, provider: nil, cachedReplyProvider: cachedProvider,
            allowCachedReplyContext: false
        )
        XCTAssertEqual(manual, "Reviewed manual conversation context with enough words.")
        XCTAssertEqual(calls, 1)
    }

    func testOneWordManualContextStopsBeforeModelGeneration() async throws {
        do {
            _ = try await AssistantSession.contextForRequest("Тест", action: .reply, provider: nil)
            XCTFail("A one-word saved context must not launch a reply model")
        } catch AssistantContextFailure.insufficientContext {
            // The editor shows a context action instead of insertable ghost text.
        }
        let session = AssistantSession(preferences: UserDefaults(suiteName: "assistant-short-context-" + UUID().uuidString)!)
        let choice = ModelChoice(channel: .ollama, model: "synthetic-local", title: "Synthetic Local")
        session.availableReplyModels = [choice]; session.replyRoute = choice.id; session.context = "Тест"
        let editor = AssistantTextView(); editor.session = session; editor.delegate = editor; session.editor = editor
        editor.string = "synthetic draft"; editor.setSelectedRange(NSRange(location: 15, length: 0))

        session.request(.reply)

        XCTAssertFalse(session.busy)
        XCTAssertTrue(session.suggestion.isEmpty)
        XCTAssertTrue(session.status.contains("Потрібен контекст"), session.status)
    }

    func testMissingOrFailingReplyContextProviderDoesNotInventContext() async throws {
        do {
            _ = try await AssistantSession.contextForRequest("",action:.reply,provider:nil)
            XCTFail("Replies without manual context require a provider")
        } catch AssistantContextFailure.providerUnavailable { }

        let denied:AssistantSession.ReplyContextProvider = { throw ContextProviderFailure.denied }
        do {
            _ = try await AssistantSession.contextForRequest("",action:.reply,provider:denied)
            XCTFail("A denied capture must stop the reply request")
        } catch ContextProviderFailure.denied {
            // The request path reports this error through the editor status and sends nothing.
        }

        let empty:AssistantSession.ReplyContextProvider = { " \n " }
        do {
            _ = try await AssistantSession.contextForRequest("",action:.reply,provider:empty)
            XCTFail("An empty provider result must stop the reply request")
        } catch AssistantContextFailure.emptyProviderResult { }
    }

    func testReplyWithoutManualContextOrProviderStopsBeforeGeneration() {
        let session=AssistantSession(preferences:UserDefaults(suiteName:"assistant-no-context-"+UUID().uuidString)!)
        let choice=ModelChoice(channel:.ollama,model:"qwen-local",title:"Qwen local")
        session.availableReplyModels=[choice]; session.replyRoute=choice.id
        let editor=AssistantTextView(); editor.session=session; editor.delegate=editor; session.editor=editor
        editor.string="draft"; editor.setSelectedRange(NSRange(location:5,length:0))

        session.request(.reply)

        XCTAssertFalse(session.busy)
        XCTAssertTrue(session.status.contains("Немає дозволеного джерела контексту"),session.status)
    }

    func testKnowledgeSearchQueryIncludesVisibleScreenContext() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("assistant-screen-search-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store=try BrainStore(url:root.appendingPathComponent("memory.sqlite"))
        let record=MemoryRecord(title:"Conversation reference",body:"Discussed marmot otter zephyr.",kind:.note,
                                sourcePath:"fixture",sourceID:"screen-context")
        _ = try store.ingest(ImportBatch(records:[record]))

        let query=AssistantSession.knowledgeQuery(context:"Visible conversation: marmot otter zephyr",before:"unrelated draft")
        XCTAssertTrue(try store.search(query,limit:3).contains(where:{$0.record.id == record.id}))
    }

    func testBrainModelWiresStrictReplyContextProviderForSyntheticCapture() async throws {
        let suite = "assistant-context-provider-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        preferences.set(true, forKey: "automaticExternalPreviewEnabled")
        preferences.set(true, forKey: "automaticOnlinePreviewEnabled")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("assistant-context-provider-" + UUID().uuidString)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false)

        XCTAssertNotNil(model.assistant.replyContextProvider)
        XCTAssertFalse(model.screenMemory.enabled, "A reply context request must not enable background capture")
        XCTAssertNotNil(model.autocomplete.automaticExternalPropose)

        let fixture = SyntheticWindowFixture(
            bundleID: "com.apple.TextEdit", appName: "TextEdit",
            windowTitle: "Synthetic conversation",
            rawScreenText: "@alex: The lighthouse meeting begins at noon."
        )
        guard case .success(let result) = model.screenContext.captureContext(
            from: fixture,
            allowedBundleIDs: model.allowlistManager.config.allowedBundleIDs,
            allowlist: model.allowlistManager.config
        ) else {
            XCTFail("The synthetic permitted source should produce an on-demand result")
            return
        }

        let now = Date()
        let permitted = BrainModel.permittedReplyContext(
            from: result, matchingBundleID: "com.apple.TextEdit",
            allowlist: model.allowlistManager.config, now: now
        )
        XCTAssertTrue(permitted?.contains("The lighthouse meeting begins at noon") == true)
        XCTAssertTrue(permitted?.contains(result.rawObservation.id) == true)
        XCTAssertTrue(permitted?.contains("com.apple.TextEdit") == true)
        XCTAssertFalse(permitted?.contains(result.rawObservation.windowTitle) == true,
                        "Window titles remain local validation metadata, not generated context headers")
        let wiredContext = try await AssistantSession.contextForRequest(
            "", action: .reply, provider: model.assistant.replyContextProvider,
            cachedReplyProvider: model.assistant.cachedReplyContextProvider,
            allowCachedReplyContext: true
        )
        XCTAssertTrue(wiredContext.contains("The lighthouse meeting begins at noon"))
        XCTAssertFalse(model.screenMemory.enabled)
        XCTAssertNotNil(model.autocomplete.explicitExternalPropose)
        let target = AutomaticTargetContext(
            bundleID: result.rawObservation.bundleID, windowID: result.rawObservation.windowID,
            windowTitle: result.rawObservation.windowTitle
        )
        let internalCached = try XCTUnwrap(model.cachedPermittedVisibleContext(matchingTarget: nil))
        let externalCached = try XCTUnwrap(model.cachedPermittedVisibleContext(matchingTarget: target))
        XCTAssertEqual(internalCached, externalCached)
        XCTAssertEqual(internalCached.sourceID, result.rawObservation.id)
        XCTAssertTrue(internalCached.text.contains(result.rawObservation.id))
        XCTAssertFalse(internalCached.text.contains(result.rawObservation.windowTitle))
        let localChoice = ModelChoice(channel: .ollama, model: "synthetic-local", title: "Synthetic Local")
        let onlineChoice = ModelChoice(channel: .codex, model: "synthetic-online", title: "Synthetic Online")
        XCTAssertTrue(model.cachedCompletionContextIsCurrent(internalCached, target: nil, choice: localChoice))
        XCTAssertFalse(model.cachedCompletionContextIsCurrent(internalCached, target: nil, choice: onlineChoice),
                       "Prior-app cache stays local without external knowledge consent")
        model.assistant.externalKnowledgeAllowed = true
        XCTAssertFalse(model.cachedCompletionContextIsCurrent(internalCached, target: nil, choice: onlineChoice), "No-target Writing callers must not upload prior-window raw cache under KB excerpt consent")
        model.assistant.externalKnowledgeAllowed = false
        XCTAssertTrue(model.cachedCompletionContextIsCurrent(externalCached, target: target, choice: onlineChoice),
                      "The exact allowed current target is permitted by automatic preview consent, independent of KB consent")
        model.setAutomaticOnlinePreviewEnabled(false)
        XCTAssertFalse(model.cachedCompletionContextIsCurrent(externalCached, target: target, choice: onlineChoice))
        XCTAssertTrue(model.cachedCompletionContextIsCurrent(
            externalCached, target: target, choice: onlineChoice, explicitRequest: true
        ), "An explicit Fn request may use current verified visible context without background-preview opt-ins")
        XCTAssertNil(model.cachedPermittedVisibleContext(
            matchingTarget: AutomaticTargetContext(bundleID: target.bundleID, windowID: target.windowID + 1)
        ))
        XCTAssertNil(model.cachedPermittedVisibleContext(
            matchingTarget: AutomaticTargetContext(
                bundleID: target.bundleID, windowID: target.windowID, windowTitle: "Another document"
            )
        ), "Same-app context from another document must not be reused")
        XCTAssertNil(model.cachedPermittedVisibleContext(
            matchingTarget: AutomaticTargetContext(
                bundleID: target.bundleID, windowID: target.windowID, browserURL: URL(string: "https://example.com/other")
            )
        ), "A target tab URL must match when supplied")
        XCTAssertNil(model.cachedPermittedVisibleContext(
            matchingTarget: AutomaticTargetContext(bundleID: "com.apple.Mail", windowID: target.windowID)
        ))
        XCTAssertNotNil(model.assistant.completionContextProvider)
        let completionContext = try await AssistantSession.contextForRequest(
            "", action: .complete, provider: nil,
            completionProvider: model.assistant.completionContextProvider,
            allowCachedCompletionContext: true
        )
        XCTAssertEqual(completionContext, internalCached.text)

        let replacementFixture = SyntheticWindowFixture(
            bundleID: "com.apple.TextEdit", appName: "TextEdit",
            windowTitle: "Synthetic conversation",
            rawScreenText: "A replacement conversation in this same synthetic window."
        )
        guard case .success = model.screenContext.captureContext(
            from: replacementFixture,
            allowedBundleIDs: model.allowlistManager.config.allowedBundleIDs,
            allowlist: model.allowlistManager.config
        ) else {
            XCTFail("The replacement fixture should be accepted")
            return
        }
        XCTAssertFalse(model.cachedCompletionContextIsCurrent(internalCached, target: nil, choice: localChoice),
                       "A replaced cached source must not pass the before-dispatch identity check")

        XCTAssertNil(BrainModel.permittedReplyContext(
            from: result, matchingBundleID: "com.apple.Mail",
            allowlist: model.allowlistManager.config, now: now
        ))
        XCTAssertNil(BrainModel.permittedReplyContext(
            from: result, matchingBundleID: "com.apple.TextEdit",
            allowlist: model.allowlistManager.config, now: now,
            matchingWindowID: result.rawObservation.windowID + 1
        ), "A same-app capture from another window must be rejected before generation")
        XCTAssertNil(BrainModel.permittedReplyContext(
            from: result, matchingBundleID: "com.apple.TextEdit",
            allowlist: model.allowlistManager.config, now: now,
            matchingWindowID: result.rawObservation.windowID,
            matchingWindowTitle: "Another document"
        ), "A same-window document change must be rejected before generation")
        XCTAssertNil(BrainModel.permittedReplyContext(
            from: result, matchingBundleID: "com.apple.TextEdit",
            allowlist: model.allowlistManager.config, now: now.addingTimeInterval(21)
        ))
        XCTAssertNil(BrainModel.permittedReplyContext(
            from: result, matchingBundleID: "com.apple.TextEdit",
            allowlist: model.allowlistManager.config, now: now,
            matchingWindowID: result.rawObservation.windowID + 1
        ), "A same-app capture from another window must be rejected before generation")

        var secretResult = result
        secretResult.rawObservation.text = "Authorization: Bearer synthetic-secret"
        secretResult.rawObservation.contentHash = ScreenObservation.hash(secretResult.rawObservation.text)
        var secretProvenance = secretResult.provenance
        secretProvenance.contentHash = secretResult.rawObservation.contentHash
        secretProvenance.characterCount = secretResult.rawObservation.text.count
        secretResult.provenance = secretProvenance
        var secretConversation = secretResult.conversationContext
        secretConversation.provenance = secretProvenance
        secretResult.conversationContext = secretConversation
        XCTAssertNil(BrainModel.permittedReplyContext(
            from: secretResult, matchingBundleID: "com.apple.TextEdit",
            allowlist: model.allowlistManager.config, now: now
        ))

        let mismatchedProvider: AssistantSession.ReplyContextProvider = {
            guard let permitted = BrainModel.permittedReplyContext(
                from: result, matchingBundleID: "com.apple.Mail",
                allowlist: model.allowlistManager.config, now: now
            ) else { throw AssistantContextFailure.insufficientContext }
            return permitted
        }
        do {
            _ = try await AssistantSession.contextForRequest(
                "", action: .reply, provider: mismatchedProvider
            )
            XCTFail("A mismatched source must stop the reply before generation")
        } catch AssistantContextFailure.insufficientContext { }
    }

    func testCachedOnDemandReplyContextRejectsPrivateBrowserProvenance() throws {
        let allowlist = TargetAllowlistConfig(allowVerifiedBrowsers: true)
        let controller = OnDemandScreenContext()
        let fixture = SyntheticWindowFixture(
            bundleID: "com.apple.Safari", appName: "Safari",
            windowTitle: "Synthetic conversation",
            browserURL: URL(string: "https://example.com/chat"),
            privateWindowKnown: true, isPrivateWindow: false,
            rawScreenText: "@alex: We should review the roadmap tomorrow."
        )
        guard case .success(var result) = controller.captureContext(
            from: fixture, allowedBundleIDs: allowlist.allowedBundleIDs, allowlist: allowlist
        ) else {
            XCTFail("The synthetic normal browser result should pass policy")
            return
        }

        var provenance = result.provenance
        provenance.isBrowserPrivateWindow = true
        result.provenance = provenance
        result.conversationContext.provenance = provenance

        XCTAssertNil(BrainModel.permittedReplyContext(
            from: result, matchingBundleID: nil, allowlist: allowlist, now: Date()
        ))
    }

    func testCachedEncryptedObservationContextRequiresFreshExactTarget() {
        let now = Date()
        let allowlist = TargetAllowlistConfig()
        let observation = ScreenObservation(
            observedAt: now.addingTimeInterval(-3), bundleID: "com.apple.TextEdit",
            appName: "TextEdit", windowID: 42, windowTitle: "Synthetic editor",
            text: "Visible synthetic context for the current editor.", method: .ax, generation: 1
        )
        let target = AutomaticTargetContext(
            bundleID: "com.apple.TextEdit", windowID: 42, windowTitle: "Synthetic editor"
        )

        let context = BrainModel.permittedCachedObservationContext(
            from: observation, matchingTarget: target, allowlist: allowlist, now: now
        )
        XCTAssertEqual(context?.sourceID, observation.id)
        XCTAssertTrue(context?.text.contains(observation.id) == true)
        XCTAssertTrue(context?.text.contains("Visible synthetic context") == true)
        XCTAssertFalse(context?.text.contains(observation.windowTitle) == true)
        XCTAssertNil(BrainModel.permittedCachedObservationContext(
            from: observation,
            matchingTarget: AutomaticTargetContext(bundleID: target.bundleID, windowID: 43),
            allowlist: allowlist, now: now
        ))
        XCTAssertNil(BrainModel.permittedCachedObservationContext(
            from: observation, matchingTarget: target, allowlist: allowlist,
            now: now.addingTimeInterval(21)
        ))
    }

    func testRequestInputsInvalidatePendingAssistantWorkBeforeGeneration() async throws {
        enum Change: CaseIterable, Equatable {
            case context, style, route, effort, fast, knowledge, consent
        }

        for change in Change.allCases {
            let suite = "assistant-request-invalidation-\(UUID().uuidString)"
            let session = AssistantSession(preferences: UserDefaults(suiteName: suite)!)
            defer { session.cancel(); UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            let choice = ModelChoice(channel: .ollama, model: "synthetic-local", title: "Synthetic Local")
            session.availableReplyModels = [choice]
            session.replyRoute = choice.id
            if change == .consent { session.externalKnowledgeAllowed = true }
            var providerStarted = false
            session.replyContextProvider = {
                providerStarted = true
                try await Task.sleep(for: .seconds(2))
                return "Synthetic conversation has enough context to answer safely."
            }
            let editor = AssistantTextView(); editor.session = session; editor.delegate = editor; session.editor = editor
            editor.string = "synthetic draft"; editor.setSelectedRange(NSRange(location: 15, length: 0))

            session.request(.reply)
            for _ in 0..<100 where !providerStarted { await Task.yield() }
            XCTAssertTrue(providerStarted, "The synthetic context provider should start before changing \(change)")

            switch change {
            case .context: session.context = "Updated manual context with sufficient words to answer."
            case .style: session.style = .short
            case .route: session.replyRoute = "ollama:replacement-route"
            case .effort: session.replyEffort = "high"
            case .fast: session.replyFast.toggle()
            case .knowledge: session.useKnowledge.toggle()
            case .consent: session.externalKnowledgeAllowed = false
            }

            try await Task.sleep(for: .milliseconds(30))
            XCTAssertFalse(session.busy, "Changing \(change) must cancel the pending request")
            XCTAssertTrue(session.suggestion.isEmpty, "A stale request must not publish a suggestion after \(change)")
        }
    }

    func testTabAcceptsVisibleWordInAssistantEditor() {
        let session = AssistantSession(preferences: UserDefaults(suiteName: "assistant-tab-" + UUID().uuidString)!)
        let editor = AssistantTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 170))
        editor.session = session; editor.delegate = editor; session.editor = editor
        editor.string = ""; editor.setSelectedRange(NSRange(location: 0, length: 0))
        session.suggestion = "hello world"
        let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                                  context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
                                  isARepeat: false, keyCode: 48)!
        editor.keyDown(with: tab)
        XCTAssertEqual(editor.string, "hello")
        XCTAssertEqual(session.suggestion, " world")
    }

    func testShiftTabAcceptsAllAndEscapeDismissesWithoutInsertion() {
        let suite = "assistant-shift-tab-" + UUID().uuidString
        let preferences = UserDefaults(suiteName:suite)!
        defer { preferences.removePersistentDomain(forName:suite) }
        let session = AssistantSession(preferences:preferences)
        let editor = AssistantTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 170))
        editor.session = session; editor.delegate = editor; session.editor = editor
        editor.string = ""; editor.setSelectedRange(NSRange(location: 0, length: 0))
        session.suggestion = "all words"
        let shiftTab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.shift],
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                                        context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
                                        isARepeat: false, keyCode: 48)!
        editor.keyDown(with: shiftTab)
        XCTAssertEqual(editor.string, "all words")
        XCTAssertTrue(session.suggestion.isEmpty)

        session.suggestion = " not inserted"
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                                      context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                      isARepeat: false, keyCode: 53)!
        editor.keyDown(with: escape)
        XCTAssertEqual(editor.string, "all words")
        XCTAssertTrue(session.suggestion.isEmpty)
    }

    func testPrimaryModelPickersUseOnlineChoicesThenLocalFallback() {
        let local = ModelChoice(channel:.ollama,model:"qwen-local",title:"Qwen local")
        let online = ModelChoice(channel:.codex,model:"gpt-6-luna",title:"GPT-6 Luna")
        XCTAssertEqual(AssistantLab.visiblePrimaryChoices(from:[local,online]).map(\.id),[online.id])
        XCTAssertEqual(AssistantLab.visiblePrimaryChoices(from:[local]).map(\.id),[local.id])
        XCTAssertEqual(AssistantLab.unavailableRouteLabel(selectedID:"claude:gone",choices:[local,online]),
                       "claude:gone · недоступна")
        XCTAssertTrue(AssistantLab.unavailableRouteLabel(selectedID:local.id,choices:[local,online])?.contains("fallback прихований") == true)
    }

    func testAssistantEditorFnGesturesDispatchWithoutCallingModel() async throws {
        let suite = "assistant-fn-" + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = AssistantSession(preferences: prefs)
        let editor = AssistantTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 170))
        editor.session = session; editor.delegate = editor; session.editor = editor
        editor.string = "synthetic"; editor.setSelectedRange(NSRange(location: 9, length: 0))
        session.shortRoute = "missing:fixture"; session.replyRoute = "missing:fixture"
        func event(_ flags: NSEvent.ModifierFlags, _ time: TimeInterval) -> NSEvent {
            NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags,
                             timestamp: time, windowNumber: 0, context: nil,
                             characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 63)!
        }
        let start = ProcessInfo.processInfo.systemUptime
        editor.flagsChanged(with: event([.function], start - 0.08))
        editor.flagsChanged(with: event([], start))
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(session.action, .complete)
        XCTAssertTrue(session.status.contains("недоступна"), session.status)
        let second = ProcessInfo.processInfo.systemUptime
        editor.flagsChanged(with: event([.function], second - 0.26))
        editor.flagsChanged(with: event([], second - 0.18))
        editor.flagsChanged(with: event([.function], second - 0.08))
        editor.flagsChanged(with: event([], second))
        XCTAssertEqual(session.action, .reply)
    }

    func testChangedSelectionAndEscapeCannotInsertStaleSuggestion() {
        let suite="assistant-test-"+UUID().uuidString
        let prefs=UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        let session=AssistantSession(preferences:prefs), editor=AssistantTextView()
        editor.session=session; editor.delegate=editor; session.editor=editor
        editor.string="original"; editor.setSelectedRange(NSRange(location:8,length:0))
        session.suggestion="stale"; session.accept(all:true)
        XCTAssertEqual(editor.string,"original"); XCTAssertTrue(session.suggestion.isEmpty)
        session.suggestion="another"; session.armed=true; session.stop()
        XCTAssertFalse(session.armed); XCTAssertTrue(session.suggestion.isEmpty)
        XCTAssertEqual(editor.string,"original")
        session.style = .formal; session.useKnowledge=false
        session.shortRoute = "ollama:gemma4:e2b-it-qat"
        session.replyRoute = "claude:haiku"; session.externalKnowledgeAllowed = true
        session.shortEffort = "low"; session.replyEffort = "high"; session.shortFast = false; session.replyFast = true
        let reopened=AssistantSession(preferences:prefs)
        XCTAssertEqual(reopened.style,.formal); XCTAssertFalse(reopened.useKnowledge)
        XCTAssertEqual(reopened.replyRoute, "claude:haiku"); XCTAssertFalse(reopened.externalKnowledgeAllowed)
        XCTAssertEqual(reopened.shortRoute, "ollama:gemma4:e2b-it-qat")
        XCTAssertEqual(reopened.shortEffort, "low"); XCTAssertEqual(reopened.replyEffort, "high")
        XCTAssertFalse(reopened.shortFast); XCTAssertTrue(reopened.replyFast)
    }
    func testExternalKnowledgeNeedsSeparateConsent() {
        let cloud = ModelChoice(channel:.claude,model:"haiku",title:"Claude Haiku")
        let local = ModelChoice(channel:.ollama,model:"local-fast",title:"Local Fast")
        XCTAssertFalse(AssistantSession.shouldUseKnowledge(true,replyChoice:cloud,externalAllowed:false))
        XCTAssertTrue(AssistantSession.shouldUseKnowledge(true,replyChoice:cloud,externalAllowed:true))
        XCTAssertTrue(AssistantSession.shouldUseKnowledge(true,replyChoice:nil,externalAllowed:false))
        XCTAssertFalse(AssistantSession.shouldUseKnowledge(false,replyChoice:cloud,externalAllowed:true))
        XCTAssertFalse(AssistantSession.mayUseCachedInternalVisibleContext(replyChoice:cloud, externalAllowed:false))
        XCTAssertFalse(AssistantSession.mayUseCachedInternalVisibleContext(replyChoice:cloud, externalAllowed:true), "Knowledge excerpt consent must not authorize raw prior-window context")
        XCTAssertTrue(AssistantSession.mayUseCachedInternalVisibleContext(replyChoice:local, externalAllowed:false))
    }

    func testProofreadingDictionaryCanonicalizesOnlyGeneratedDraftAndRechecksSecrets() {
        let dictionary = [DictionaryEntry(term: "Kyiv", aliases: ["Kiev"])]
        XCTAssertEqual(
            BrainModel.canonicalizedWritingDraft("We met in Kiev.", dictionary: dictionary),
            "We met in Kyiv."
        )
        XCTAssertNil(BrainModel.canonicalizedWritingDraft(
            "Authorization: Bearer synthetic-secret", dictionary: dictionary
        ))
        XCTAssertNil(BrainModel.canonicalizedWritingDraft("alias", dictionary:[
            DictionaryEntry(term:String(repeating:"x",count:12_001),aliases:["alias"])
        ]))
        XCTAssertNil(BrainModel.canonicalizedWritingDraft("alias", dictionary:[
            DictionaryEntry(term:"e"+String(repeating:"\u{0301}",count:30_000),aliases:["alias"])
        ]))
    }

    func testEnteringAssistantDoesNotAnalyzeUnrelatedRecordOnModelRefresh() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let model=BrainModel(dataRoot:root,startsServices:false,loadModels:{["gemma4:12b-it-qat"]})
        _ = try model.store!.ingest(ImportBatch(records:[MemoryRecord(title:"Fixture",body:"Synthetic",kind:.note,sourcePath:"fixture",sourceID:"1")]))
        model.reload(); await model.refreshModels()
        XCTAssertEqual(model.selectedSection,.assistant); XCTAssertFalse(model.isAnalyzing)
        XCTAssertNil(model.recordWorkspace)
    }
}
