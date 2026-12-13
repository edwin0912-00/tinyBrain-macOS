import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor
final class TwoModelRoutingTests: XCTestCase {
    func testOfflineFallbackHasNoSecondModelCallbackForExplicitFn() async {
        let preferences = UserDefaults(suiteName: "tinybrain-local-fn-" + UUID().uuidString)!
        let model = makeModel(preferences)
        let local = ModelChoice(channel: .ollama, model: "local-fast", title: "local-fast")
        model.channelInventory = .init(choices: [local], claudeStatus: "offline", codexStatus: "offline")
        model.assistant.shortRoute = local.id

        XCTAssertNotNil(model.autocomplete.automaticPropose)
        let result = await model.autocomplete.propose?("Synthetic complete phrase", "")
        XCTAssertNil(result)
    }

    func testExplicitLocalPreviewUsesSelectedFastRouteAndRequiresThatRoute() async {
        let suite = "tinybrain-explicit-local-route-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-explicit-local-route-" + UUID().uuidString)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false)
        model.models = ["passive-preview-model", "selected-fast-model"]
        model.selectedModel = "passive-preview-model"
        let local = ModelChoice(channel: .ollama, model: "selected-fast-model", title: "Selected fast")
        model.channelInventory = .init(choices: [local], claudeStatus: "offline", codexStatus: "offline")
        model.assistant.shortRoute = local.id

        XCTAssertEqual(model.previewModel, "passive-preview-model")
        XCTAssertEqual(model.explicitLocalCompletionModel(), "selected-fast-model")
        XCTAssertNotNil(model.autocomplete.explicitLocalPropose)
        let target = AutomaticTargetContext(bundleID: "com.apple.TextEdit", windowID: 42)
        let localRouteExternal = await model.autocomplete.explicitExternalPropose?(
            "A long synthetic sentence that must not dispatch online", "", target
        )
        XCTAssertNil(localRouteExternal, "A local fast route must not invoke the explicit online callback")
        let noModelCall = await model.autocomplete.explicitLocalPropose?("", "", target)
        XCTAssertNil(noModelCall, "An empty prefix returns before invoking a model")
        model.dictionaryEntries = [DictionaryEntry(term: "tinyVoice", aliases: ["tiny voice"])]
        let canonical = await model.autocomplete.explicitLocalPropose?("Open tiny voice", "", target)
        XCTAssertEqual(canonical?.text, "tinyVoice", "The explicit callback keeps dictionary output canonical without a model call")

        let online = ModelChoice(channel: .codex, model: "gpt-6-luna", title: "Online", effectiveModel: "gpt-6-luna")
        model.channelInventory = .init(choices: [online], claudeStatus: "offline", codexStatus: "ready")
        model.assistant.shortRoute = online.id
        XCTAssertEqual(model.explicitLocalCompletionModel(), "passive-preview-model")
        XCTAssertNotNil(model.autocomplete.explicitExternalPropose)
        let disallowedTarget = AutomaticTargetContext(bundleID: "com.example.unlisted", windowID: 42)
        let disallowedExternal = await model.autocomplete.explicitExternalPropose?(
            "A long synthetic sentence that must not dispatch online", "", disallowedTarget
        )
        XCTAssertNil(disallowedExternal, "The explicit online callback must require an allowlisted exact target")
        model.models = []
        XCTAssertNil(model.previewModel)
        let deterministicWithoutModel = await model.autocomplete.explicitLocalPropose?("Open tiny voice", "", target)
        XCTAssertEqual(deterministicWithoutModel?.text, "tinyVoice")

        model.assistant.shortRoute = "codex:missing-route"
        XCTAssertNil(model.explicitLocalCompletionModel())
        let missingRouteExternal = await model.autocomplete.explicitExternalPropose?(
            "A long synthetic sentence that must not fall back", "", target
        )
        XCTAssertNil(missingRouteExternal, "A missing online route must not be silently replaced with another online call")
        let missingRoute = await model.autocomplete.explicitLocalPropose?(
            "A long synthetic sentence that must not dispatch locally", "", target
        )
        XCTAssertNil(missingRoute, "An unavailable fast route must not fall back to the passive local model")
    }

    private func makeModel(_ preferences: UserDefaults) -> BrainModel {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-two-routes-\(UUID().uuidString)")
        return BrainModel(dataRoot: root, preferences: preferences, startsServices: false)
    }

    private var choices: [ModelChoice] {
        [
            ModelChoice(channel: .ollama, model: "local-fast", title: "local-fast"),
            ModelChoice(channel: .ollama, model: "local-brain", title: "local-brain"),
            ModelChoice(channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna", effectiveModel: "gpt-6-luna"),
            ModelChoice(channel: .claude, model: "opus", title: "Claude Opus 5.5", effectiveModel: "claude-opus-5-5")
        ]
    }

    func testSavedLocalRoutesMoveToOnlineFastAndSmartWhenDiscovered() {
        let suite = "tinybrain-two-routes-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set("ollama:local-fast", forKey: "assistant.shortRoute")
        preferences.set("ollama:local-brain", forKey: "assistant.replyRoute")
        let model = makeModel(preferences)
        model.models = ["local-fast", "local-brain"]
        model.channelInventory = .init(choices: choices, claudeStatus: "ready", codexStatus: "ready")

        model.applyPreferredRoutes()

        XCTAssertEqual(model.assistant.shortRoute, "codex:gpt-6-luna")
        XCTAssertEqual(model.assistant.replyRoute, "claude:opus")
        XCTAssertEqual(model.fastChoice?.id, "codex:gpt-6-luna")
        XCTAssertEqual(model.smartChoice?.id, "claude:opus")
    }

    func testCodexContextUsesSameSmartRouteAsEverywhereElse() {
        let suite = "tinybrain-two-routes-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = makeModel(preferences)
        model.assistant.replyRoute = "claude:opus"
        model.assistant.codexRoute = "codex:gpt-6-luna" // legacy setting must not override smart route

        XCTAssertEqual(model.replyRoute(for: "com.openai.codex"), "claude:opus")
        XCTAssertEqual(model.replyRoute(for: "com.apple.mail"), "claude:opus")
    }

    func testUnavailableSavedOnlineFastRouteDoesNotSilentlyUseLocalModel() async {
        let suite = "tinybrain-two-routes-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = makeModel(preferences)
        model.models = ["local-fast"]
        model.channelInventory = .init(choices: choices, claudeStatus: "ready", codexStatus: "ready")
        model.assistant.shortRoute = "codex:missing-model"
        model.applyPreferredRoutes()

        XCTAssertNil(model.fastChoice)
        let result = await model.contextualSuggestion(.complete, before: "A synthetic sentence", after: "")
        XCTAssertNil(result)
        XCTAssertTrue(model.autocomplete.status.contains("недоступна"))
    }

    func testOpeningMeetingNeverDispatchesSelectedOnlineBrainWithoutReview() throws {
        let suite = "tinybrain-two-routes-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = makeModel(preferences)
        let record = MemoryRecord(
            id: "meeting-two-routes", title: "Synthetic meeting",
            body: "We agreed to review the roadmap next week.", kind: .meeting,
            sourcePath: "/synthetic/segments.jsonl", sourceID: "meeting-two-routes"
        )
        _ = try XCTUnwrap(model.store).ingest(ImportBatch(records: [record]))
        model.reload()
        model.selectedID = record.id
        model.channelInventory = .init(choices: choices, claudeStatus: "ready", codexStatus: "ready")
        model.assistant.replyRoute = "claude:opus"

        model.processSelectedRecord()
        XCTAssertFalse(model.isAnalyzing)
        XCTAssertNil(model.pendingAnalysisReview)

        model.processSelectedRecord(force: true)
        XCTAssertFalse(model.isAnalyzing)
        XCTAssertEqual(model.pendingAnalysisReview?.recordID, record.id)
        XCTAssertEqual(model.pendingAnalysisReview?.choice.id, "claude:opus")
    }

    func testChangedMeetingCannotUsePreviouslyApprovedOnlineAnalysis() throws {
        let suite = "tinybrain-two-routes-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = makeModel(preferences)
        var record = MemoryRecord(
            id: "meeting-change", title: "Synthetic meeting",
            body: "We agreed to review the roadmap next week.", kind: .meeting,
            sourcePath: "/synthetic/segments.jsonl", sourceID: "meeting-change"
        )
        _ = try XCTUnwrap(model.store).ingest(ImportBatch(records: [record]))
        model.reload()
        model.selectedID = record.id
        model.channelInventory = .init(choices: choices, claudeStatus: "ready", codexStatus: "ready")
        model.assistant.replyRoute = "claude:opus"
        model.processSelectedRecord(force: true)
        XCTAssertNotNil(model.pendingAnalysisReview)

        record.body = "The agenda changed; no decision was reached."
        _ = try XCTUnwrap(model.store).ingest(ImportBatch(records: [record]))
        model.reload()
        XCTAssertNil(model.confirmRemoteAnalysis())
        XCTAssertFalse(model.isAnalyzing)
        XCTAssertNotNil(model.analysisReviewError)
    }

    func testOnlineDiscussionNeedsConsentAndKeepsBlockedDraft() throws {
        let suite = "tinybrain-two-routes-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = makeModel(preferences)
        let record = MemoryRecord(
            id: "discussion-consent", title: "Synthetic meeting",
            body: "We discussed the next release.", kind: .meeting,
            sourcePath: "/synthetic/segments.jsonl", sourceID: "discussion-consent"
        )
        _ = try XCTUnwrap(model.store).ingest(ImportBatch(records: [record]))
        model.reload()
        model.selectedID = record.id
        model.channelInventory = .init(choices: choices, claudeStatus: "ready", codexStatus: "ready")
        model.assistant.replyRoute = "claude:opus"
        model.processSelectedRecord()
        model.discussionInput = "What did we discuss?"

        model.sendDiscussion()
        XCTAssertEqual(model.discussionInput, "What did we discuss?")
        XCTAssertTrue(model.discussionMessages.isEmpty)
        XCTAssertNotNil(model.discussionError)

        model.assistant.externalKnowledgeAllowed = true
        model.discussionInput = "Authorization: Bearer synthetic-token"
        model.sendDiscussion()
        XCTAssertEqual(model.discussionInput, "Authorization: Bearer synthetic-token")
        XCTAssertTrue(model.discussionMessages.isEmpty)
        XCTAssertNotNil(model.discussionError)
    }

    func testFullWritingRewriteNeedsCurrentDestinationReviewBeforeOnlineCall() {
        let suite = "tinybrain-two-routes-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = makeModel(preferences)
        model.channelInventory = .init(choices: choices, claudeStatus: "ready", codexStatus: "ready")
        model.assistant.shortRoute = "codex:gpt-6-luna"
        model.writingText = "A synthetic draft to proofread."

        model.rewriteWriting()
        XCTAssertEqual(model.pendingWritingReview?.choice.id, "codex:gpt-6-luna")
        XCTAssertFalse(model.isWritingBusy)
        XCTAssertTrue(model.draftText.isEmpty)

        model.writingText = "The user changed the draft after review."
        XCTAssertNil(model.confirmWritingRewrite())
        XCTAssertFalse(model.isWritingBusy)
        XCTAssertNotNil(model.writingReviewError)
    }

    func testSecretInFullWritingDraftCannotReachOnlineReview() {
        let suite = "tinybrain-two-routes-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = makeModel(preferences)
        model.channelInventory = .init(choices: choices, claudeStatus: "ready", codexStatus: "ready")
        model.assistant.shortRoute = "codex:gpt-6-luna"
        model.writingText = "Authorization: Bearer synthetic-token"

        model.rewriteWriting()
        XCTAssertNil(model.pendingWritingReview)
        XCTAssertFalse(model.isWritingBusy)
        XCTAssertNotNil(model.writingReviewError)
    }

    func testChangingSmartRouteDiscardsOldWritingReply() {
        let suite = "tinybrain-two-routes-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = makeModel(preferences)
        model.channelInventory = .init(choices: choices, claudeStatus: "ready", codexStatus: "ready")
        model.assistant.replyRoute = "codex:gpt-6-luna"
        model.writingSuggestion = "Draft from the old route"

        model.selectSmartRoute("claude:opus")

        XCTAssertEqual(model.assistant.replyRoute, "claude:opus")
        XCTAssertTrue(model.writingSuggestion.isEmpty)
        XCTAssertFalse(model.isWritingBusy)
    }

    func testExistingLocalBriefDoesNotReanalyzeJustBecauseRouteIDsWereUnified() throws {
        let suite = "tinybrain-two-routes-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = makeModel(preferences)
        let record = MemoryRecord(
            id: "legacy-brief", title: "Synthetic meeting", body: "We reviewed the roadmap.",
            kind: .meeting, sourcePath: "/synthetic/segments.jsonl", sourceID: "legacy-brief"
        )
        let store = try XCTUnwrap(model.store)
        _ = try store.ingest(ImportBatch(records: [record]))
        let hash = MemoryRecord.digest(record.body)
        let brief = ProcessedBrief(sourceHash: hash, title: "Reviewed roadmap", summary: "Reviewed roadmap.",
                                   model: "local-brain", isComplete: true, processedChunks: 1, totalChunks: 1)
        try store.saveWorkspace(RecordWorkspace(recordID: record.id, sourceHash: hash, brief: brief), for: record)
        model.reload()
        model.selectedID = record.id
        model.channelInventory = .init(
            choices: [ModelChoice(channel: .ollama, model: "local-brain", title: "local-brain")],
            claudeStatus: "unavailable", codexStatus: "unavailable"
        )
        model.assistant.replyRoute = "ollama:local-brain"

        model.processSelectedRecord()

        XCTAssertFalse(model.isAnalyzing)
        XCTAssertEqual(model.brief?.summary, "Reviewed roadmap.")
    }

    func testStaleSavedLocalModelUsesAvailableInternalPreviewFallback() {
        let suite = "tinybrain-two-routes-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = makeModel(preferences)
        model.selectedModel = "uninstalled-preview-model"
        model.models = ["installed-preview-model"]

        XCTAssertEqual(model.previewModel, "installed-preview-model")
        model.models = []
        XCTAssertNil(model.previewModel)
    }
}
