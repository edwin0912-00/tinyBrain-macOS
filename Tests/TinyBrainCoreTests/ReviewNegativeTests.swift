import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import TinyBrainCore

/// Independent negative-test & security review test suite.
///
/// Exercises synthetic invalid inputs, focus races, cancellation, stale state,
/// source revocation, browser privacy unknowns, clipboard/insertion safety,
/// secret filtering, tamper attacks, and streaming ASR contracts across all
/// 14 system capabilities.
final class ReviewNegativeTests: XCTestCase {

    // MARK: - 1. Synthetic Invalid Inputs & Boundary Conditions

    func testSyntheticInvalidInputsAndBoundaryConditions() throws {
        // KnownSecretFilter boundaries: mixed casing, whitespace padding, multiline embedding
        XCTAssertEqual(KnownSecretFilter.check(""), .allow)
        XCTAssertEqual(KnownSecretFilter.check("   \n\t  "), .allow)
        XCTAssertEqual(KnownSecretFilter.check("The secretary kept the secret code"), .allow)
        XCTAssertEqual(KnownSecretFilter.check("AUTHORIZATION: BEARER eyJhbGciOi..."), .deny(.knownSecretMarker))
        XCTAssertEqual(KnownSecretFilter.check("prefix\nsk-proj-1234567890abcdef\nsuffix"), .deny(.knownSecretMarker))
        XCTAssertEqual(KnownSecretFilter.check("GITHUB_PAT_11AABBCCDDEEFF00112233"), .deny(.knownSecretMarker))
        XCTAssertEqual(KnownSecretFilter.check("https://service.internal/?refresh_token=secret123"), .deny(.knownSecretMarker))

        // EvidenceQuotes synthetic invalid input handling
        let record = MemoryRecord(
            id: "rec-1",
            title: "Project Review",
            body: "The committee approved the budget for Q4 after extensive evaluation.",
            kind: .meeting,
            sourcePath: "/meetings/q4.jsonl",
            sourceID: "meeting-q4"
        )
        let hit = SearchHit(record: record, excerpt: record.body)
        let sources = [hit]

        // Invalid JSON formats
        XCTAssertEqual(EvidenceQuotes.validate("", sources: sources), [])
        XCTAssertEqual(EvidenceQuotes.validate("not json", sources: sources), [])
        XCTAssertEqual(EvidenceQuotes.validate("{}", sources: sources), [])
        XCTAssertEqual(EvidenceQuotes.validate("{\"items\":\"not-an-array\"}", sources: sources), [])

        // Invalid item structures & boundaries
        let invalidItemsJSON = """
        {
            "items": [
                {"source": 0, "quote": "The committee approved"},
                {"source": -1, "quote": "The committee approved"},
                {"source": 99, "quote": "The committee approved"},
                {"source": 1, "quote": "short"},
                {"source": 1, "quote": "\(String(repeating: "a", count: 1201))"},
                {"source": 1, "quote": "This was completely fabricated and is not in source"},
                {"source": 1, "quote": "The committee approved the budget"}
            ]
        }
        """
        let validated = EvidenceQuotes.validate(invalidItemsJSON, sources: sources)
        XCTAssertEqual(validated.count, 1)
        XCTAssertEqual(validated.first, "[1] The committee approved the budget")

        // Duplicate identical quotes across items must be deduplicated
        let duplicateQuotesJSON = """
        {
            "items": [
                {"source": 1, "quote": "The committee approved the budget"},
                {"source": 1, "quote": "The committee approved the budget"}
            ]
        }
        """
        XCTAssertEqual(EvidenceQuotes.validate(duplicateQuotesJSON, sources: sources).count, 1)

        // CompletionBlocks.nextWord boundary behaviors
        XCTAssertEqual(CompletionBlocks.nextWord("").head, "")
        XCTAssertEqual(CompletionBlocks.nextWord("").rest, "")
        XCTAssertEqual(CompletionBlocks.nextWord("   ").head, "   ")
        XCTAssertEqual(CompletionBlocks.nextWord("   ").rest, "")

        // Sentence punctuation must be partitioned separately from the following word
        let splitDot = CompletionBlocks.nextWord(". Next sentence")
        XCTAssertEqual(splitDot.head, ".")
        XCTAssertEqual(splitDot.rest, " Next sentence")

        let splitCJK = CompletionBlocks.nextWord("。 下一句")
        XCTAssertEqual(splitCJK.head, "。")
        XCTAssertEqual(splitCJK.rest, " 下一句")

        let splitMultiPunct = CompletionBlocks.nextWord("... Followed by words")
        XCTAssertEqual(splitMultiPunct.head, "...")
        XCTAssertEqual(splitMultiPunct.rest, " Followed by words")

        // KnowledgeExchangeSchema bounding rules
        XCTAssertThrowsError(
            try KnowledgeExchangeJournal().validate(
                envelope: KnowledgeExchangeEnvelope(
                    schemaVersion: 999, // Unsupported schema version
                    originApp: "test",
                    transactions: []
                )
            )
        )

        // ObservationStore URL validation rejects invalid paths
        XCTAssertThrowsError(try ObservationStore.validateStoreURL(URL(fileURLWithPath: "/System/Library/db.sqlite")))
        XCTAssertThrowsError(try ObservationStore.validateStoreURL(URL(fileURLWithPath: "/usr/local/db.sqlite")))
        XCTAssertThrowsError(try ObservationStore.validateStoreURL(URL(fileURLWithPath: "/etc/tinybrain.sqlite")))
        XCTAssertThrowsError(try ObservationStore.validateStoreURL(URL(fileURLWithPath: "/Users/alice/Library/Messages/chat.db")))
        XCTAssertThrowsError(try ObservationStore.validateStoreURL(URL(fileURLWithPath: "/Users/alice/Library/Safari/history.db")))
    }

