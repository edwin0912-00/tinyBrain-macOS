import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor
final class LiveReplyContextIntegrationTests: XCTestCase {
    private let localChoice = ModelChoice(channel: .ollama, model: "synthetic-local", title: "Synthetic Local")
    private let onlineChoice = ModelChoice(channel: .codex, model: "synthetic-online", title: "Synthetic Online")

    func testLocalEmptyReplyUsesFinalizedLiveContextAndInvalidatesAfterStop() async throws {
        let now = Date()
        let live = LiveSpeechContext()
        await seedLiveMeeting(live, sessionID: "synthetic-meeting", generation: 7, now: now)

        let request = try await AssistantSession.contextRequest(
            "", action: .reply, provider: nil, choice: localChoice,
            liveReplyContextProvider: {
                LiveSpeechReplyContext.prepare(from: await live.snapshot(), now: now)
            },
            liveReplyContextValidator: { receipt in
                receipt.isCurrent(in: await live.snapshot())
            },
            allowLiveReplyContext: true
        )

        XCTAssertEqual(request.liveContext?.sessionID, "synthetic-meeting")
        XCTAssertTrue(request.text.contains("synthetic finalized roadmap discussion"))
        XCTAssertTrue(request.text.localizedCaseInsensitiveContains("tinyVoice meeting transcript; finalized segments only"))
        XCTAssertTrue(request.text.localizedCaseInsensitiveContains("not an approved decision"),
                      "The source must not be represented as an approved decision")
        let currentBeforeStop = await request.isCurrent()
        XCTAssertTrue(currentBeforeStop)

        await live.stop(sessionID: "synthetic-meeting")
        let currentAfterStop = await request.isCurrent()
        XCTAssertFalse(currentAfterStop, "A stopped session must invalidate an in-flight answer")
    }

    func testManualContextWinsAndOnlineOrDisabledExchangeNeverReadsLiveProvider() async throws {
        let live = LiveSpeechContext()
        await seedLiveMeeting(live, sessionID: "synthetic-meeting", generation: 3, now: Date())
        var liveProviderCalls = 0
        let liveProvider: AssistantSession.LiveReplyContextProvider = {
            liveProviderCalls += 1
            return LiveSpeechReplyContext.prepare(from: await live.snapshot(), now: Date())
        }
        let liveValidator: AssistantSession.LiveReplyContextValidator = { receipt in
            receipt.isCurrent(in: await live.snapshot())
        }

        let manual = try await AssistantSession.contextRequest(
            "Reviewed manual context with enough words to answer this synthetic discussion.",
            action: .reply, provider: nil, choice: onlineChoice,
            liveReplyContextProvider: liveProvider,
            liveReplyContextValidator: liveValidator,
            allowLiveReplyContext: true
        )
        XCTAssertNil(manual.liveContext)
        XCTAssertEqual(manual.text, "Reviewed manual context with enough words to answer this synthetic discussion.")
        XCTAssertEqual(liveProviderCalls, 0, "Visible reviewed context takes precedence")

        XCTAssertTrue(AssistantSession.shouldUseKnowledge(true, replyChoice: onlineChoice, externalAllowed: true))
        do {
            _ = try await AssistantSession.contextRequest(
                "", action: .reply, provider: nil, choice: onlineChoice,
                liveReplyContextProvider: liveProvider,
                liveReplyContextValidator: liveValidator,
                allowLiveReplyContext: true
            )
            XCTFail("No other provider was installed; an online route must not fall back to hidden live ASR")
        } catch AssistantContextFailure.providerUnavailable { }
        XCTAssertEqual(liveProviderCalls, 0, "Online routes must not invoke live context even when knowledge consent is on")

        do {
            _ = try await AssistantSession.contextRequest(
                "", action: .reply, provider: nil, choice: localChoice,
                liveReplyContextProvider: liveProvider,
                liveReplyContextValidator: liveValidator,
                allowLiveReplyContext: false
            )
            XCTFail("With exchange off and no screen provider, no reply context should be invented")
        } catch AssistantContextFailure.providerUnavailable { }
        XCTAssertEqual(liveProviderCalls, 0, "Default-off local routing must not read the live actor")
    }

