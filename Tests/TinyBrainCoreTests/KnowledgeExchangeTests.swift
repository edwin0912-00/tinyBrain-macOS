import Foundation
import XCTest
@testable import TinyBrainCore

final class KnowledgeExchangeTests: XCTestCase {

    // MARK: - 1. Schema Versioning & Bounding Guards

    func testExchangeSchemaVersioningAndBoundaries() throws {
        XCTAssertEqual(KnowledgeExchangeSchema.version, 1)

        let journal = KnowledgeExchangeJournal()

        // 1. Unsupported schema version must be rejected
        let invalidEnvelope = KnowledgeExchangeEnvelope(
            schemaVersion: 99,
            originApp: "tinyBrain",
            transactions: []
        )
        XCTAssertThrowsError(try journal.validate(envelope: invalidEnvelope)) { error in
            guard case KnowledgeExchangeError.unsupportedSchemaVersion(let actual, let expected) = error else {
                return XCTFail("Expected unsupportedSchemaVersion error, got \(error)")
            }
            XCTAssertEqual(actual, 99)
            XCTAssertEqual(expected, 1)
        }

        // 2. Batch size exceeding maximum must be rejected
        var excessiveTransactions: [KnowledgeExchangeTransaction] = []
        for i in 0...(KnowledgeExchangeSchema.maximumBatchSize + 5) {
            excessiveTransactions.append(KnowledgeExchangeTransaction(
                idempotencyKey: "batch-overflow-\(i)",
                mutation: .deleteClaim(DeleteClaimPayload(claimID: "c-\(i)"))
            ))
        }
        let overflowEnvelope = KnowledgeExchangeEnvelope(
            originApp: "tinyBrain",
            transactions: excessiveTransactions
        )
        XCTAssertThrowsError(try journal.validate(envelope: overflowEnvelope)) { error in
            guard case KnowledgeExchangeError.batchTooLarge(let actual, let max) = error else {
                return XCTFail("Expected batchTooLarge error, got \(error)")
            }
            XCTAssertGreaterThan(actual, max)
        }

        // 3. Oversized text in claim must be rejected
        let hugeText = String(repeating: "A", count: KnowledgeExchangeSchema.maximumTextLength + 100)
        let hugeEnvelope = KnowledgeExchangeEnvelope(
            originApp: "tinyBrain",
            transactions: [
                KnowledgeExchangeTransaction(
                    idempotencyKey: "huge-text",
                    mutation: .proposeClaim(ProposeClaimPayload(
                        text: hugeText,
                        segmentIDs: ["seg-1"]
                    ))
                )
            ]
        )
        XCTAssertThrowsError(try journal.validate(envelope: hugeEnvelope)) { error in
            guard case KnowledgeExchangeError.validationFailed = error else {
                return XCTFail("Expected validationFailed for oversized text, got \(error)")
            }
        }

        // 4. Envelope serialization roundtrip and payload size bounds
        let validEnvelope = KnowledgeExchangeEnvelope(
            originApp: "tinyBrain",
            transactions: [
                KnowledgeExchangeTransaction(
                    idempotencyKey: "valid-tx-1",
                    mutation: .deleteClaim(DeleteClaimPayload(claimID: "c-1"))
                )
            ]
        )
        let data = try KnowledgeExchangeSerializer.encode(envelope: validEnvelope)
        XCTAssertLessThan(data.count, KnowledgeExchangeSchema.maximumPayloadBytes)
        let decoded = try KnowledgeExchangeSerializer.decode(data: data)
        XCTAssertEqual(decoded.transactions.count, 1)
        XCTAssertEqual(decoded.originApp, "tinyBrain")
    }

    // MARK: - 2. Explicit Claim Lifecycle: Propose, Confirm, Reject