    // MARK: - 2. Focus Races & Context Envelope Validation

    func testFocusRacesAndContextEnvelopeValidation() throws {
        let now = Date(timeIntervalSince1970: 2_000)
        let envelope = ContextEnvelope(
            sourceIDs: ["screen-source-window-42"],
            revision: 10,
            sessionID: "session-alpha",
            windowID: 42,
            observedAt: now.addingTimeInterval(-2),
            expiresAt: now.addingTimeInterval(30),
            privacyScope: .localOnly
        )

        // Baseline valid envelope passes
        XCTAssertEqual(
            envelope.validate(now: now, revision: 10, sessionID: "session-alpha", windowID: 42, revokedSourceIDs: []),
            .allow
        )

        // Focus race 1: Window changed while async inference or OCR was running
        XCTAssertEqual(
            envelope.validate(now: now, revision: 10, sessionID: "session-alpha", windowID: 99, revokedSourceIDs: []),
            .deny(.windowChanged)
        )

        // Focus race 2: Zero or invalid target window ID
        var zeroWindowEnvelope = envelope
        zeroWindowEnvelope.windowID = 0
        XCTAssertEqual(
            zeroWindowEnvelope.validate(now: now, revision: 10, sessionID: "session-alpha", windowID: 0, revokedSourceIDs: []),
            .deny(.unknownWindowID)
        )

        // Focus race 3: Session switched or user closed conversation session
        XCTAssertEqual(
            envelope.validate(now: now, revision: 10, sessionID: "session-beta", windowID: 42, revokedSourceIDs: []),
            .deny(.sessionChanged)
        )

        // Focus race 4: Stale revision (user typed new content, bumping editor revision)
        XCTAssertEqual(
            envelope.validate(now: now, revision: 11, sessionID: "session-alpha", windowID: 42, revokedSourceIDs: []),
            .deny(.revisionMismatch)
        )

        // Focus race 5: Target element in future (clock desync / fabricated timestamp)
        var futureEnvelope = envelope
        futureEnvelope.observedAt = now.addingTimeInterval(10)
        XCTAssertEqual(
            futureEnvelope.validate(now: now, revision: 10, sessionID: "session-alpha", windowID: 42, revokedSourceIDs: []),
            .deny(.observedInFuture)
        )

        // Focus race 6: Target expired before acceptance
        var expiredEnvelope = envelope
        expiredEnvelope.expiresAt = now.addingTimeInterval(-1)
        XCTAssertEqual(
            expiredEnvelope.validate(now: now, revision: 10, sessionID: "session-alpha", windowID: 42, revokedSourceIDs: []),
            .deny(.expired)
        )

        // Stale revision ingestion in ObservationStore
        let root = try temporaryRoot()
        let storeURL = root.appendingPathComponent("obs.sqlite")
        let obsStore = try ObservationStore(url: storeURL, config: ObservationStoreConfiguration(requireExplicitOptIn: false))

        let obs1 = ScreenObservation(
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowID: 42,
            windowTitle: "Notes.txt",
            text: "Initial revision text content",
            method: .ocr,
            generation: 10
        )
        let res1 = try obsStore.ingest(obs1, isApproved: true)
        XCTAssertTrue(res1.isSuccess)

        // Attempting to ingest a stale observation with generation 5 (< 10) must be rejected
        let staleObs = ScreenObservation(
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowID: 42,
            windowTitle: "Notes.txt",
            text: "Stale revision text that arrived out of order",
            method: .ocr,
            generation: 5
        )
        let resStale = try obsStore.ingest(staleObs, isApproved: true)
        XCTAssertEqual(resStale, .rejected(.staleRevision(incoming: 5, current: 10)))
    }

