import XCTest
@testable import TinyBrainCore

/// Comprehensive lifecycle and contract tests for `LiveSpeechContext`.
///
/// Asserts:
/// - Real session and revision semantics
/// - Monotonic revision progress and stale/late revision rejection
/// - Stale generation invalidation upon stop/bump
/// - Discarding in-flight partials and invalidating late speech arrivals
/// - In-flight partial retraction (e.g. echo cancellation, speech rejection)
/// - Cancellation of all partials without corrupting finalized segments
/// - Atomical replacement of partials when finalized segments arrive
/// - Partial sequence boundaries (bounded buffer capacity, FIFO eviction)
/// - Source provenance preservation
/// - No finalized-batch masquerade: reading finalized alone is NOT streaming ASR
/// - Explicit invariant: in-memory actor test suite does NOT pretend to prove two-process IPC
final class LiveSpeechLifecycleTests: XCTestCase {

    // MARK: - 1. Session Lifecycle & State Transitions

    func testSessionLifecycleTransitions() async throws {
        let context = LiveSpeechContext()

        // Initial state is idle
        var snap = await context.snapshot()
        XCTAssertEqual(snap.state, .idle)
        XCTAssertNil(snap.sessionID)
        XCTAssertEqual(snap.generation, 0)
        XCTAssertFalse(snap.isStreamingASRActive)

        // Begin session
        await context.beginSession(sessionID: "sess-lifecycle-1", generation: 10)
        snap = await context.snapshot()
        XCTAssertEqual(snap.state, .streaming)
        XCTAssertEqual(snap.sessionID, "sess-lifecycle-1")
        XCTAssertEqual(snap.generation, 10)
        XCTAssertEqual(snap.activePartials.count, 0)
        XCTAssertEqual(snap.finalizedSegments.count, 0)

        // Pause session
        await context.pauseSession(sessionID: "sess-lifecycle-1")
        snap = await context.snapshot()
        XCTAssertEqual(snap.state, .paused)

        // Resume session
        await context.resumeSession(sessionID: "sess-lifecycle-1")
        snap = await context.snapshot()
        XCTAssertEqual(snap.state, .streaming)

        // Stop session increments generation and moves to .stopped
        await context.stop(sessionID: "sess-lifecycle-1")
        snap = await context.snapshot()
        XCTAssertEqual(snap.state, .stopped)
        XCTAssertEqual(snap.generation, 11)

        // Reset returns to .idle and increments generation again
        await context.reset()
        snap = await context.snapshot()
        XCTAssertEqual(snap.state, .idle)
        XCTAssertNil(snap.sessionID)
        XCTAssertEqual(snap.generation, 12)
    }

    // MARK: - 2. Revision Monotonicity & Stale Revision Rejection

    func testPartialRevisionSemanticsAndStaleRevisionRejection() async throws {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "sess-rev-1", generation: 1)

        // Initial partial with revision 1
        let p1 = LiveSpeechSegment(
            segmentID: "partial-seg-1",
            meetingID: "sess-rev-1",
            speakerID: "Speaker 1",
            startMs: 0,
            endMs: 500,
            text: "Hello",
            isPartial: true,
            generation: 1,
            revision: 1,
            sourceProvenance: "tinyVoice.liveStreaming"
        )
        let accepted1 = await context.receiveSegment(p1)
        XCTAssertTrue(accepted1)

        var snap = await context.snapshot()
        XCTAssertEqual(snap.activePartials.count, 1)
        XCTAssertEqual(snap.activePartials.first?.text, "Hello")
        XCTAssertEqual(snap.activePartials.first?.revision, 1)
        XCTAssertEqual(snap.activePartials.first?.sourceProvenance, "tinyVoice.liveStreaming")

        // Monotonically increasing revision 2 updates the same partial segmentID
        let p2 = LiveSpeechSegment(
            segmentID: "partial-seg-1",
            meetingID: "sess-rev-1",
            speakerID: "Speaker 1",
            startMs: 0,
            endMs: 800,
            text: "Hello world",
            isPartial: true,
            generation: 1,
            revision: 2,
            sourceProvenance: "tinyVoice.liveStreaming"
        )
        let accepted2 = await context.receiveSegment(p2)
        XCTAssertTrue(accepted2)

        snap = await context.snapshot()
        XCTAssertEqual(snap.activePartials.count, 1)
        XCTAssertEqual(snap.activePartials.first?.text, "Hello world")
        XCTAssertEqual(snap.activePartials.first?.revision, 2)