    func testExplicitClaimLifecycleProposeConfirmReject() throws {
        let store = InMemoryKnowledgeExchangeStore()
        let gateway = TinyVoiceCompanionGateway(storeBackend: store)

        // 1. Propose claim without citations must be rejected
        let noCitationsTx = KnowledgeExchangeTransaction(
            idempotencyKey: "propose-no-citations",
            mutation: .proposeClaim(ProposeClaimPayload(
                claimID: "claim-empty",
                text: "An assertion without evidence",
                segmentIDs: [],
                chunkIDs: []
            ))
        )
        let noCitationsAck = gateway.dispatch(transaction: noCitationsTx)
        XCTAssertEqual(noCitationsAck.status, .validationRejected)
        XCTAssertNil(try store.claim(id: "claim-empty"))

        // 2. Propose claim with citations succeeds in .proposed status
        let proposeTx = KnowledgeExchangeTransaction(
            idempotencyKey: "propose-valid-claim",
            mutation: .proposeClaim(ProposeClaimPayload(
                claimID: "claim-101",
                text: "The release is scheduled for Friday",
                meetingID: "meeting-1",
                segmentIDs: ["seg-42"],
                speakerID: "speaker-1",
                confidence: 0.95
            ))
        )
        let proposeAck = gateway.dispatch(transaction: proposeTx)
        XCTAssertEqual(proposeAck.status, .applied)
        XCTAssertEqual(proposeAck.affectedRecordIDs, ["claim-101"])

        let storedClaim = try XCTUnwrap(store.claim(id: "claim-101"))
        XCTAssertEqual(storedClaim.status, KnowledgeClaimStatus.proposed.rawValue)
        XCTAssertEqual(storedClaim.citations.count, 1)
        XCTAssertEqual(storedClaim.citations.first?.kind, .segment)

        // 3. Confirm proposed claim
        let confirmTx = KnowledgeExchangeTransaction(
            idempotencyKey: "confirm-claim-101",
            mutation: .confirmClaim(ConfirmClaimPayload(claimID: "claim-101"))
        )
        let confirmAck = gateway.dispatch(transaction: confirmTx)
        XCTAssertEqual(confirmAck.status, .applied)

        let confirmedClaim = try XCTUnwrap(store.claim(id: "claim-101"))
        XCTAssertEqual(confirmedClaim.status, KnowledgeClaimStatus.confirmed.rawValue)

        // 4. Rejecting an already confirmed claim must be conflict-rejected
        let invalidRejectTx = KnowledgeExchangeTransaction(
            idempotencyKey: "reject-already-confirmed",
            mutation: .rejectClaim(RejectClaimPayload(claimID: "claim-101"))
        )
        let invalidRejectAck = gateway.dispatch(transaction: invalidRejectTx)
        XCTAssertEqual(invalidRejectAck.status, .conflictRejected)
        XCTAssertTrue(invalidRejectAck.detail?.contains("cannot reject") == true)

        // 5. Propose a second claim and reject it
        _ = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "propose-claim-102",
            mutation: .proposeClaim(ProposeClaimPayload(
                claimID: "claim-102",
                text: "Incorrect statement",
                chunkIDs: ["chunk-7"]
            ))
        ))
        let rejectAck = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "reject-claim-102",
            mutation: .rejectClaim(RejectClaimPayload(claimID: "claim-102"))
        ))
        XCTAssertEqual(rejectAck.status, .applied)
        let rejectedClaim = try XCTUnwrap(store.claim(id: "claim-102"))
        XCTAssertEqual(rejectedClaim.status, KnowledgeClaimStatus.rejected.rawValue)

        // 6. Confirming an already rejected claim must be conflict-rejected
        let invalidConfirmAck = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "confirm-rejected-claim",
            mutation: .confirmClaim(ConfirmClaimPayload(claimID: "claim-102"))
        ))
        XCTAssertEqual(invalidConfirmAck.status, .conflictRejected)
    }

    // MARK: - 3. Supersede Claim Returns Old and New Records

    func testSupersedeClaimMaintainsBilateralLinkAndReturnsOldAndNewRecords() throws {
        let store = InMemoryKnowledgeExchangeStore()
        let gateway = TinyVoiceCompanionGateway(storeBackend: store)

        // Propose original claim
        _ = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "propose-original",
            mutation: .proposeClaim(ProposeClaimPayload(
                claimID: "claim-original",
                text: "Alpha release is on October 1st",
                segmentIDs: ["seg-10"]
            ))
        ))

        // Confirm original claim
        _ = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "confirm-original",
            mutation: .confirmClaim(ConfirmClaimPayload(claimID: "claim-original"))
        ))

        // Supersede original claim with new claim
        let supersedeTx = KnowledgeExchangeTransaction(
            idempotencyKey: "supersede-original",
            mutation: .supersedeClaim(SupersedeClaimPayload(
                oldClaimID: "claim-original",
                newClaimID: "claim-v2",
                newText: "Alpha release is postponed to October 15th",
                segmentIDs: ["seg-10", "seg-11"],
                confidence: 0.98
            ))
        )
        let supersedeAck = gateway.dispatch(transaction: supersedeTx)
        XCTAssertEqual(supersedeAck.status, .applied)
        XCTAssertEqual(Set(supersedeAck.affectedRecordIDs), ["claim-original", "claim-v2"])

        // Verify bilateral link and returned old/new pair in ack
        let pair = try XCTUnwrap(supersedeAck.supersededPair)
        XCTAssertEqual(pair.oldClaimID, "claim-original")
        XCTAssertEqual(pair.oldStatus, .superseded)
        XCTAssertEqual(pair.newClaimID, "claim-v2")
        XCTAssertEqual(pair.newStatus, .proposed)
        XCTAssertEqual(pair.supersedesID, "claim-original")
        XCTAssertEqual(pair.newText, "Alpha release is postponed to October 15th")

        // Verify storage state
        let storedOld = try XCTUnwrap(store.claim(id: "claim-original"))
        XCTAssertEqual(storedOld.status, KnowledgeClaimStatus.superseded.rawValue)
        XCTAssertTrue(storedOld.relatedIDs.contains("claim:claim-v2"))

        let storedNew = try XCTUnwrap(store.claim(id: "claim-v2"))
        XCTAssertEqual(storedNew.status, KnowledgeClaimStatus.proposed.rawValue)
        XCTAssertEqual(storedNew.relatedIDs, ["claim:claim-original"])
        XCTAssertEqual(storedNew.citations.count, 2)

        // Attempting to supersede a non-existent claim is conflict-rejected
        let ghostSupersedeAck = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "supersede-ghost",
            mutation: .supersedeClaim(SupersedeClaimPayload(
                oldClaimID: "non-existent-claim",
                newClaimID: "claim-v3",
                newText: "Irrelevant"
            ))
        ))
        XCTAssertEqual(ghostSupersedeAck.status, .conflictRejected)
    }

    // MARK: - 4. Idempotency Deduplication via Journal

    func testIdempotencyDeduplicationViaJournal() throws {
        let store = InMemoryKnowledgeExchangeStore()
        let gateway = TinyVoiceCompanionGateway(storeBackend: store)

        let tx = KnowledgeExchangeTransaction(
            idempotencyKey: "unique-idempotency-token-1",
            mutation: .proposeClaim(ProposeClaimPayload(
                claimID: "claim-idem",
                text: "Deduplicated fact",
                segmentIDs: ["seg-idem"]
            ))
        )

        // First execution -> applied
        let firstAck = gateway.dispatch(transaction: tx)
        XCTAssertEqual(firstAck.status, .applied)
        let initialRevision = firstAck.appliedRevision

        // Re-dispatching exact same idempotency key -> returns idempotentDuplicate
        let secondAck = gateway.dispatch(transaction: tx)
        XCTAssertEqual(secondAck.status, .idempotentDuplicate)
        XCTAssertEqual(secondAck.appliedRevision, initialRevision)
        XCTAssertEqual(secondAck.affectedRecordIDs, firstAck.affectedRecordIDs)

        // Third dispatch with different transaction ID but same idempotency key -> still idempotentDuplicate
        let thirdTx = KnowledgeExchangeTransaction(
            id: UUID().uuidString,
            idempotencyKey: "unique-idempotency-token-1",
            mutation: .proposeClaim(ProposeClaimPayload(
                claimID: "claim-idem",
                text: "Deduplicated fact",
                segmentIDs: ["seg-idem"]
            ))
        )
        let thirdAck = gateway.dispatch(transaction: thirdTx)
        XCTAssertEqual(thirdAck.status, .idempotentDuplicate)
    }

    // MARK: - 5. Revocation and Recovery

    func testTransactionRevocationAndRecovery() throws {
        let journal = KnowledgeExchangeJournal()
        let store = InMemoryKnowledgeExchangeStore()

        // 1. Record explicit revocation prior to execution
        let revokedAck = journal.recordRevocation(
            transactionID: "tx-to-revoke",
            idempotencyKey: "key-revoked-1",
            reason: "User cancelled draft action"
        )
        XCTAssertEqual(revokedAck.status, .revoked)
        XCTAssertEqual(revokedAck.detail, "User cancelled draft action")

        // 2. Dispatching the revoked transaction must return revoked status without touching store
        let tx = KnowledgeExchangeTransaction(
            id: "tx-to-revoke",
            idempotencyKey: "key-revoked-1",
            mutation: .proposeClaim(ProposeClaimPayload(
                claimID: "claim-revoked",
                text: "Should never exist",
                segmentIDs: ["seg-1"]
            ))
        )
        let dispatchAck = journal.process(transaction: tx, store: store)
        XCTAssertEqual(dispatchAck.status, .revoked)
        XCTAssertNil(try store.claim(id: "claim-revoked"))

        // 3. Failed/rejected transaction is listed in unacknowledgedTransactions for recovery
        let failedTx = KnowledgeExchangeTransaction(
            id: "tx-failed-1",
            idempotencyKey: "key-failed-1",
            mutation: .confirmClaim(ConfirmClaimPayload(claimID: "non-existent"))
        )
        let failedAck = journal.process(transaction: failedTx, store: store)
        XCTAssertEqual(failedAck.status, .conflictRejected)

        let unacknowledged = journal.unacknowledgedTransactions()
        XCTAssertTrue(unacknowledged.contains(where: { $0.id == "tx-failed-1" }))
    }

    // MARK: - 6. Task Mutations & Companion Gateway

    func testCompanionGatewayTaskMutations() throws {
        let store = InMemoryKnowledgeExchangeStore()
        let gateway = TinyVoiceCompanionGateway(storeBackend: store)

        // 1. Upsert task
        let taskTx = KnowledgeExchangeTransaction(
            idempotencyKey: "task-tx-1",
            mutation: .upsertTask(UpsertTaskPayload(
                taskID: "task-100",
                text: "Review PR #42",
                ownerPersonID: "person-1",
                status: .open,
                sourceSegmentIDs: ["seg-99"]
            ))
        )
        let taskAck = gateway.dispatch(transaction: taskTx)
        XCTAssertEqual(taskAck.status, .applied)

        let storedTask = try XCTUnwrap(store.task(id: "task-100"))
        XCTAssertEqual(storedTask.status, "open")
        XCTAssertEqual(storedTask.relatedIDs, ["person:person-1"])

        // 2. Update task status to done
        let updateAck = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "task-tx-2",
            mutation: .updateTaskStatus(UpdateTaskStatusPayload(
                taskID: "task-100",
                newStatus: .done
            ))
        ))
        XCTAssertEqual(updateAck.status, .applied)
        XCTAssertEqual(try store.task(id: "task-100")?.status, "done")

        // 3. Delete task
        let deleteAck = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "task-tx-3",
            mutation: .deleteTask(DeleteTaskPayload(taskID: "task-100"))
        ))
        XCTAssertEqual(deleteAck.status, .applied)
        XCTAssertNil(try store.task(id: "task-100"))
    }

    // MARK: - 7. LiveSpeechContext Streaming Partials & Updates

    func testLiveSpeechContextStreamingPartialIngestionAndUpdates() async throws {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "meeting-live-1", generation: 0)

        // 1. Ingest initial streaming partial
        let seg1 = LiveSpeechSegment(
            segmentID: "partial-mic-0001",
            meetingID: "meeting-live-1",
            speakerID: "You",
            startMs: 1_000,
            endMs: 2_500,
            text: "Hello everyone",
            isPartial: true,
            lane: "mic",
            chunkIndex: 0,
            generation: 0
        )
        let accepted1 = await context.receiveSegment(seg1)
        XCTAssertTrue(accepted1)

        let snap1 = await context.snapshot()
        XCTAssertEqual(snap1.activePartials.count, 1)
        XCTAssertEqual(snap1.totalPartialsEmitted, 1)
        XCTAssertTrue(snap1.fullTranscript.contains("You [live]: Hello everyone"))
        XCTAssertTrue(snap1.isStreamingASRActive)

        // 2. Speech continues: update the partial with expanded text
        let seg1Update = LiveSpeechSegment(
            segmentID: "partial-mic-0001",
            meetingID: "meeting-live-1",
            speakerID: "You",
            startMs: 1_000,
            endMs: 3_200,
            text: "Hello everyone, thank you for joining",
            isPartial: true,
            lane: "mic",
            chunkIndex: 0,
            generation: 0
        )
        let acceptedUpdate = await context.receiveSegment(seg1Update)
        XCTAssertTrue(acceptedUpdate)

        let snap2 = await context.snapshot()
        XCTAssertEqual(snap2.activePartials.count, 1)
        XCTAssertTrue(snap2.fullTranscript.contains("Hello everyone, thank you for joining"))
        XCTAssertFalse(snap2.fullTranscript.contains("Hello everyone\n")) // Old partial text is updated

        // 3. Second lane (system audio) emits a partial
        let systemPartial = LiveSpeechSegment(
            segmentID: "partial-sys-0001",
            meetingID: "meeting-live-1",
            speakerID: "Speaker",
            startMs: 3_500,
            endMs: 4_800,
            text: "Glad to be here",
            isPartial: true,
            lane: "system",
            chunkIndex: 0,
            generation: 0
        )
        await context.receiveSegment(systemPartial)

        let snap3 = await context.snapshot()
        XCTAssertEqual(snap3.activePartials.count, 2)
        XCTAssertTrue(snap3.fullTranscript.contains("Speaker [live]: Glad to be here"))
    }

    // MARK: - 8. LiveSpeechContext Retraction & Cancellation

    func testLiveSpeechContextRetractionAndCancellation() async throws {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "meeting-echo-1", generation: 0)

        // Ingest two partials
        await context.receiveSegment(LiveSpeechSegment(
            segmentID: "seg-real",
            meetingID: "meeting-echo-1",
            speakerID: "You",
            startMs: 1_000,
            endMs: 2_000,
            text: "Legitimate speech",
            isPartial: true
        ))
        await context.receiveSegment(LiveSpeechSegment(
            segmentID: "seg-echo",
            meetingID: "meeting-echo-1",
            speakerID: "You",
            startMs: 2_100,
            endMs: 3_000,
            text: "Leaked echo audio",
            isPartial: true
        ))

        let snapBefore = await context.snapshot()
        XCTAssertEqual(snapBefore.activePartials.count, 2)

        // Retract the leaked echo partial
        let retracted = await context.retractPartial(segmentID: "seg-echo")
        XCTAssertTrue(retracted)

        let snapAfterRetract = await context.snapshot()
        XCTAssertEqual(snapAfterRetract.activePartials.count, 1)
        XCTAssertEqual(snapAfterRetract.totalPartialsRetracted, 1)
        XCTAssertFalse(snapAfterRetract.fullTranscript.contains("Leaked echo audio"))
        XCTAssertTrue(snapAfterRetract.fullTranscript.contains("Legitimate speech"))

        // Retracting a non-existent partial returns false
        let retractedGhost = await context.retractPartial(segmentID: "non-existent-seg")
        XCTAssertFalse(retractedGhost)

        // Cancel all remaining partials
        await context.cancelPartials()
        let snapCancelled = await context.snapshot()
        XCTAssertEqual(snapCancelled.activePartials.count, 0)
        XCTAssertEqual(snapCancelled.totalPartialsRetracted, 2)
    }

    // MARK: - 9. Finalized Segment Replaces Partials Atomically

    func testLiveSpeechContextFinalizationReplacesPartialsAtomically() async throws {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "meeting-fin-1", generation: 0)

        // Live streaming partial arrives first
        await context.receiveSegment(LiveSpeechSegment(
            segmentID: "partial-mic-0001",
            meetingID: "meeting-fin-1",
            speakerID: "You",
            startMs: 500,
            endMs: 2_500,
            text: "Working draft sentence",
            isPartial: true,
            lane: "mic",
            chunkIndex: 0
        ))

        let snapLive = await context.snapshot()
        XCTAssertEqual(snapLive.activePartials.count, 1)
        XCTAssertEqual(snapLive.finalizedSegments.count, 0)
        XCTAssertTrue(snapLive.fullTranscript.contains("[live]"))

        // Authoritative finalization pass arrives: isPartial == false
        await context.receiveSegment(LiveSpeechSegment(
            segmentID: "mic-0001",
            meetingID: "meeting-fin-1",
            speakerID: "You",
            startMs: 500,
            endMs: 2_500,
            text: "Working draft sentence.",
            isPartial: false,
            lane: "mic",
            chunkIndex: 0
        ))

        let snapFinal = await context.snapshot()
        XCTAssertEqual(snapFinal.activePartials.count, 0) // Partial was atomically cleared
        XCTAssertEqual(snapFinal.finalizedSegments.count, 1)
        XCTAssertFalse(snapFinal.fullTranscript.contains("[live]"))
        XCTAssertTrue(snapFinal.fullTranscript.contains("[00:00:00.500] You: Working draft sentence."))
    }

    // MARK: - 10. Generation Invalidation on Session Stop

    func testLiveSpeechContextGenerationInvalidationOnStop() async throws {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "meeting-gen-1", generation: 0)

        await context.receiveSegment(LiveSpeechSegment(
            segmentID: "p-1",
            meetingID: "meeting-gen-1",
            speakerID: "You",
            startMs: 100,
            endMs: 200,
            text: "In flight text",
            isPartial: true,
            generation: 0
        ))
        let snap1 = await context.snapshot()
        XCTAssertEqual(snap1.activePartials.count, 1)

        // Stop meeting: bumps generation and clears in-flight partials
        await context.stop()
        let snapStopped = await context.snapshot()
        XCTAssertEqual(snapStopped.activePartials.count, 0)
        XCTAssertEqual(snapStopped.generation, 1)
        XCTAssertEqual(snapStopped.state, .stopped)

        // Late partial arriving from previous generation (gen 0) is dropped
        let latePartial = LiveSpeechSegment(
            segmentID: "p-2",
            meetingID: "meeting-gen-1",
            speakerID: "You",
            startMs: 200,
            endMs: 300,
            text: "Late in-flight chunk",
            isPartial: true,
            generation: 0 // Stale!
        )
        let accepted = await context.receiveSegment(latePartial)
        XCTAssertFalse(accepted)
        let snap2 = await context.snapshot()
        XCTAssertEqual(snap2.activePartials.count, 0)
    }

    // MARK: - 11. Streaming ASR Contract vs Batch Finalized Reading

    func testStreamingASRContractVsBatchFinalizedReading() async throws {
        let context = LiveSpeechContext()

        // Contract assertion: reading finalized transcripts alone is NOT streaming ASR
        let passesWithFinalizedOnly = await context.assertStreamingASRContract(readingFinalizedOnly: true)
        XCTAssertFalse(passesWithFinalizedOnly, "Reading finalized transcripts alone must fail streaming ASR contract")

        // Ingesting segments while idle must be denied; no segment stored
        let idleSegment = LiveSpeechSegment(
            segmentID: "batch-1",
            meetingID: "old-meeting",
            speakerID: "Speaker",
            startMs: 0,
            endMs: 1_000,
            text: "Batch imported text",
            isPartial: false
        )
        let acceptedWhileIdle = await context.receiveSegment(idleSegment)
        XCTAssertFalse(acceptedWhileIdle, "Segments arriving while session is idle must be rejected")
        let snapIdle = await context.snapshot()
        XCTAssertFalse(snapIdle.isReadingFinalizedOnly, "No segments stored while idle")
        XCTAssertFalse(snapIdle.isStreamingASRActive)
        XCTAssertTrue(snapIdle.finalizedSegments.isEmpty)

        // Activating live streaming session passes contract only after genuine current-session partials arrive
        await context.beginSession(sessionID: "live-session-2", generation: 0)
        // Mere session start without partials does not pass contract
        let passesBeforePartials = await context.assertStreamingASRContract(readingFinalizedOnly: false)
        XCTAssertFalse(passesBeforePartials, "Streaming contract requires real current-session partial receipt")

        let streamSegment = LiveSpeechSegment(
            segmentID: "stream-1",
            meetingID: "live-session-2",
            speakerID: "You",
            startMs: 0,
            endMs: 500,
            text: "Streaming live",
            isPartial: true
        )
        let acceptedLive = await context.receiveSegment(streamSegment)
        XCTAssertTrue(acceptedLive, "Active streaming partial must be accepted")

        let passesLive = await context.assertStreamingASRContract(readingFinalizedOnly: false)
        XCTAssertTrue(passesLive)
        let snapLive = await context.snapshot()
        XCTAssertTrue(snapLive.isStreamingASRActive)
        XCTAssertFalse(snapLive.isReadingFinalizedOnly)
    }

    // MARK: - 12. Memory Bounds & Capacity Guards

    func testLiveSpeechContextMemoryBoundsGuards() async throws {
        let context = LiveSpeechContext()
        await context.beginSession(sessionID: "bounded-session", generation: 0)

        // Feed more partials than maximumActivePartials
        let overflowCount = LiveSpeechContext.maximumActivePartials + 20
        for i in 0..<overflowCount {
            await context.receiveSegment(LiveSpeechSegment(
                segmentID: "partial-\(i)",
                meetingID: "bounded-session",
                speakerID: "You",
                startMs: i * 100,
                endMs: (i + 1) * 100,
                text: "Word \(i)",
                isPartial: true
            ))
        }

        let snap = await context.snapshot()
        XCTAssertLessThanOrEqual(snap.activePartials.count, LiveSpeechContext.maximumActivePartials)
        XCTAssertEqual(snap.totalPartialsEmitted, overflowCount)
    }

    // MARK: - 13. Companion Adapter Deployment Status & Seam Verification

    func testCompanionAdapterDeploymentStatusAndSeam() throws {
        // Honest deployment status check: must be blockedPendingRootInspection
        XCTAssertEqual(TinyVoiceAdapterInfo.currentStatus, .blockedPendingRootInspection)
        XCTAssertEqual(TinyVoiceAdapterInfo.canonicalHeadCommit, "fce0dbf694e999f38cc2c51701a0741d67a97482")
        XCTAssertTrue(TinyVoiceAdapterInfo.deploymentBlockReason.contains("BLOCKED until Codex root inspects"))

        // Canonical patch diff must contain exact integration targets
        let patch = TinyVoiceAdapterInfo.canonicalPatchDiff
        XCTAssertTrue(patch.contains("tinyVoice/MeetingCoordinator.swift"))
        XCTAssertTrue(patch.contains("tinyVoice/KnowledgeStore.swift"))
        XCTAssertTrue(patch.contains("TinyVoiceStreamingBridge.shared.forwardSegment"))

        // Companion adapter instantiation and transaction dispatch
        let store = InMemoryKnowledgeExchangeStore()
        let adapter = TinyVoiceCompanionAdapter(storeBackend: store)
        XCTAssertEqual(adapter.status, .blockedPendingRootInspection)

        let ack = adapter.receiveTransaction(KnowledgeExchangeTransaction(
            idempotencyKey: "adapter-propose-1",
            mutation: .proposeClaim(ProposeClaimPayload(
                claimID: "adapter-claim-1",
                text: "Adapter tested claim",
                segmentIDs: ["seg-adapter-1"]
            ))
        ))
        XCTAssertEqual(ack.status, .applied)
        XCTAssertEqual(adapter.currentRevision, 1)
        XCTAssertNotNil(try store.claim(id: "adapter-claim-1"))
    }

    // MARK: - 14. Tombstone Expiry Watermark & Resurrection Prevention

    func testTombstoneRetentionWithoutPeerWatermarkPreventsResurrection() throws {
        let store = InMemoryKnowledgeExchangeStore()
        let gateway = TinyVoiceCompanionGateway(storeBackend: store)

        // 1. Register peers: peer A is online, peer B goes offline
        gateway.registerPeer("peer-A")
        gateway.registerPeer("peer-B-offline")

        // 2. Propose and then delete a claim "claim-doomed"
        _ = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "propose-doomed",
            mutation: .proposeClaim(ProposeClaimPayload(
                claimID: "claim-doomed",
                text: "To be deleted fact",
                segmentIDs: ["seg-1"]
            ))
        ))
        XCTAssertNotNil(try store.claim(id: "claim-doomed"))

        let deleteAck = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "delete-doomed",
            mutation: .deleteClaim(DeleteClaimPayload(claimID: "claim-doomed"))
        ))
        XCTAssertEqual(deleteAck.status, .applied)
        XCTAssertNil(try store.claim(id: "claim-doomed"))
        XCTAssertTrue(gateway.isTombstoned(id: "claim-doomed"))
        let deletionRevision = deleteAck.appliedRevision

        // Peer A acknowledges past deletion
        gateway.updatePeerWatermark(peerID: "peer-A", acknowledgedRevision: deletionRevision)

        // 3. Time advances by 10 days (> 7-day default tombstone retention)
        let futureDate = Date().addingTimeInterval(10 * 86_400)

        // Pruning is attempted, but peer-B-offline has not acknowledged!
        let pruned = gateway.pruneTombstones(now: futureDate)
        XCTAssertEqual(pruned, 0, "Tombstones must NOT be pruned when an offline peer has not acknowledged watermark")
        XCTAssertTrue(gateway.isTombstoned(id: "claim-doomed"), "Tombstone must be retained permanently without peer watermark")

        // 4. Offline peer returns after 10 days and attempts to re-propose "claim-doomed"
        // Resurrection attempt must be blocked!
        let resurrectionTx = KnowledgeExchangeTransaction(
            idempotencyKey: "resurrect-from-offline-peer",
            mutation: .proposeClaim(ProposeClaimPayload(
                claimID: "claim-doomed",
                text: "Resurrected stale fact",
                segmentIDs: ["seg-1"]
            ))
        )
        let resurrectionAck = gateway.dispatch(transaction: resurrectionTx)
        XCTAssertEqual(resurrectionAck.status, .conflictRejected, "Attempted resurrection of tombstoned claim must be conflict-rejected")
        XCTAssertTrue(resurrectionAck.detail?.contains("Resurrection prevented") == true)
        XCTAssertNil(try store.claim(id: "claim-doomed"), "Claim must remain absent from store")

        // 5. Offline peer catches up and acknowledges watermark >= deletionRevision
        gateway.updatePeerWatermark(peerID: "peer-B-offline", acknowledgedRevision: deletionRevision)

        // 6. Now that ALL registered peers have acknowledged the watermark AND 7 days elapsed, tombstone can prune
        let prunedAfterAck = gateway.pruneTombstones(now: futureDate)
        XCTAssertEqual(prunedAfterAck, 1, "Tombstone can be safely pruned after all registered peers acknowledged")
        XCTAssertFalse(gateway.isTombstoned(id: "claim-doomed"))
    }

    func testTaskTombstonePreventsResurrection() throws {
        let store = InMemoryKnowledgeExchangeStore()
        let gateway = TinyVoiceCompanionGateway(storeBackend: store)

        _ = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "task-add",
            mutation: .upsertTask(UpsertTaskPayload(taskID: "task-tomb", text: "Delete me"))
        ))
        _ = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "task-del",
            mutation: .deleteTask(DeleteTaskPayload(taskID: "task-tomb"))
        ))
        XCTAssertTrue(gateway.isTombstoned(id: "task-tomb"))

        let resurrectTaskAck = gateway.dispatch(transaction: KnowledgeExchangeTransaction(
            idempotencyKey: "task-resurrect",
            mutation: .upsertTask(UpsertTaskPayload(taskID: "task-tomb", text: "Resurrected task"))
        ))
        XCTAssertEqual(resurrectTaskAck.status, .conflictRejected)
        XCTAssertTrue(resurrectTaskAck.detail?.contains("Resurrection prevented") == true)
        XCTAssertNil(try store.task(id: "task-tomb"))
    }
}