    // MARK: - 3. Cancellation & Lifecycle Guards

    func testCancellationAndLifecycleGuards() async throws {
        // LiveSpeechContext cancellation & generation invalidation
        let liveContext = LiveSpeechContext()

        await liveContext.beginSession(sessionID: "meeting-101", generation: 1)
        let segPartial = LiveSpeechSegment(
            segmentID: "part-1",
            meetingID: "meeting-101",
            speakerID: "Alice",
            startMs: 0,
            endMs: 800,
            text: "Drafting an important proposal",
            isPartial: true,
            generation: 1
        )
        let receivedPartial = await liveContext.receiveSegment(segPartial)
        XCTAssertTrue(receivedPartial)

        var snap = await liveContext.snapshot()
        XCTAssertEqual(snap.activePartials.count, 1)
        XCTAssertTrue(snap.isStreamingASRActive)

        // Retract in-flight partial (e.g. speech rejection or echo cancellation)
        let retracted = await liveContext.retractPartial(segmentID: "part-1")
        XCTAssertTrue(retracted)
        snap = await liveContext.snapshot()
        XCTAssertEqual(snap.activePartials.count, 0)
        XCTAssertEqual(snap.totalPartialsRetracted, 1)

        // Session stop invalidates generation
        await liveContext.stop(sessionID: "meeting-101")
        snap = await liveContext.snapshot()
        XCTAssertEqual(snap.state, .stopped)
        XCTAssertEqual(snap.generation, 2) // Generation incremented

        // A late partial arriving with generation 1 after session stop must be dropped
        let latePartial = LiveSpeechSegment(
            segmentID: "part-late",
            meetingID: "meeting-101",
            speakerID: "Alice",
            startMs: 800,
            endMs: 1200,
            text: "Late speech chunk",
            isPartial: true,
            generation: 1
        )
        let lateReceived = await liveContext.receiveSegment(latePartial)
        XCTAssertFalse(lateReceived, "Late partial with stale generation must be dropped")

        // FnGesture cancellation mechanics
        var gesture = FnGesture()
        let t0: TimeInterval = 100.0
        gesture.press(at: t0)

        // Long hold >= 300ms cancels single/double gesture
        let releaseAfterHold = gesture.release(at: t0 + 0.35)
        XCTAssertNil(releaseAfterHold, "Holding Fn for >300ms must cancel autocomplete gesture")

        // Explicit cancel resets pending tap
        gesture.press(at: t0 + 1.0)
        _ = gesture.release(at: t0 + 1.05) // First tap within 300ms
        gesture.cancel() // Intervening key or focus change cancels
        let flushed = gesture.flush(at: t0 + 1.5)
        XCTAssertNil(flushed, "Cancelled gesture must not emit action on flush")
    }

    // MARK: - 4. Stale State & Optimistic Concurrency Conflicts