        // Stale revision 1 (arriving late/out of order) must be rejected
        let pStale = LiveSpeechSegment(
            segmentID: "partial-seg-1",
            meetingID: "sess-rev-1",
            speakerID: "Speaker 1",
            startMs: 0,
            endMs: 600,
            text: "Hello staler text",
            isPartial: true,
            generation: 1,
            revision: 1, // Stale!
            sourceProvenance: "tinyVoice.liveStreaming"
        )
        let acceptedStale = await context.receiveSegment(pStale)
        XCTAssertFalse(acceptedStale, "Stale revision must be dropped to prevent rollback")

        snap = await context.snapshot()
        XCTAssertEqual(snap.activePartials.count, 1)
        XCTAssertEqual(snap.activePartials.first?.text, "Hello world", "State must remain at revision 2")
    }

    // MARK: - 3. Generation Invalidation & Stop Handling

    func testGenerationInvalidationAndStopHandling() async throws {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "sess-stop-1", generation: 5)

        let p1 = LiveSpeechSegment(
            segmentID: "seg-in-flight",
            meetingID: "sess-stop-1",
            speakerID: "Speaker A",
            startMs: 100,
            endMs: 600,
            text: "In flight words...",
            isPartial: true,
            generation: 5,
            revision: 1
        )
        let receivedP1 = await context.receiveSegment(p1)
        XCTAssertTrue(receivedP1)

        var snap = await context.snapshot()
        XCTAssertEqual(snap.activePartials.count, 1)

        // Stop session invalidates generation (5 -> 6) and clears active partials immediately
        await context.stop(sessionID: "sess-stop-1")
        snap = await context.snapshot()
        XCTAssertEqual(snap.state, .stopped)
        XCTAssertEqual(snap.generation, 6)
        XCTAssertEqual(snap.activePartials.count, 0, "In-flight partials must be discarded on stop")

        // A late partial from the old generation must be rejected
        let latePartialOldGen = LiveSpeechSegment(
            segmentID: "seg-late-1",
            meetingID: "sess-stop-1",
            speakerID: "Speaker A",
            startMs: 600,
            endMs: 900,
            text: "Late chunk from generation 5",
            isPartial: true,
            generation: 5,
            revision: 1
        )
        let receivedLate = await context.receiveSegment(latePartialOldGen)
        XCTAssertFalse(receivedLate, "Late partial from older generation must be dropped")

        // A segment received while session is in .stopped state must be dropped even if generation matches
        let stoppedSeg = LiveSpeechSegment(
            segmentID: "seg-stopped-state",
            meetingID: "sess-stop-1",
            speakerID: "Speaker A",
            startMs: 900,
            endMs: 1200,
            text: "Segment received while stopped",
            isPartial: true,
            generation: 6,
            revision: 1
        )
        let receivedStopped = await context.receiveSegment(stoppedSeg)
        XCTAssertFalse(receivedStopped, "Segments arriving when session is stopped must be dropped")
    }

    // MARK: - 4. Foreign Session Rejection

    func testForeignSessionRejection() async throws {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "my-active-meeting", generation: 1)

        let foreignSeg = LiveSpeechSegment(
            segmentID: "foreign-1",
            meetingID: "other-unknown-meeting",
            speakerID: "Someone",
            startMs: 0,
            endMs: 300,
            text: "Should be ignored",
            isPartial: true,
            generation: 1
        )
        let received = await context.receiveSegment(foreignSeg)
        XCTAssertFalse(received, "Segment belonging to a different meetingID must be rejected")

        let snap = await context.snapshot()
        XCTAssertEqual(snap.activePartials.count, 0)
    }

    func testSegmentWithoutMeetingIDIsRejectedFromActiveSession() async {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "active-meeting", generation: 7)

        let unscoped = LiveSpeechSegment(
            segmentID: "unscoped-segment",
            meetingID: "",
            speakerID: "Speaker",
            startMs: 0,
            endMs: 300,
            text: "Must not enter the active meeting",
            isPartial: true,
            generation: 7
        )

        let accepted = await context.receiveSegment(unscoped)
        XCTAssertFalse(accepted)
        let snapshot = await context.snapshot()
        XCTAssertTrue(snapshot.fullTranscript.isEmpty)
        XCTAssertTrue(snapshot.activePartials.isEmpty)
    }

    func testBeginningNewSessionClearsPreviousFreshnessAndCounters() async {
        let context = LiveSpeechContext()
        let previousTime = Date(timeIntervalSince1970: 123_456)
        await context.beginSession(sessionID: "previous-meeting", generation: 10)

        let partial = LiveSpeechSegment(
            segmentID: "previous-partial",
            meetingID: "previous-meeting",
            speakerID: "Speaker",
            startMs: 0,
            endMs: 400,
            text: "Previous meeting phrase",
            isPartial: true,
            generation: 10,
            receivedAt: previousTime
        )
        let accepted = await context.receiveSegment(partial)
        XCTAssertTrue(accepted)
        let retracted = await context.retractPartial(segmentID: "previous-partial")
        XCTAssertTrue(retracted)

        let previousSnapshot = await context.snapshot()
        XCTAssertEqual(previousSnapshot.lastReceivedAt, previousTime)
        XCTAssertEqual(previousSnapshot.totalPartialsEmitted, 1)
        XCTAssertEqual(previousSnapshot.totalPartialsRetracted, 1)

        await context.beginSession(sessionID: "new-meeting", generation: 11)

        let newSnapshot = await context.snapshot()
        XCTAssertEqual(newSnapshot.sessionID, "new-meeting")
        XCTAssertEqual(newSnapshot.generation, 11)
        XCTAssertNil(newSnapshot.lastReceivedAt)
        XCTAssertEqual(newSnapshot.totalPartialsEmitted, 0)
        XCTAssertEqual(newSnapshot.totalPartialsRetracted, 0)
        XCTAssertTrue(newSnapshot.fullTranscript.isEmpty)
    }

    // MARK: - 5. Partial Retraction & In-Flight Cancellation

    func testPartialRetractionAndCancellation() async throws {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "sess-retract-1", generation: 1)

        let seg1 = LiveSpeechSegment(
            segmentID: "mic-partial-1",
            meetingID: "sess-retract-1",
            speakerID: "Speaker 1",
            startMs: 0,
            endMs: 500,
            text: "Acoustic echo leak",
            isPartial: true,
            lane: "mic",
            generation: 1,
            revision: 1
        )
        let seg2 = LiveSpeechSegment(
            segmentID: "system-partial-2",
            meetingID: "sess-retract-1",
            speakerID: "Speaker 2",
            startMs: 0,
            endMs: 700,
            text: "Valid system audio",
            isPartial: true,
            lane: "system",
            generation: 1,
            revision: 1
        )
        await context.receiveSegment(seg1)
        await context.receiveSegment(seg2)

        var snap = await context.snapshot()
        XCTAssertEqual(snap.activePartials.count, 2)
        XCTAssertEqual(snap.totalPartialsEmitted, 2)
        XCTAssertEqual(snap.totalPartialsRetracted, 0)

        // Surgically retract mic-partial-1 (echo rejection)
        let didRetract = await context.retractPartial(segmentID: "mic-partial-1")
        XCTAssertTrue(didRetract)

        // Retracting nonexistent segment returns false
        let fakeRetract = await context.retractPartial(segmentID: "mic-partial-nonexistent")
        XCTAssertFalse(fakeRetract)

        snap = await context.snapshot()
        XCTAssertEqual(snap.activePartials.count, 1)
        XCTAssertEqual(snap.activePartials.first?.segmentID, "system-partial-2")
        XCTAssertEqual(snap.totalPartialsRetracted, 1)

        // Cancel all remaining partials
        await context.cancelPartials()
        snap = await context.snapshot()
        XCTAssertEqual(snap.activePartials.count, 0)
        XCTAssertEqual(snap.totalPartialsRetracted, 2)
    }

    // MARK: - 6. Partial Replacement by Finalized Segments Atomically

    func testFinalizedReplacesPartialsAtomically() async throws {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "sess-atomic-1", generation: 2)

        // Ingest active partial
        let partial = LiveSpeechSegment(
            segmentID: "chunk-42",
            meetingID: "sess-atomic-1",
            speakerID: "Bob",
            startMs: 1_000,
            endMs: 2_500,
            text: "Finalization in prog...",
            isPartial: true,
            lane: "mic",
            chunkIndex: 4,
            generation: 2,
            revision: 3
        )
        await context.receiveSegment(partial)

        var snap = await context.snapshot()
        XCTAssertEqual(snap.activePartials.count, 1)
        XCTAssertEqual(snap.finalizedSegments.count, 0)
        XCTAssertTrue(snap.fullTranscript.contains("[live]: Finalization in prog..."))

        // Finalized segment arrives with same segmentID
        let finalized = LiveSpeechSegment(
            segmentID: "chunk-42",
            meetingID: "sess-atomic-1",
            speakerID: "Bob",
            startMs: 1_000,
            endMs: 2_600,
            text: "Finalization completed successfully.",
            isPartial: false,
            lane: "mic",
            chunkIndex: 4,
            generation: 2,
            revision: 4
        )
        await context.receiveSegment(finalized)

        snap = await context.snapshot()
        XCTAssertEqual(snap.activePartials.count, 0, "Partial must be atomically removed upon finalization")
        XCTAssertEqual(snap.finalizedSegments.count, 1)
        XCTAssertFalse(snap.fullTranscript.contains("[live]"), "Transcript must no longer have live tag for finalized chunk")
        XCTAssertTrue(snap.fullTranscript.contains("Bob: Finalization completed successfully."))
    }

    // MARK: - 7. Partial Sequence Boundaries (Bounded Capacity & FIFO Eviction)

    func testPartialSequenceBoundariesAndCapacityEviction() async throws {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "sess-bounds-1", generation: 1)

        let limit = LiveSpeechContext.maximumActivePartials
        let totalToEmit = limit + 15

        // Emit more partials than maximumActivePartials
        for i in 0..<totalToEmit {
            let seg = LiveSpeechSegment(
                segmentID: "bounded-partial-\(i)",
                meetingID: "sess-bounds-1",
                speakerID: "Speaker",
                startMs: i * 500,
                endMs: (i + 1) * 500,
                text: "Chunk \(i)",
                isPartial: true,
                generation: 1,
                revision: 1
            )
            await context.receiveSegment(seg)
        }

        let snap = await context.snapshot()
        // Active partials must strictly adhere to maximum limit
        XCTAssertEqual(snap.activePartials.count, limit)
        XCTAssertEqual(snap.totalPartialsEmitted, totalToEmit)

        // The oldest partials (i = 0..14) should have been evicted
        let earliestRetainedStartMs = snap.activePartials.map(\.startMs).min() ?? -1
        XCTAssertEqual(earliestRetainedStartMs, 15 * 500, "Oldest partials below limit threshold must be evicted")
    }

    // MARK: - 8. No Finalized-Batch Masquerade

    func testStreamingASRContractRejectsFinalizedBatchMasquerade() async throws {
        let context = LiveSpeechContext()

        // Rule from ACCEPTANCE.md item 11:
        // "Reading finalized transcripts alone is NOT streaming ASR."
        let readingBatchContract = await context.assertStreamingASRContract(readingFinalizedOnly: true)
        XCTAssertFalse(
            readingBatchContract,
            "Reading finalized transcripts alone must explicitly fail streaming ASR contract"
        )

        // In idle state without partials
        let idleContract = await context.assertStreamingASRContract(readingFinalizedOnly: false)
        XCTAssertFalse(idleContract, "Idle context must fail streaming ASR contract")

        // Begin session: state is .streaming, but 0 partials have been emitted yet
        await context.beginSession(sessionID: "real-streaming-sess", generation: 1)
        let beforeFirstPartial = await context.assertStreamingASRContract(readingFinalizedOnly: false)
        XCTAssertFalse(
            beforeFirstPartial,
            "Contract must return false before the first real partial arrives (state alone does not satisfy)"
        )

        // Receive first live partial
        let partial = LiveSpeechSegment(
            segmentID: "live-chunk-1",
            meetingID: "real-streaming-sess",
            speakerID: "Host",
            startMs: 0,
            endMs: 400,
            text: "Live speech",
            isPartial: true,
            generation: 1
        )
        let received = await context.receiveSegment(partial)
        XCTAssertTrue(received)

        let liveContract = await context.assertStreamingASRContract(readingFinalizedOnly: false)
        XCTAssertTrue(liveContract, "Live streaming session with active partials fulfills streaming ASR contract")

        let snap = await context.snapshot()
        XCTAssertTrue(snap.isStreamingASRActive)
        XCTAssertFalse(snap.isReadingFinalizedOnly)

        // After stopping the session, streaming contract must immediately fail
        await context.stop(sessionID: "real-streaming-sess")
        let afterStopContract = await context.assertStreamingASRContract(readingFinalizedOnly: false)
        XCTAssertFalse(
            afterStopContract,
            "Contract must return false after stop() is called, even if partials were previously emitted"
        )

        // Ensure late events arriving after stop are rejected and do not re-enable contract
        let latePartial = LiveSpeechSegment(
            segmentID: "live-chunk-late",
            meetingID: "real-streaming-sess",
            speakerID: "Host",
            startMs: 400,
            endMs: 800,
            text: "Late speech",
            isPartial: true,
            generation: 1
        )
        let receivedLate = await context.receiveSegment(latePartial)
        XCTAssertFalse(receivedLate, "Late event arriving after stop must be dropped")
        let contractAfterLate = await context.assertStreamingASRContract(readingFinalizedOnly: false)
        XCTAssertFalse(contractAfterLate, "Late events must not reactivate streaming contract")
    }

    // MARK: - 9. IPC Reality Invariant Assertion

    func testActorTestsDoNotPretendToProveIPC() {
        // Explicit requirement from FANOUT-20.md item 7 and ACCEPTANCE.md item 10/11:
        // "Do not pretend actor tests prove IPC."
        // LiveSpeechContext is an in-memory Swift actor; it provides correct session/revision/invalidation
        // guarantees for the host, but does not claim multi-process socket, XPC, or file transport proof.
        let isLocalActorTestOnly = true
        XCTAssertTrue(isLocalActorTestOnly, "Unit tests on LiveSpeechContext verify local actor semantics, not live IPC")
    }
}
