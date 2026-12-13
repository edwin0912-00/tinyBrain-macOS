import XCTest
@testable import TinyBrainCore

final class LiveSpeechReplyContextTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testPrepareProjectsRecentFinalizedSpeechAndExcludesActivePartials() throws {
        let finalized = segment(id: "final-1", text: "Morning everyone.", startMs: 1_250)
        let partial = segment(id: "partial-1", text: "synthetic partial secret", partial: true)
        let packet = try XCTUnwrap(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [finalized], partials: [partial], streaming: true),
            now: now
        ))

        XCTAssertEqual(packet.sessionID, "meeting-1")
        XCTAssertEqual(packet.generation, 4)
        XCTAssertTrue(packet.text.contains("Observation (not an approved decision)."))
        XCTAssertTrue(packet.text.contains("[00:00:01.250] You: Morning everyone."))
        XCTAssertTrue(packet.text.contains("active streaming ASR partial"))
        XCTAssertFalse(packet.text.contains("no partial is active"))
        XCTAssertFalse(packet.text.contains("synthetic partial secret"))
    }

    func testPrepareRequiresActiveMatchingSessionAndFreshFinalizedSpeech() throws {
        let fresh = segment(id: "fresh", text: "Fresh words.")
        let stale = segment(id: "stale", text: "Old words.", receivedAt: now.addingTimeInterval(-120))

        XCTAssertNotNil(LiveSpeechReplyContext.prepare(
            from: snapshot(state: .paused, finalized: [fresh]), now: now
        ))
        XCTAssertNil(LiveSpeechReplyContext.prepare(
            from: snapshot(state: .stopped, finalized: [fresh]), now: now
        ))
        XCTAssertNil(LiveSpeechReplyContext.prepare(
            from: snapshot(sessionID: "  ", finalized: [fresh]), now: now
        ))
        XCTAssertNil(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [], partials: [segment(id: "partial", text: "Only partial", partial: true)]),
            now: now
        ))
        XCTAssertNotNil(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [fresh, stale]), now: now
        ))
        let freshPacket = try XCTUnwrap(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [fresh, stale]), now: now
        ))
        XCTAssertFalse(freshPacket.text.contains("Old words."))
        XCTAssertNil(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [segment(id: "future", text: "Future", receivedAt: now.addingTimeInterval(1))]),
            now: now
        ))
        XCTAssertNil(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [segment(id: "foreign", text: "Foreign", sessionID: "meeting-2")]),
            now: now
        ))
    }

    func testPrepareRejectsInvalidSegmentMetadataAndKnownSecrets() {
        let invalidSegments = [
            segment(id: "negative-start", text: "x", startMs: -1),
            segment(id: "negative-end", text: "x", startMs: 2, endMs: 1),
            segment(id: "negative-revision", text: "x", revision: -1),
            segment(id: "negative-generation", text: "x", generation: -1),
            segment(id: "negative-chunk", text: "x", chunkIndex: -1),
            segment(id: "partial-in-final-list", text: "x", partial: true),
            segment(id: "nonfinite-date", text: "x", receivedAt: Date(timeIntervalSince1970: .infinity))
        ]
        for invalid in invalidSegments {
            XCTAssertNil(LiveSpeechReplyContext.prepare(from: snapshot(finalized: [invalid]), now: now))
        }

        let secret = segment(id: "secret", text: "Authorization: Bearer synthetic-token")
        XCTAssertNil(LiveSpeechReplyContext.prepare(from: snapshot(finalized: [secret]), now: now))
        XCTAssertNil(LiveSpeechReplyContext.prepare(
            from: snapshot(sessionID: nil, generation: -1, finalized: [segment(id: "x", text: "x")]),
            now: now
        ))
    }

    func testPrepareUsesHighestRevisionAndRejectsConflictingSameRevisionContent() throws {
        let previous = segment(id: "revisioned", text: "Previous.", revision: 1)
        let latest = segment(id: "revisioned", text: "Current.", revision: 2)
        let packet = try XCTUnwrap(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [previous, latest, latest]), now: now
        ))
        XCTAssertTrue(packet.text.contains("Current."))
        XCTAssertFalse(packet.text.contains("Previous."))
        XCTAssertEqual(packet.text.components(separatedBy: "Current.").count - 1, 1)

        let conflict = segment(id: "revisioned", text: "Changed.", revision: 2)
        XCTAssertNil(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [latest, conflict]), now: now
        ))
    }

    func testReplayDuplicateDoesNotRefreshStaleSegment() {
        let original = segment(id: "replayed", text: "Old transcript.", receivedAt: now.addingTimeInterval(-130))
        let replay = segment(id: "replayed", text: "Old transcript.", receivedAt: now.addingTimeInterval(-1))

        XCTAssertNil(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [original, replay]), now: now
        ))
        XCTAssertNotNil(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [replay, replay]), now: now
        ))
    }

    func testPrepareKeepsLatestTwentyAndDropsOlderWholeSegmentsToFit() throws {
        let busyMeeting = (0..<25).map { index in
            segment(
                id: "busy-\(index)", text: "utterance-\(index)-end",
                startMs: index * 1_000, endMs: (index + 1) * 1_000
            )
        }
        let busyPacket = try XCTUnwrap(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: busyMeeting), now: now
        ))
        let included = (0..<25).filter { busyPacket.text.contains("utterance-\($0)-end") }
        XCTAssertEqual(included, Array(5..<25))

        let longOlder = segment(id: "older", text: String(repeating: "o", count: 3_000), startMs: 0, endMs: 1_000)
        let middle = segment(id: "middle", text: String(repeating: "m", count: 1_000), startMs: 1_001, endMs: 2_000)
        let newest = segment(id: "newest", text: "Latest words.", startMs: 2_001, endMs: 3_000)
        let fitted = try XCTUnwrap(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [longOlder, middle, newest]), now: now
        ))
        XCTAssertFalse(fitted.text.contains(String(repeating: "o", count: 20)))
        XCTAssertTrue(fitted.text.contains(String(repeating: "m", count: 20)))
        XCTAssertTrue(fitted.text.contains("Latest words."))
        XCTAssertLessThanOrEqual(fitted.text.count, 4_000)
        XCTAssertLessThanOrEqual(fitted.text.utf8.count, 16_000)
    }

    func testPrepareRejectsASingleSegmentOverEitherTextLimit() {
        let tooManyCharacters = segment(id: "large-chars", text: String(repeating: "x", count: 4_000))
        XCTAssertNil(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [tooManyCharacters]), now: now
        ))

        let multibyte = String(repeating: "👨‍👩‍👧‍👦", count: 700)
        XCTAssertLessThan(multibyte.count, 4_000)
        XCTAssertGreaterThan(multibyte.utf8.count, 16_000)
        XCTAssertNil(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [segment(id: "large-bytes", text: multibyte)]), now: now
        ))
    }

    func testIsCurrentAllowsNewIDsButRejectsUsedContentRevisionAndSessionChanges() throws {
        let used = segment(id: "used", text: "initial!", revision: 3)
        let packet = try XCTUnwrap(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [used]), now: now
        ))
        let appended = segment(id: "appended", text: "Another line.", startMs: 3_000, endMs: 4_000)
        XCTAssertTrue(packet.isCurrent(in: snapshot(state: .paused, finalized: [used, appended])))

        let replay = segment(id: "used", text: "initial!", revision: 3, receivedAt: now)
        XCTAssertTrue(packet.isCurrent(in: snapshot(finalized: [used, replay])))

        let changedText = segment(id: "used", text: "updated!", revision: 3)
        XCTAssertFalse(packet.isCurrent(in: snapshot(finalized: [changedText])))
        let changedRevision = segment(id: "used", text: "initial!", revision: 4)
        XCTAssertFalse(packet.isCurrent(in: snapshot(finalized: [changedRevision])))
        let changedLane = segment(id: "used", text: "initial!", revision: 3, lane: "system")
        XCTAssertFalse(packet.isCurrent(in: snapshot(finalized: [changedLane])))
        let changedLanguage = segment(id: "used", text: "initial!", revision: 3, language: "uk")
        XCTAssertFalse(packet.isCurrent(in: snapshot(finalized: [changedLanguage])))
        let changedProvenance = segment(id: "used", text: "initial!", revision: 3, provenance: "tinyVoice.finalizedPass")
        XCTAssertFalse(packet.isCurrent(in: snapshot(finalized: [changedProvenance])))
        let changedTiming = segment(id: "used", text: "initial!", endMs: 2_001, revision: 3)
        XCTAssertFalse(packet.isCurrent(in: snapshot(finalized: [changedTiming])))
        XCTAssertFalse(packet.isCurrent(in: snapshot(finalized: [])))
        XCTAssertFalse(packet.isCurrent(in: snapshot(sessionID: "meeting-2", finalized: [used])))
        XCTAssertFalse(packet.isCurrent(in: snapshot(generation: 5, finalized: [used])))
        XCTAssertFalse(packet.isCurrent(in: snapshot(state: .stopped, finalized: [used])))
    }

    func testFinalizedOnlySnapshotDoesNotClaimStreamingASR() throws {
        let packet = try XCTUnwrap(LiveSpeechReplyContext.prepare(
            from: snapshot(finalized: [segment(id: "batch", text: "Batch result.")], finalizedOnly: true),
            now: now
        ))
        XCTAssertTrue(packet.text.contains("finalized-only read; streaming ASR is not proven"))
        XCTAssertFalse(packet.text.contains("reports streaming ASR active"))
    }

    func testFinalizedSpeechRetainsObservedStreamingStatusAfterPartialFinalizes() async throws {
        let live = LiveSpeechContext()
        await live.beginSession(sessionID: "meeting-1", generation: 4, startedAt: now)
        let partial = segment(id: "partial-final", text: "We should meet tomorrow", partial: true)
        let final = segment(id: "finalized", text: "We should meet tomorrow.")
        let acceptedPartial = await live.receiveSegment(partial)
        let acceptedFinal = await live.receiveSegment(final)
        XCTAssertTrue(acceptedPartial)
        XCTAssertTrue(acceptedFinal)

        let source = await live.snapshot()
        XCTAssertEqual(source.totalPartialsEmitted, 1)
        XCTAssertFalse(source.isStreamingASRActive)
        XCTAssertFalse(source.isReadingFinalizedOnly)

        let packet = try XCTUnwrap(LiveSpeechReplyContext.prepare(from: source, now: now))
        XCTAssertTrue(packet.text.contains("streaming ASR was observed; no partial is active"))
        XCTAssertFalse(packet.text.contains("streaming ASR is not proven"))
    }

    private func snapshot(
        sessionID: String? = "meeting-1",
        generation: Int = 4,
        state: LiveSpeechSessionState = .streaming,
        finalized: [LiveSpeechSegment] = [],
        partials: [LiveSpeechSegment] = [],
        streaming: Bool = false,
        finalizedOnly: Bool = false
    ) -> LiveSpeechSnapshot {
        LiveSpeechSnapshot(
            sessionID: sessionID,
            generation: generation,
            state: state,
            finalizedSegments: finalized,
            activePartials: partials,
            fullTranscript: "",
            lastReceivedAt: nil,
            totalPartialsEmitted: streaming ? 1 : 0,
            totalPartialsRetracted: 0,
            totalFinalizedSegments: finalized.count,
            isStreamingASRActive: streaming,
            isReadingFinalizedOnly: finalizedOnly
        )
    }

    private func segment(
        id: String,
        text: String,
        startMs: Int = 1_000,
        endMs: Int = 2_000,
        sessionID: String = "meeting-1",
        generation: Int = 4,
        revision: Int = 0,
        receivedAt: Date? = nil,
        partial: Bool = false,
        speaker: String = "You",
        lane: String = "mic",
        language: String? = "en-US",
        provenance: String? = "tinyVoice.liveStreaming",
        chunkIndex: Int = 0
    ) -> LiveSpeechSegment {
        LiveSpeechSegment(
            segmentID: id,
            meetingID: sessionID,
            speakerID: speaker,
            startMs: startMs,
            endMs: endMs,
            text: text,
            language: language,
            isPartial: partial,
            lane: lane,
            chunkIndex: chunkIndex,
            generation: generation,
            revision: revision,
            sourceProvenance: provenance,
            receivedAt: receivedAt ?? now.addingTimeInterval(-1)
        )
    }
}