    func testStaleStateAndOptimisticConcurrencyConflicts() throws {
        // BrainStore stale workspace detection
        let root = try temporaryRoot()
        let storeURL = root.appendingPathComponent("brain.sqlite")
        let store = try BrainStore(url: storeURL)

        let originalNote = try store.createNote(title: "Strategic Plan", body: "Initial version of the plan.")
        var brief = BriefEngine.preview(record: originalNote)
        brief.isComplete = true
        let workspace = RecordWorkspace(
            recordID: originalNote.id,
            sourceHash: MemoryRecord.digest(originalNote.body),
            brief: brief,
            messages: [DiscussionMessage(role: "user", text: "Summary please")]
        )
        try store.saveWorkspace(workspace, for: originalNote)
        XCTAssertNotNil(try store.workspace(for: originalNote))

        // Simulate user or external process editing the note body (source updated)
        let modifiedNote = MemoryRecord(
            id: originalNote.id,
            title: originalNote.title,
            body: "Updated version of the plan with major changes.",
            kind: originalNote.kind,
            sourcePath: originalNote.sourcePath,
            sourceID: originalNote.sourceID
        )
        _ = try store.ingest(ImportBatch(records: [modifiedNote]))

        // Reading workspace for old note representation returns nil because body changed
        XCTAssertNil(try store.workspace(for: originalNote))

        // Attempting to save an old workspace against the updated record throws storage error
        XCTAssertThrowsError(try store.saveWorkspace(workspace, for: modifiedNote)) { error in
            guard let brainError = error as? BrainError, case .storage = brainError else {
                XCTFail("Expected BrainError.storage on stale workspace save, got: \(error)")
                return
            }
        }

        // KnowledgeExchange optimistic concurrency conflict rejection
        let backend = InMemoryKnowledgeExchangeStore()
        let journal = KnowledgeExchangeJournal()

        // 1. Propose claim
        let claimID = "claim-conflict-test"
        let proposeMutation = KnowledgeMutation.proposeClaim(ProposeClaimPayload(
            claimID: claimID,
            text: "Q3 revenue reached 5M USD",
            segmentIDs: ["seg-100"]
        ))
        let tx1 = KnowledgeExchangeTransaction(idempotencyKey: "tx-propose", mutation: proposeMutation)
        let ack1 = journal.process(transaction: tx1, store: backend)
        XCTAssertEqual(ack1.status, .applied)

        // 2. Reject claim
        let rejectMutation = KnowledgeMutation.rejectClaim(RejectClaimPayload(
            claimID: claimID,
            expectedPreviousStatus: .proposed
        ))
        let tx2 = KnowledgeExchangeTransaction(idempotencyKey: "tx-reject", mutation: rejectMutation)
        let ack2 = journal.process(transaction: tx2, store: backend)
        XCTAssertEqual(ack2.status, .applied)

        // 3. Attempting to confirm claim assuming it is still proposed must conflict and be rejected
        let staleConfirmMutation = KnowledgeMutation.confirmClaim(ConfirmClaimPayload(
            claimID: claimID,
            expectedPreviousStatus: .proposed
        ))
        let tx3 = KnowledgeExchangeTransaction(idempotencyKey: "tx-confirm-stale", mutation: staleConfirmMutation)
        let ack3 = journal.process(transaction: tx3, store: backend)
        XCTAssertEqual(ack3.status, .conflictRejected, "Stale status expectation must produce .conflictRejected")
    }

    // MARK: - 5. Source Revocation & Permanent Tombstones

    func testSourceRevocationAndPermanentTombstones() throws {
        // ContextEnvelope rejects revoked source IDs
        let now = Date(timeIntervalSince1970: 3_000)
        let envelope = ContextEnvelope(
            sourceIDs: ["source-revoked-id", "source-valid-id"],
            revision: 1,
            sessionID: "sess-rev",
            windowID: 10,
            observedAt: now.addingTimeInterval(-1),
            expiresAt: now.addingTimeInterval(30),
            privacyScope: .localOnly
        )
        let revokedDecision = envelope.validate(
            now: now,
            revision: 1,
            sessionID: "sess-rev",
            windowID: 10,
            revokedSourceIDs: ["source-revoked-id"]
        )
        XCTAssertEqual(revokedDecision, .deny(.revokedSource))

        // BrainStore permanent tombstones for forgotten records
        let root = try temporaryRoot()
        let storeURL = root.appendingPathComponent("brain-forget.sqlite")
        let store = try BrainStore(url: storeURL)

        let secretMeeting = MemoryRecord(
            title: "Private Meeting",
            body: "Confidential roadmap discussion that must be forgotten permanently.",
            kind: .meeting,
            sourcePath: "/meetings/private.jsonl",
            sourceID: "meeting-private-1"
        )
        _ = try store.ingest(ImportBatch(records: [secretMeeting]))
        XCTAssertEqual(try store.search("Confidential roadmap").count, 1)

        // User forgets the record
        try store.forget(secretMeeting)
        XCTAssertEqual(try store.search("Confidential roadmap").count, 0)

        // Re-importing the same record via sync/import must NOT resurrect it
        _ = try store.ingest(ImportBatch(records: [secretMeeting]))
        XCTAssertEqual(try store.search("Confidential roadmap").count, 0)
        XCTAssertFalse(try store.records().contains(where: { $0.id == secretMeeting.id }))

        // ObservationStore cascading forget & tombstone
        let obsStoreURL = root.appendingPathComponent("obs-forget.sqlite")
        let obsStore = try ObservationStore(
            url: obsStoreURL,
            brainStore: store,
            config: ObservationStoreConfiguration(requireExplicitOptIn: false)
        )

        let observation = ScreenObservation(
            id: "obs-forget-test",
            bundleID: "com.apple.Notes",
            appName: "Notes",
            windowID: 15,
            windowTitle: "Confidential Notes",
            text: "Top secret content to be expunged",
            method: .ocr,
            generation: 1
        )
        let ingestRes = try obsStore.ingest(observation, isApproved: true)
        XCTAssertTrue(ingestRes.isSuccess)
        XCTAssertEqual(try obsStore.search(query: "secret").count, 1)

        // Forget the observation
        try obsStore.forgetObservation(id: observation.id)
        XCTAssertEqual(try obsStore.search(query: "secret").count, 0)

        // Re-ingesting with same ID or contentHash must be rejected as forgotten
        let reingestRes = try obsStore.ingest(observation, isApproved: true)
        XCTAssertEqual(reingestRes, .rejected(.forgotten))

        // KnowledgeExchange explicit transaction revocation
        let journal = KnowledgeExchangeJournal()
        let backend = InMemoryKnowledgeExchangeStore()
        _ = journal.recordRevocation(
            transactionID: "tx-to-revoke",
            idempotencyKey: "key-revoked-tx",
            reason: "User revoked permission"
        )

        let revokedTx = KnowledgeExchangeTransaction(
            id: "tx-to-revoke",
            idempotencyKey: "key-revoked-tx",
            mutation: .deleteClaim(DeleteClaimPayload(claimID: "dummy"))
        )
        let ackRevoked = journal.process(transaction: revokedTx, store: backend)
        XCTAssertEqual(ackRevoked.status, .revoked)
    }