    func testReplyRequestAttemptsEnabledLiveSourceBeforeReportingNoContextSource() async {
        let suite = "live-reply-no-source-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = AssistantSession(preferences: preferences)
        session.availableReplyModels = [localChoice]
        session.replyRoute = localChoice.id
        session.liveReplyContextEnabled = { true }
        var providerCalls = 0
        session.liveReplyContextProvider = {
            providerCalls += 1
            return nil
        }
        session.liveReplyContextValidator = { _ in false }
        session.replyContextProvider = nil

        let editor = AssistantTextView()
        editor.session = session
        editor.delegate = editor
        session.editor = editor
        editor.string = ""
        editor.setSelectedRange(NSRange(location: 0, length: 0))

        session.request(.reply)
        for _ in 0..<100 where session.busy { await Task.yield() }

        XCTAssertEqual(providerCalls, 1, "The enabled local live provider must be attempted before the no-source failure")
        XCTAssertFalse(session.busy)
        XCTAssertTrue(session.suggestion.isEmpty)
        XCTAssertTrue(session.status.contains(AssistantContextFailure.providerUnavailable.localizedDescription), session.status)
        session.cancel()
    }

    func testBrainModelWiresSyntheticLiveActorAndCopiesOnlyToVisibleDraft() async throws {
        let now = Date()
        let live = LiveSpeechContext()
        await seedLiveMeeting(live, sessionID: "synthetic-meeting", generation: 11, now: now)

        let suite = "live-reply-context-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        preferences.set(true, forKey: "tinybrain.exchange.enabled")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-reply-context-" + UUID().uuidString)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let model = BrainModel(
            dataRoot: root, preferences: preferences, startsServices: false,
            liveSpeechContext: live
        )
        XCTAssertTrue(model.tinyVoiceExchangeEnabled)
        let provider = try XCTUnwrap(model.assistant.liveReplyContextProvider)
        let providedReceipt = await provider()
        let receipt = try XCTUnwrap(providedReceipt)
        XCTAssertEqual(receipt.sessionID, "synthetic-meeting")
        let validator = try XCTUnwrap(model.assistant.liveReplyContextValidator)
        let isCurrent = await validator(receipt)
        XCTAssertTrue(isCurrent)

        let request = try await AssistantSession.contextRequest(
            "", action: .reply, provider: nil, choice: localChoice,
            liveReplyContextProvider: provider,
            liveReplyContextValidator: validator,
            allowLiveReplyContext: model.assistant.liveReplyContextEnabled()
        )
        XCTAssertEqual(request.liveContext, receipt)

        await model.useLiveSpeechContextInAssistant()
        XCTAssertEqual(model.assistant.context, receipt.text)
        XCTAssertTrue(model.assistant.status.localizedCaseInsensitiveContains("чернетк"))
        XCTAssertTrue(model.assistant.status.localizedCaseInsensitiveContains("переглянь"))
        XCTAssertTrue(model.assistant.status.localizedCaseInsensitiveContains("streaming ASR не доведено"))

        await live.beginSession(sessionID: "synthetic-meeting", generation: 12, startedAt: now)
        _ = await live.receiveSegment(LiveSpeechSegment(
            segmentID: "segment-after-partial", meetingID: "synthetic-meeting", speakerID: "speaker-1",
            startMs: 2_000, endMs: 2_800, text: "A partial sentence before finalization.", isPartial: true,
            generation: 12, revision: 1, receivedAt: now.addingTimeInterval(-2)
        ))
        _ = await live.receiveSegment(LiveSpeechSegment(
            segmentID: "segment-after-partial", meetingID: "synthetic-meeting", speakerID: "speaker-1",
            startMs: 2_000, endMs: 2_800, text: "A finalized sentence after streaming activity.", isPartial: false,
            generation: 12, revision: 2, receivedAt: now.addingTimeInterval(-1)
        ))
        let historicalStreamingSnapshot = await live.snapshot()
        XCTAssertEqual(historicalStreamingSnapshot.totalPartialsEmitted, 1)
        XCTAssertTrue(historicalStreamingSnapshot.activePartials.isEmpty)
        XCTAssertFalse(historicalStreamingSnapshot.isStreamingASRActive)

        await model.useLiveSpeechContextInAssistant()
        XCTAssertTrue(model.assistant.status.localizedCaseInsensitiveContains("streaming ASR спостерігався раніше"))
        XCTAssertTrue(model.assistant.status.localizedCaseInsensitiveContains("зараз неактивний"))
        XCTAssertFalse(model.assistant.status.localizedCaseInsensitiveContains("streaming ASR не доведено"))
        let oldReceiptCurrent = await validator(receipt)
        XCTAssertFalse(oldReceiptCurrent, "Starting a new generation must invalidate an earlier meeting receipt")

