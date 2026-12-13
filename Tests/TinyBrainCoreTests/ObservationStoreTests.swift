import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import TinyBrainCore

final class ObservationStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ObservationStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func makeStore(
        config: ObservationStoreConfiguration = .default,
        filename: String = "observations.sqlite"
    ) throws -> ObservationStore {
        let dbURL = tempDir.appendingPathComponent(filename)
        return try ObservationStore(url: dbURL, config: config)
    }

    private func makeObservation(
        id: String = UUID().uuidString,
        bundleID: String = "com.apple.TextEdit",
        appName: String = "TextEdit",
        windowID: UInt32 = 42,
        windowTitle: String = "Document 1",
        text: String = "Sample synthetic observation text",
        method: ScreenCaptureMethod = .ax,
        generation: UInt64 = 1,
        observedAt: Date = Date()
    ) -> ScreenObservation {
        ScreenObservation(
            id: id,
            observedAt: observedAt,
            bundleID: bundleID,
            appName: appName,
            windowID: windowID,
            windowTitle: windowTitle,
            text: text,
            method: method,
            generation: generation,
            isTruncated: false
        )
    }

    func testLegacyBulkForgetAndPrivateFilePermissions() throws {
        let store = try makeStore()
        _ = try store.ingestApproved(makeObservation(id: "legacy-one", text: "Synthetic legacy alpha"))
        _ = try store.ingestApproved(makeObservation(id: "legacy-two", text: "Synthetic legacy beta"))
        XCTAssertEqual(try store.forgetAllObservations(), 2)
        XCTAssertEqual(try store.count(), 0)
        XCTAssertTrue(try store.search(query: "legacy").isEmpty)
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }

    // MARK: - 1. Explicit Opt-In Requirement

    func testExplicitOptInRequired() throws {
        let store = try makeStore()
        let obs = makeObservation()

        // Ingestion without approval must be rejected
        let rejectedResult = try store.ingest(obs, isApproved: false)
        XCTAssertEqual(rejectedResult, .rejected(.notOptedIn))
        XCTAssertEqual(try store.count(), 0)

        // Strict ingestion throws error
        XCTAssertThrowsError(try store.ingestStrict(obs, isApproved: false)) { error in
            XCTAssertEqual(error as? ObservationStoreError, .notOptedIn)
        }

        // Ingestion with explicit approval succeeds
        let approvedResult = try store.ingestApproved(obs)
        XCTAssertEqual(approvedResult, .inserted(obs))
        XCTAssertEqual(try store.count(), 1)
    }

    // MARK: - 2. Bounded Deduplication

    func testBoundedDeduplicationByHashAndWindow() throws {
        let store = try makeStore(config: ObservationStoreConfiguration(dedupWindowSeconds: 60))
        let time0 = Date(timeIntervalSince1970: 1_000)

        let obs1 = makeObservation(
            id: "obs-1",
            windowID: 10,
            text: "Same content fixture",
            generation: 1,
            observedAt: time0
        )
        let res1 = try store.ingestApproved(obs1)
        XCTAssertEqual(res1, .inserted(obs1))
        XCTAssertEqual(try store.count(), 1)

        // Repeated observation with same content and window within window
        let obs2 = makeObservation(
            id: "obs-2",
            windowID: 10,
            text: "Same content fixture",
            generation: 2,
            observedAt: time0.addingTimeInterval(10)
        )
        let res2 = try store.ingestApproved(obs2)
        XCTAssertEqual(res2, .deduplicated(existingID: "obs-1"))
        XCTAssertEqual(try store.count(), 1)

        // Changed content creates a new observation
        let obs3 = makeObservation(
            id: "obs-3",
            windowID: 10,
            text: "Different content fixture",
            generation: 3,
            observedAt: time0.addingTimeInterval(20)
        )
        let res3 = try store.ingestApproved(obs3)
        XCTAssertEqual(res3, .inserted(obs3))
        XCTAssertEqual(try store.count(), 2)

        // Same content in different window creates a new observation
        let obs4 = makeObservation(
            id: "obs-4",
            windowID: 20,
            text: "Same content fixture",
            generation: 1,
            observedAt: time0.addingTimeInterval(25)
        )
        let res4 = try store.ingestApproved(obs4)
        XCTAssertEqual(res4, .inserted(obs4))
        XCTAssertEqual(try store.count(), 3)
    }

    // MARK: - 3. Stable Source and Revision Ownership

    func testStableSourceAndRevisionOwnership() throws {
        let store = try makeStore()
        let srcKey = ObservationStore.sourceKey(bundleID: "com.apple.TextEdit", windowID: 55)

        // Ingest revision 10
        let obsRev10 = makeObservation(
            windowID: 55,
            text: "Revision 10 text",
            generation: 10
        )
        let res1 = try store.ingestApproved(obsRev10)
        XCTAssertEqual(res1, .inserted(obsRev10))
        XCTAssertEqual(try store.latestRevision(for: srcKey), 10)

        // Stale revision 8 is rejected
        let obsRev8 = makeObservation(
            windowID: 55,
            text: "Stale revision 8 text",
            generation: 8
        )
        let res2 = try store.ingestApproved(obsRev8)
        XCTAssertEqual(res2, .rejected(.staleRevision(incoming: 8, current: 10)))

        // Forward revision 12 is accepted
        let obsRev12 = makeObservation(
            windowID: 55,
            text: "New revision 12 text",
            generation: 12
        )
        let res3 = try store.ingestApproved(obsRev12)
        XCTAssertEqual(res3, .inserted(obsRev12))
        XCTAssertEqual(try store.latestRevision(for: srcKey), 12)
    }

    // MARK: - 4. Bounded TTL & Retention Pruning

    func testBoundedRetentionAndTTLPruning() throws {
        let config = ObservationStoreConfiguration(maxObservations: 3, ttl: 3600)
        let store = try makeStore(config: config)
        let baseTime = Date(timeIntervalSince1970: 10_000)

        // Ingest 3 observations with distinct multi-character tokens
        let tags = ["alpha", "bravo", "charlie"]
        for i in 1...3 {
            let obs = makeObservation(
                id: "obs-\(i)",
                windowID: UInt32(i),
                text: "Observation item \(tags[i - 1])",
                generation: UInt64(i),
                observedAt: baseTime.addingTimeInterval(Double(i * 10))
            )
            let res = try store.ingestApproved(obs)
            XCTAssertEqual(res, .inserted(obs))
        }
        XCTAssertEqual(try store.count(), 3)

        // 4th observation exceeds capacity (maxObservations: 3), oldest (obs-1) must be pruned
        let obs4 = makeObservation(
            id: "obs-4",
            windowID: 4,
            text: "Observation item delta",
            generation: 4,
            observedAt: baseTime.addingTimeInterval(40)
        )
        let res4 = try store.ingestApproved(obs4)
        XCTAssertEqual(res4, .inserted(obs4))
        XCTAssertEqual(try store.count(), 3)

        // obs-1 was evicted
        XCTAssertNil(try store.observation(id: "obs-1"))
        XCTAssertNotNil(try store.observation(id: "obs-2"))
        XCTAssertNotNil(try store.observation(id: "obs-3"))
        XCTAssertNotNil(try store.observation(id: "obs-4"))

        // FTS search reflects eviction
        let search1 = try store.search(query: "alpha")
        XCTAssertTrue(search1.isEmpty)
        let search4 = try store.search(query: "delta")
        XCTAssertEqual(search4.first?.id, "obs-4")

        // Expiry pruning: advance time past TTL (3600s)
        let futureTime = baseTime.addingTimeInterval(4000)
        let stats = try store.enforceRetention(now: futureTime)
        XCTAssertEqual(stats.expiredCount, 3)
        XCTAssertEqual(try store.count(), 0)
    }

    // MARK: - 5. Cascading Forgetting

    func testCascadingForgettingObservationRemovesDerivedRecordsAndWorkspaces() throws {
        let store = try makeStore()

        let obs = makeObservation(
            id: "obs-source-1",
            text: "Meeting notes on quarterly goals"
        )
        try store.ingestApproved(obs)
        XCTAssertEqual(try store.count(), 1)

        // Register derivation to memory record
        let recordID = "rec-derived-100"
        try store.recordDerivation(observationID: obs.id, derivedRecordID: recordID)
        XCTAssertEqual(try store.derivedRecordIDs(for: obs.id), [recordID])
        XCTAssertEqual(try store.observationIDs(for: recordID), [obs.id])

        // Forget the observation
        try store.forgetObservation(id: obs.id)

        // 1. Observation removed
        XCTAssertNil(try store.observation(id: obs.id))
        XCTAssertEqual(try store.count(), 0)

        // 2. FTS entry removed
        XCTAssertTrue(try store.search(query: "quarterly").isEmpty)

        // 3. Tombstone is recorded
        XCTAssertTrue(try store.isForgotten(observationID: obs.id))
        XCTAssertTrue(try store.isForgotten(contentHash: obs.contentHash))

        // 4. Cannot be resurrected
        let resurrectResult = try store.ingestApproved(obs)
        XCTAssertEqual(resurrectResult, .rejected(.forgotten))
        XCTAssertEqual(try store.count(), 0)
    }

    func testCascadingForgettingRecordRemovesLinkedObservations() throws {
        let store = try makeStore()

        let obs1 = makeObservation(id: "obs-link-1", text: "First linked observation")
        let obs2 = makeObservation(id: "obs-link-2", text: "Second linked observation")
        try store.ingestApproved(obs1)
        try store.ingestApproved(obs2)
        XCTAssertEqual(try store.count(), 2)

        let recordID = "record-parent-1"
        try store.recordDerivation(observationID: obs1.id, derivedRecordID: recordID)
        try store.recordDerivation(observationID: obs2.id, derivedRecordID: recordID)

        // Forgetting record cascades removal of both observations
        try store.forgetRecord(id: recordID)

        XCTAssertNil(try store.observation(id: obs1.id))
        XCTAssertNil(try store.observation(id: obs2.id))
        XCTAssertEqual(try store.count(), 0)
        XCTAssertTrue(try store.isForgotten(observationID: obs1.id))
        XCTAssertTrue(try store.isForgotten(observationID: obs2.id))
    }

    func testBrainStoreForgetRecordPurgesRecordWorkspaces() throws {
        let brainDBURL = tempDir.appendingPathComponent("brain-workspace-forget.sqlite")
        let brainStore = try BrainStore(url: brainDBURL)

        let record = try brainStore.createNote(title: "Architecture Note", body: "Detailed system design for cascade")
        let brief = BriefEngine.preview(record: record)
        let hash = MemoryRecord.digest(record.body)
        let workspace = RecordWorkspace(recordID: record.id, sourceHash: hash, brief: brief)
        try brainStore.saveWorkspace(workspace, for: record)

        // Verify workspace is saved
        XCTAssertNotNil(try brainStore.workspace(for: record))

        // Forget the record
        try brainStore.forgetRecord(id: record.id)

        // Verify memory record is gone
        XCTAssertTrue(try brainStore.records().isEmpty)

        // Verify record_workspaces table has no leaked row
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(brainDBURL.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM record_workspaces WHERE record_id=?", -1, &stmt, nil), SQLITE_OK)
        _ = record.id.withCString { sqlite3_bind_text(stmt, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        let remainingWorkspaces = sqlite3_column_int(stmt, 0)
        sqlite3_finalize(stmt)
        XCTAssertEqual(remainingWorkspaces, 0, "record_workspaces must be purged upon forgetting record")
    }

    func testObservationStoreForgetObservationPurgesWorkspacesInCompanionBrainStore() throws {
        let brainDBURL = tempDir.appendingPathComponent("brain-companion.sqlite")
        let brainStore = try BrainStore(url: brainDBURL)
        let obsStore = try ObservationStore(brainStore: brainStore, companion: true)

        let text = "Unique screen observation content for workspace linking"
        let contentHash = ScreenObservation.hash(text)
        let obs = makeObservation(id: "obs-companion-1", text: text)
        try obsStore.ingestApproved(obs)
        XCTAssertEqual(try obsStore.count(), 1)

        // Create a record and workspace in BrainStore matching this observation content
        let note = try brainStore.createNote(title: "Derived Note", body: text)
        try obsStore.recordDerivation(observationID: obs.id, derivedRecordID: note.id)

        let brief = BriefEngine.preview(record: note)
        let workspace = RecordWorkspace(recordID: note.id, sourceHash: contentHash, brief: brief)
        try brainStore.saveWorkspace(workspace, for: note)
        XCTAssertNotNil(try brainStore.workspace(for: note))

        // Forget the observation in ObservationStore -> cascades to BrainStore note and workspaces
        try obsStore.forgetObservation(id: obs.id)

        XCTAssertEqual(try obsStore.count(), 0)
        XCTAssertTrue(try brainStore.records().isEmpty)

        // Verify companion BrainStore record_workspaces is completely purged of this contentHash and note.id
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(brainDBURL.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM record_workspaces WHERE record_id=? OR source_hash=?", -1, &stmt, nil), SQLITE_OK)
        _ = note.id.withCString { sqlite3_bind_text(stmt, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        _ = contentHash.withCString { sqlite3_bind_text(stmt, 2, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        let count = sqlite3_column_int(stmt, 0)
        sqlite3_finalize(stmt)
        XCTAssertEqual(count, 0, "Companion BrainStore record_workspaces must be purged when observation is forgotten")
    }

    // MARK: - 6. Cross-App Privacy & Secret Suppression

    func testCrossAppPrivacyAndSecretSuppression() throws {
        let store = try makeStore()

        // 1. Known secret marker in text
        let secretObs1 = makeObservation(text: "Authorization: Bearer token-xyz-secret")
        let res1 = try store.ingestApproved(secretObs1)
        if case .rejected(.secretDetected) = res1 {} else {
            XCTFail("Expected secretDetected, got \(res1)")
        }

        // 2. Known secret marker in window title
        let secretObs2 = makeObservation(
            windowTitle: "-----BEGIN PRIVATE KEY-----",
            text: "Public safe text"
        )
        let res2 = try store.ingestApproved(secretObs2)
        if case .rejected(.secretDetected) = res2 {} else {
            XCTFail("Expected secretDetected, got \(res2)")
        }

        // 3. API key marker
        let secretObs3 = makeObservation(text: "Here is sk-proj-1234567890abcdef")
        let res3 = try store.ingestApproved(secretObs3)
        if case .rejected(.secretDetected) = res3 {} else {
            XCTFail("Expected secretDetected, got \(res3)")
        }

        // 4. Sensitive password manager app
        let pwObs = makeObservation(bundleID: "com.agilebits.onepassword7", text: "Safe looking text")
        let res4 = try store.ingestApproved(pwObs)
        XCTAssertEqual(res4, .rejected(.sensitiveApp("com.agilebits.onepassword7")))

        // 5. Terminal app
        let termObs = makeObservation(bundleID: "com.apple.Terminal", text: "echo hello")
        let res5 = try store.ingestApproved(termObs)
        XCTAssertEqual(res5, .rejected(.sensitiveApp("com.apple.Terminal")))

        // 6. Metadata: secureField
        let metaSecure = ScreenContextMetadata(
            bundleID: "com.apple.TextEdit",
            windowID: 1,
            secureField: true,
            appAllowed: true
        )
        let secureObs = makeObservation()
        let res6 = try store.ingestApproved(secureObs, metadata: metaSecure)
        XCTAssertEqual(res6, .rejected(.secureField))

        // 7. Metadata: private browser window
        let metaPrivateBrowser = ScreenContextMetadata(
            bundleID: "com.apple.Safari",
            windowID: 2,
            browserURL: URL(string: "https://example.com"),
            privateWindowKnown: true,
            isPrivateWindow: true,
            secureField: false,
            appAllowed: true
        )
        let privBrowserObs = makeObservation(bundleID: "com.apple.Safari")
        let res7 = try store.ingestApproved(privBrowserObs, metadata: metaPrivateBrowser)
        XCTAssertEqual(res7, .rejected(.privateBrowserWindow))

        // 8. Metadata: unknown browser privacy
        let metaUnknownBrowser = ScreenContextMetadata(
            bundleID: "com.apple.Safari",
            windowID: 3,
            browserURL: URL(string: "https://example.com"),
            privateWindowKnown: false,
            isPrivateWindow: nil,
            secureField: false,
            appAllowed: true
        )
        let unkBrowserObs = makeObservation(bundleID: "com.apple.Safari")
        let res8 = try store.ingestApproved(unkBrowserObs, metadata: metaUnknownBrowser)
        XCTAssertEqual(res8, .rejected(.browserPrivacyUnknown))

        // Ensure none of the rejected observations were persisted
        XCTAssertEqual(try store.count(), 0)
    }

    // MARK: - 7. No Images Persisted & User Database Protection

    func testNoImagesPersistedAndNeverWriteUserDatabase() throws {
        let store = try makeStore()
        let obs = makeObservation(text: "Text only observation")
        try store.ingestApproved(obs)

        // Verify no image files created on disk
        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "tiff", "heic", "webp", "bmp"]
        for file in files {
            let ext = (file as NSString).pathExtension.lowercased()
            XCTAssertFalse(imageExtensions.contains(ext), "Image file found: \(file)")
        }

        // Test path validation rejects user databases and system paths
        let forbiddenPaths = [
            "/Users/someuser/Library/Messages/chat.db",
            "/Users/someuser/Library/Safari/History.db",
            "/Users/someuser/Library/Mail/V10/MailData/Envelope Index",
            "/System/Library/test.db",
            "/usr/local/test.db",
            "/Library/Keychains/login.keychain-db"
        ]

        for path in forbiddenPaths {
            let url = URL(fileURLWithPath: path)
            XCTAssertThrowsError(try ObservationStore.validateStoreURL(url)) { error in
                guard case ObservationStoreError.invalidStorePath = error else {
                    XCTFail("Expected invalidStorePath for \(path), got \(error)")
                    return
                }
            }
            XCTAssertThrowsError(try ObservationStore(url: url))
        }
    }

    // MARK: - 8. SQLite Archiving Compatibility with BrainStore

    func testSQLiteArchivingCompatibilityWithBrainStore() throws {
        let brainDataDir = tempDir.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: brainDataDir, withIntermediateDirectories: true)
        let brainDBURL = brainDataDir.appendingPathComponent("memory.sqlite")
        let brainStore = try BrainStore(url: brainDBURL)

        // Open ObservationStore on the same database file (shared tables)
        let obsStore = try ObservationStore(brainStore: brainStore, companion: false)

        // Ingest observation into ObservationStore
        let obs = makeObservation(
            id: "obs-integrated-1",
            text: "Meeting notes for quarterly launch"
        )
        let obsResult = try obsStore.ingestApproved(obs)
        XCTAssertEqual(obsResult, .inserted(obs))

        // Ingest note into BrainStore
        let note = try brainStore.createNote(title: "Architecture Plan", body: "Detailed system design")
        XCTAssertEqual(try brainStore.records().count, 1)

        // Link observation to the BrainStore note
        try obsStore.recordDerivation(observationID: obs.id, derivedRecordID: note.id)

        // Both stores function concurrently
        let obsHits = try obsStore.search(query: "quarterly")
        XCTAssertEqual(obsHits.count, 1)
        let brainHits = try brainStore.search("Architecture")
        XCTAssertEqual(brainHits.count, 1)

        // Export portable archive via PortableArchive (verifies existing archiving compatibility)
        let exportsDir = tempDir.appendingPathComponent("exports", isDirectory: true)
        let restoresDir = tempDir.appendingPathComponent("restores", isDirectory: true)
        try FileManager.default.createDirectory(at: exportsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: restoresDir, withIntermediateDirectories: true)

        let archiveURL = try brainStore.createPortableArchive(in: exportsDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))

        // Restore archive
        let restoredURL = try PortableArchive.restore(from: archiveURL, in: restoresDir)
        let restoredDB = restoredURL.appendingPathComponent("memory.sqlite")
        let restoredBrain = try BrainStore(url: restoredDB)
        XCTAssertEqual(try restoredBrain.records().count, 1)

        // Cascading forget: forgetting observation also removes linked BrainStore note
        try obsStore.forgetObservation(id: obs.id)
        XCTAssertEqual(try obsStore.count(), 0)
        XCTAssertEqual(try brainStore.records().count, 0)
    }

    // MARK: - 9. Search and Multilingual / Ukrainian Support

    func testFullTextSearchWithUkrainianText() throws {
        let store = try makeStore()

        let obs1 = makeObservation(
            id: "ukr-1",
            windowTitle: "Робочі нотатки",
            text: "Синхронізація планів релізу та тестування інтерфейсу"
        )
        let obs2 = makeObservation(
            id: "ukr-2",
            windowTitle: "Зустріч розробників",
            text: "Обговорення локальної мовної моделі та конфіденційності даних"
        )
        try store.ingestApproved(obs1)
        try store.ingestApproved(obs2)

        let searchRelease = try store.search(query: "тестування")
        XCTAssertEqual(searchRelease.count, 1)
        XCTAssertEqual(searchRelease.first?.id, "ukr-1")

        let searchModel = try store.search(query: "конфіденційності")
        XCTAssertEqual(searchModel.count, 1)
        XCTAssertEqual(searchModel.first?.id, "ukr-2")

        // Search with quotes and special characters must not throw syntax errors
        let searchSpecial = try store.search(query: "релізу! \"@#$%\"")
        XCTAssertEqual(searchSpecial.count, 1)
    }

    // MARK: - 10. Context Envelope Validation

    func testContextEnvelopeValidation() throws {
        let store = try makeStore()
        let now = Date(timeIntervalSince1970: 5_000)

        let obs = makeObservation(
            windowID: 99,
            generation: 1,
            observedAt: now
        )

        // Valid envelope
        let validEnvelope = ContextEnvelope(
            sourceIDs: ["com.apple.TextEdit:99"],
            revision: 1,
            sessionID: "session-1",
            windowID: 99,
            observedAt: now,
            expiresAt: now.addingTimeInterval(300),
            privacyScope: .localOnly
        )
        let validRes = try store.ingestApproved(obs, envelope: validEnvelope)
        XCTAssertEqual(validRes, .inserted(obs))

        // Envelope with wrong window ID
        let wrongWindowEnvelope = ContextEnvelope(
            sourceIDs: ["com.apple.TextEdit:99"],
            revision: 2,
            sessionID: "session-1",
            windowID: 100,
            observedAt: now,
            expiresAt: now.addingTimeInterval(300),
            privacyScope: .localOnly
        )
        let obs2 = makeObservation(
            id: "obs-2",
            windowID: 99,
            generation: 2,
            observedAt: now.addingTimeInterval(1)
        )
        let wrongRes = try store.ingestApproved(obs2, envelope: wrongWindowEnvelope)
        if case .rejected(.policyDenied) = wrongRes {} else {
            XCTFail("Expected policyDenied for window mismatch, got \(wrongRes)")
        }
    }
}