    // MARK: - 6. Browser Privacy Unknown & URL Credential Suppression

    func testBrowserPrivacyUnknownAndURLCredentialSuppression() {
        let baseMetadata = ScreenContextMetadata(
            bundleID: "com.apple.Safari",
            windowID: 55,
            browserURL: URL(string: "https://example.com/discussion"),
            privateWindowKnown: true,
            isPrivateWindow: false,
            secureField: false,
            appAllowed: true
        )
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: baseMetadata), .allow)

        // 1. Browser privacy unknown must be denied closed
        var unverifiedPrivacy = baseMetadata
        unverifiedPrivacy.privateWindowKnown = false
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: unverifiedPrivacy), .deny(.browserPrivacyUnknown))

        var nilPrivacy = baseMetadata
        nilPrivacy.privateWindowKnown = nil
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: nilPrivacy), .deny(.browserPrivacyUnknown))

        var nilIsPrivate = baseMetadata
        nilIsPrivate.isPrivateWindow = nil
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: nilIsPrivate), .deny(.browserPrivacyUnknown))

        // 2. Private browser window must be denied
        var privateWindow = baseMetadata
        privateWindow.isPrivateWindow = true
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: privateWindow), .deny(.privateBrowserWindow))

        // 3. Browser without URL or with invalid URL
        var noURL = baseMetadata
        noURL.browserURL = nil
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: noURL), .deny(.browserURLUnknown))

        var javascriptURL = baseMetadata
        javascriptURL.browserURL = URL(string: "javascript:alert(1)")
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: javascriptURL), .deny(.browserURLUnknown))

        var fileURL = baseMetadata
        fileURL.browserURL = URL(string: "file:///etc/passwd")
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: fileURL), .deny(.browserURLUnknown))

        // 4. Embedded credentials in URL
        var credsURL = baseMetadata
        credsURL.browserURL = URL(string: "https://admin:supersecret@bank.com/dashboard")
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: credsURL), .deny(.browserURLCredentials))

        // 5. Sensitive query parameters or secret markers in query/fragment
        var querySecret = baseMetadata
        querySecret.browserURL = URL(string: "https://example.com/oauth?access_token=abcd1234efgh")
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: querySecret), .deny(.browserURLSecret))

        var fragSecret = baseMetadata
        fragSecret.browserURL = URL(string: "https://example.com/auth#token=abcd1234efgh")
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: fragSecret), .deny(.browserURLSecret))

        // 6. Sensitive password managers & terminal emulators hard-denied
        for sensitiveBundle in [
            "com.1password.1password",
            "com.agilebits.onepassword7",
            "com.bitwarden.desktop",
            "com.apple.keychainaccess",
            "com.apple.Terminal",
            "com.googlecode.iterm2",
            "dev.warp.Warp-GKE"
        ] {
            var sensitiveMeta = baseMetadata
            sensitiveMeta.bundleID = sensitiveBundle
            XCTAssertEqual(ScreenContextPolicy.eligibility(for: sensitiveMeta), .deny(.sensitiveApp))
        }

        // 7. Secure input field flag active
        var secureFieldMeta = baseMetadata
        secureFieldMeta.bundleID = "com.apple.TextEdit"
        secureFieldMeta.secureField = true
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: secureFieldMeta), .deny(.secureField))
    }

    // MARK: - 7. Clipboard & Text Insertion Safety Bounds

    func testClipboardAndInsertionSafetyBounds() {
        // Pretype UTF-16 chunking: Never severed surrogate pairs (emojis)
        // 😀 is U+D83D (high surrogate 55357) U+DE00 (low surrogate 56832)
        let emojiString = "Hello 😀 World 🇺🇦!"
        let utf16Array = Array(emojiString.utf16)

        // Test varying chunk sizes down to minimum boundary sizes
        for size in [0, 1, 2, 3, 4, 16] {
            let chunks = CompletionBlocks.utf16Chunks(utf16Array, chunkSize: size)

            // Verify chunks recombine exactly to original sequence
            let flattened = chunks.flatMap { $0 }
            XCTAssertEqual(flattened, utf16Array, "Chunk recombination failed for size \(size)")

            // Verify no chunk ends with an orphan high surrogate
            for (index, chunk) in chunks.enumerated() {
                if let lastUnit = chunk.last {
                    let isHighSurrogate = (0xD800...0xDBFF).contains(lastUnit)
                    XCTAssertFalse(
                        isHighSurrogate,
                        "Chunk \(index) of size \(size) ended with an isolated high surrogate"
                    )
                }
            }
        }

        // normalizeModelOutput rejects prompt injection & formatting escapes
        let promptEscapeOutput = """
        ```bash
        rm -rf ~
        ```
        """
        XCTAssertNil(CompletionBlocks.normalizeModelOutput(promptEscapeOutput, prefix: "run ", after: ""))

        let markdownHeaderOutput = "# Critical Announcement"
        XCTAssertNil(CompletionBlocks.normalizeModelOutput(markdownHeaderOutput, prefix: "read ", after: ""))

        let controlCharOutput = "Dangerous\u{0007}\u{0000}Output"
        XCTAssertNil(CompletionBlocks.normalizeModelOutput(controlCharOutput, prefix: "", after: ""))

        // Trailing duplication filtering: output that duplicates following text is suppressed
        let duplicatedOutput = "tomorrow morning"
        let afterText = "tomorrow morning at 9am."
        XCTAssertNil(CompletionBlocks.normalizeModelOutput(duplicatedOutput, prefix: "See you ", after: afterText))

        // Valid completion normalizes cleanly
        let validOutput = "  tomorrow at nine  "
        let normalized = CompletionBlocks.normalizeModelOutput(validOutput, prefix: "See you ", after: "")
        XCTAssertEqual(normalized, "tomorrow at nine")
    }

    // MARK: - 8. Secret Filtering Across All Components

    func testSecretFilteringAcrossAllComponents() throws {
        let markers = [
            "-----BEGIN PRIVATE KEY-----",
            "-----BEGIN RSA PRIVATE KEY-----",
            "-----BEGIN OPENSSH PRIVATE KEY-----",
            "-----BEGIN EC PRIVATE KEY-----",
            "Authorization: Bearer secret-token-value",
            "access_token=secret_value_12345",
            "refresh_token=refresh_value_98765",
            "sk-proj-abcdef1234567890",
            "github_pat_11AABBCCDDEEFFGGHH"
        ]

        // 1. KnownSecretFilter direct rejection
        for marker in markers {
            XCTAssertEqual(KnownSecretFilter.check(marker), .deny(.knownSecretMarker))
            XCTAssertEqual(KnownSecretFilter.check("Preceding text " + marker + " trailing text"), .deny(.knownSecretMarker))
        }

        // 2. ObservationStore secret rejection on text and title
        let root = try temporaryRoot()
        let obsStore = try ObservationStore(
            url: root.appendingPathComponent("obs-secret.sqlite"),
            config: ObservationStoreConfiguration(requireExplicitOptIn: false)
        )

        for marker in markers {
            let secretTextObs = ScreenObservation(
                bundleID: "com.apple.TextEdit",
                appName: "TextEdit",
                windowID: 10,
                windowTitle: "Document",
                text: "Config line: \(marker)",
                method: .ocr,
                generation: 1
            )
            let resText = try obsStore.ingest(secretTextObs, isApproved: true)
            guard case .rejected(.secretDetected) = resText else {
                XCTFail("Expected secret rejection for marker \(marker) in text, got: \(resText)")
                continue
            }

            let secretTitleObs = ScreenObservation(
                bundleID: "com.apple.TextEdit",
                appName: "TextEdit",
                windowID: 11,
                windowTitle: "Key: \(marker)",
                text: "Safe body content",
                method: .ocr,
                generation: 1
            )
            let resTitle = try obsStore.ingest(secretTitleObs, isApproved: true)
            guard case .rejected(.secretDetected) = resTitle else {
                XCTFail("Expected secret rejection for marker \(marker) in title, got: \(resTitle)")
                continue
            }
        }

        // 3. LocalEgressPolicy rejecting non-loopback and unverified proofs
        let proof = LocalModelProof(selectedModel: "llama3", localWeightsVerified: true, cloudDisabledVerified: true)

        // Non-loopback IP/host rejection
        for invalidURL in [
            URL(string: "http://192.168.1.10:11434/api/chat")!,
            URL(string: "http://example.com/api/chat")!,
            URL(string: "https://127.0.0.1:11434/api/chat")!,
            URL(string: "http://localhost:11434/api/chat")!
        ] {
            let egressReq = LocalEgressRequest(
                sourceScope: .localOnly,
                endpoint: invalidURL,
                redirectsDisabledVerified: true,
                proxyDisabledVerified: true,
                model: proof
            )
            let decision = LocalEgressPolicy.check(egressReq)
            XCTAssertNotEqual(decision, .allow, "Non-loopback URL \(invalidURL) must be rejected")
        }

        // Cloud model label rejection
        var cloudProof = proof
        cloudProof.selectedModel = "claude-3-5-cloud"
        let cloudReq = LocalEgressRequest(
            sourceScope: .localOnly,
            endpoint: URL(string: "http://127.0.0.1:11434/api/chat"),
            redirectsDisabledVerified: true,
            proxyDisabledVerified: true,
            model: cloudProof
        )
        XCTAssertEqual(LocalEgressPolicy.check(cloudReq), .deny(.remoteModel))
    }

    // MARK: - 9. Tamper Attacks & Store Protection

    func testTamperAttacksAndStoreProtection() throws {
        // PortableArchive tamper detection
        let fixture = try archiveFixture()

        // 1. Modifying database bytes invalidates SHA256 integrity check
        let dbURL = fixture.archive.appendingPathComponent("memory.sqlite")
        let handle = try FileHandle(forWritingTo: dbURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("MALICIOUS_INJECTION".utf8))
        try handle.close()

        let restoresDir = fixture.restores
        XCTAssertThrowsError(try PortableArchive.restore(from: fixture.archive, in: restoresDir)) { error in
            guard let brainError = error as? BrainError, case .storage = brainError else {
                XCTFail("Expected BrainError.storage on tampered database restore, got: \(error)")
                return
            }
        }

        // 2. Relative path traversal in archive manifest
        let fixtureTraversal = try archiveFixture()
        let manifestURL = fixtureTraversal.archive.appendingPathComponent("manifest.json")
        var manifestObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any]
        )
        var files = try XCTUnwrap(manifestObj["files"] as? [[String: Any]])
        // Inject directory traversal path
        files.append(["path": "../../evil.sh", "sha256": String(repeating: "0", count: 64), "byteCount": 100])
        manifestObj["files"] = files
        try JSONSerialization.data(withJSONObject: manifestObj).write(to: manifestURL)

        XCTAssertThrowsError(try PortableArchive.restore(from: fixtureTraversal.archive, in: fixtureTraversal.restores))

        // 3. Reject restoring archive inside itself or into original source folder
        let fixtureTargetCheck = try archiveFixture()
        XCTAssertThrowsError(try PortableArchive.restore(from: fixtureTargetCheck.archive, in: fixtureTargetCheck.archive))
        XCTAssertThrowsError(try PortableArchive.restore(from: fixtureTargetCheck.archive, in: fixtureTargetCheck.root.appendingPathComponent("source")))
    }

    // MARK: - 10. Streaming ASR Contract vs Finalized Batch

    func testStreamingASRContractVersusFinalizedBatch() async throws {
        let liveContext = LiveSpeechContext()

        // Rule from ACCEPTANCE.md item 11:
        // "Reading finalized transcripts alone is NOT streaming ASR."
        let contractWithFinalizedOnly = await liveContext.assertStreamingASRContract(readingFinalizedOnly: true)
        XCTAssertFalse(
            contractWithFinalizedOnly,
            "assertStreamingASRContract must fail when only reading finalized transcripts"
        )

        // Without an active streaming session or partials, contract is false
        let idleContract = await liveContext.assertStreamingASRContract(readingFinalizedOnly: false)
        XCTAssertFalse(idleContract)

        // Begin genuine streaming session and ingest live partials
        await liveContext.beginSession(sessionID: "asr-session-42", generation: 1)
        let partialSeg = LiveSpeechSegment(
            segmentID: "part-asr-1",
            meetingID: "asr-session-42",
            speakerID: "Speaker 1",
            startMs: 0,
            endMs: 500,
            text: "Streaming live speech",
            isPartial: true,
            generation: 1
        )
        await liveContext.receiveSegment(partialSeg)

        let liveContract = await liveContext.assertStreamingASRContract(readingFinalizedOnly: false)
        XCTAssertTrue(liveContract, "Streaming ASR contract must be satisfied during active streaming")

        // Ingest finalized segment; it should replace the active partial atomically
        let finalizedSeg = LiveSpeechSegment(
            segmentID: "part-asr-1",
            meetingID: "asr-session-42",
            speakerID: "Speaker 1",
            startMs: 0,
            endMs: 650,
            text: "Streaming live speech completed.",
            isPartial: false,
            generation: 1
        )
        await liveContext.receiveSegment(finalizedSeg)

        let snapshot = await liveContext.snapshot()
        XCTAssertEqual(snapshot.activePartials.count, 0, "Finalized segment must replace matching partial")
        XCTAssertEqual(snapshot.finalizedSegments.count, 1)
        XCTAssertTrue(snapshot.fullTranscript.contains("Streaming live speech completed."))
    }

    // MARK: - 11. Local Model Coordinator Strict Loopback & Isolation

    func testLocalModelCoordinatorStrictLoopbackAndIsolation() {
        // Strict loopback verification
        XCTAssertTrue(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://127.0.0.1:11435")!))
        XCTAssertTrue(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://127.0.0.1:11434")!))
        XCTAssertTrue(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://[::1]:11435")!))

        // Non-loopback rejection
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://localhost:11435")!)) // Hostname could resolve remotely
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "https://127.0.0.1:11435")!)) // Must be plain HTTP loopback
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://user:pass@127.0.0.1:11435")!)) // No credentials
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://127.0.0.1:11435/api/chat?leak=1")!)) // No query parameters
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://127.0.0.1:11435/api/chat#fragment")!)) // No fragments
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://192.168.1.100:11435")!)) // LAN IP
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://external-service.com:11435")!)) // Remote domain

        // Clean environment strips proxies and enforces OLLAMA_NO_CLOUD
        let dirtyEnv = [
            "HTTP_PROXY": "http://proxy.internal:8080",
            "HTTPS_PROXY": "http://proxy.internal:8080",
            "ALL_PROXY": "socks5://proxy.internal:1080",
            "NO_PROXY": "localhost",
            "PATH": "/usr/bin:/bin",
            "USER": "tester"
        ]
        let cleaned = LocalModelCoordinator.cleanEnvironment(base: dirtyEnv, host: "127.0.0.1", port: 11435)
        XCTAssertNil(cleaned["HTTP_PROXY"])
        XCTAssertNil(cleaned["HTTPS_PROXY"])
        XCTAssertNil(cleaned["ALL_PROXY"])
        XCTAssertNil(cleaned["NO_PROXY"])
        XCTAssertEqual(cleaned["OLLAMA_NO_CLOUD"], "1")
        XCTAssertEqual(cleaned["OLLAMA_HOST"], "127.0.0.1:11435")
        XCTAssertEqual(cleaned["USER"], "tester")

        // Shape verification for local GGUF models
        let validStatus: [String: Any] = ["cloud": ["disabled": true]]
        let validModel: [String: Any] = [
            "details": ["format": "gguf"],
            "model_info": ["general.architecture": "llama"]
        ]
        XCTAssertTrue(LocalModelCoordinator.isLocal(status: validStatus, model: validModel))

        let cloudStatus: [String: Any] = ["cloud": ["disabled": false]]
        XCTAssertFalse(LocalModelCoordinator.isLocal(status: cloudStatus, model: validModel))

        let remoteModel: [String: Any] = [
            "remote_host": "https://remote.ollama.ai",
            "details": ["format": "gguf"],
            "model_info": ["general.architecture": "llama"]
        ]
        XCTAssertFalse(LocalModelCoordinator.isLocal(status: validStatus, model: remoteModel))

        let nonGGUFModel: [String: Any] = [
            "details": ["format": "safetensors"],
            "model_info": ["general.architecture": "llama"]
        ]
        XCTAssertFalse(LocalModelCoordinator.isLocal(status: validStatus, model: nonGGUFModel))
    }

    // MARK: - Test Helpers

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-review-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func archiveFixture() throws -> (root: URL, archive: URL, restores: URL) {
        let root = try temporaryRoot()
        let source = root.appendingPathComponent("source", isDirectory: true)
        let exports = root.appendingPathComponent("exports", isDirectory: true)
        let restores = root.appendingPathComponent("restores", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: restores, withIntermediateDirectories: true)

        let store = try BrainStore(url: source.appendingPathComponent("memory.sqlite"))
        _ = try store.createNote(title: "Portable Note", body: "Review test note body content")
        let archive = try store.createPortableArchive(in: exports)
        return (root, archive, restores)
    }
}