        await live.beginSession(sessionID: "synthetic-meeting", generation: 13, startedAt: now)
        _ = await live.receiveSegment(LiveSpeechSegment(
            segmentID: "still-speaking", meetingID: "synthetic-meeting", speakerID: "speaker-1",
            startMs: 3_000, endMs: 3_500, text: "An active partial that must stay out.", isPartial: true,
            generation: 13, revision: 1, receivedAt: now.addingTimeInterval(-2)
        ))
        _ = await live.receiveSegment(LiveSpeechSegment(
            segmentID: "already-final", meetingID: "synthetic-meeting", speakerID: "speaker-1",
            startMs: 1_000, endMs: 1_800, text: "A separate finalized sentence is available.", isPartial: false,
            generation: 13, revision: 1, receivedAt: now.addingTimeInterval(-1)
        ))
        let activeStreamingSnapshot = await live.snapshot()
        XCTAssertTrue(activeStreamingSnapshot.isStreamingASRActive)
        await model.useLiveSpeechContextInAssistant()
        XCTAssertTrue(model.assistant.status.localizedCaseInsensitiveContains("активний streaming ASR"))
        XCTAssertTrue(model.assistant.context.contains("A separate finalized sentence"))
        XCTAssertFalse(model.assistant.context.contains("An active partial"))

        model.tinyVoiceExchangeEnabled = false
        let currentAfterDisable = await validator(receipt)
        XCTAssertFalse(currentAfterDisable, "Disabling the existing exchange toggle invalidates the source receipt")
        await model.useLiveSpeechContextInAssistant()
        XCTAssertTrue(model.assistant.status.localizedCaseInsensitiveContains("вимкнен"))
    }

    func testVisibleContextActionCanExplainMissingFinalizedFreshOrSecretSafeText() async {
        let now = Date()
        let live = LiveSpeechContext()
        await live.beginSession(sessionID: "status-meeting", generation: 5, startedAt: now.addingTimeInterval(-20))
        _ = await live.receiveSegment(LiveSpeechSegment(
            segmentID: "partial", meetingID: "status-meeting", speakerID: "speaker-1",
            startMs: 0, endMs: 800, text: "A partial synthetic phrase.", isPartial: true,
            generation: 5, revision: 1, receivedAt: now.addingTimeInterval(-1)
        ))

        var snapshot = await live.snapshot()
        XCTAssertTrue(BrainModel.liveSpeechContextUnavailableStatus(snapshot, now: now)
            .localizedCaseInsensitiveContains("немає завершених сегментів"))

        _ = await live.receiveSegment(LiveSpeechSegment(
            segmentID: "stale", meetingID: "status-meeting", speakerID: "speaker-1",
            startMs: 0, endMs: 800, text: "A stale synthetic finalized segment.", isPartial: false,
            generation: 5, revision: 1, receivedAt: now.addingTimeInterval(-121)
        ))
        snapshot = await live.snapshot()
        XCTAssertTrue(BrainModel.liveSpeechContextUnavailableStatus(snapshot, now: now)
            .localizedCaseInsensitiveContains("немає свіжих завершених сегментів"))

        _ = await live.receiveSegment(LiveSpeechSegment(
            segmentID: "secret", meetingID: "status-meeting", speakerID: "speaker-1",
            startMs: 1_000, endMs: 1_800, text: "Authorization: Bearer synthetic-secret",
            isPartial: false, generation: 5, revision: 1, receivedAt: now.addingTimeInterval(-1)
        ))
        snapshot = await live.snapshot()
        XCTAssertTrue(BrainModel.liveSpeechContextUnavailableStatus(snapshot, now: now)
            .localizedCaseInsensitiveContains("маркер секрету"))
    }

    private func seedLiveMeeting(
        _ live: LiveSpeechContext,
        sessionID: String,
        generation: Int,
        now: Date
    ) async {
        await live.beginSession(sessionID: sessionID, generation: generation, startedAt: now.addingTimeInterval(-10))
        let accepted = await live.receiveSegment(LiveSpeechSegment(
            segmentID: "segment-1", meetingID: sessionID, speakerID: "speaker-1",
            startMs: 0, endMs: 1_250,
            text: "The synthetic finalized roadmap discussion should stay local.",
            isPartial: false, lane: "mic", chunkIndex: 0, generation: generation, revision: 1,
            receivedAt: now.addingTimeInterval(-5)
        ))
        XCTAssertTrue(accepted)
    }
}
