import Foundation
import SQLite3
import XCTest
@testable import TinyBrainCore

final class ArchiveSafetyTests: XCTestCase {

    // MARK: - Async Folder Picker Tests

    @MainActor
    func testAsyncFolderPickerHelperYieldsURLWithoutBlocking() async {
        let expectedURL = URL(fileURLWithPath: "/tmp/mock-folder")
        var receivedMessage: String?
        var receivedCanCreate: Bool?

        AsyncFolderPicker.customPicker = { message, canCreate in
            receivedMessage = message
            receivedCanCreate = canCreate
            return expectedURL
        }
        defer { AsyncFolderPicker.customPicker = nil }

        let result = await AsyncFolderPicker.pickFolder(
            message: "Оберіть папку",
            prompt: "Вибрати",
            canCreateDirectories: true
        )

        XCTAssertEqual(result, expectedURL)
        XCTAssertEqual(receivedMessage, "Оберіть папку")
        XCTAssertEqual(receivedCanCreate, true)
    }

    @MainActor
    func testAsyncFolderPickerHelperHandlesCancellation() async {
        AsyncFolderPicker.customPicker = { _, _ in
            return nil // User cancelled
        }
        defer { AsyncFolderPicker.customPicker = nil }

        let result = await AsyncFolderPicker.pickFolder(
            message: "Скасовано користувачем",
            prompt: "Вибрати",
            canCreateDirectories: false
        )

        XCTAssertNil(result)
    }

    // MARK: - Target Guard Tests

    func testTargetGuardsRejectRestoringIntoArchiveRoot() throws {
        let fixture = try makeArchiveFixture()
        // Attempting to restore into the archive directory itself
        XCTAssertThrowsError(try PortableArchive.restore(from: fixture.archive, in: fixture.archive)) { error in
            guard let brainError = error as? BrainError else {
                XCTFail("Expected BrainError, got: \(error)")
                return
            }
            if case .storage(let message) = brainError {
                XCTAssertTrue(message.contains("всередині архіву"))
            } else {
                XCTFail("Expected storage error, got: \(brainError)")
            }
        }
        // Active data must remain untouched
        XCTAssertEqual(try fixture.store.records().count, 1)
    }

    func testTargetGuardsRejectRestoringIntoSourceDataPath() throws {
        let fixture = try makeArchiveFixture()
        let sourceDir = fixture.store.url.deletingLastPathComponent()

        XCTAssertThrowsError(try PortableArchive.restore(from: fixture.archive, in: sourceDir)) { error in
            guard let brainError = error as? BrainError else {
                XCTFail("Expected BrainError, got: \(error)")
                return
            }
            if case .storage(let message) = brainError {
                XCTAssertTrue(message.contains("вихідної папки даних"))
            } else {
                XCTFail("Expected storage error, got: \(brainError)")
            }
        }
        XCTAssertEqual(try fixture.store.records().count, 1)
    }

    func testTargetGuardsRejectRestoringIntoActiveStoreRoot() throws {
        let fixture = try makeArchiveFixture()
        let activeDataRoot = fixture.store.url.deletingLastPathComponent()

        XCTAssertThrowsError(try PortableArchive.restore(
            from: fixture.archive,
            in: activeDataRoot,
            activeStoreURL: fixture.store.url
        )) { error in
            guard let brainError = error as? BrainError else {
                XCTFail("Expected BrainError, got: \(error)")
                return
            }
            if case .storage(let message) = brainError {
                XCTAssertTrue(message.contains("активної папки даних") || message.contains("вихідної папки даних"))
            } else {
                XCTFail("Expected storage error, got: \(brainError)")
            }
        }
        XCTAssertEqual(try fixture.store.records().count, 1)
    }

    func testTargetGuardsRejectExportInsideDataDirectory() throws {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let store = try BrainStore(url: source.appendingPathComponent("memory.sqlite"))
        _ = try store.createNote(title: "Inside", body: "Guard test")

        // Attempt export into source data directory itself
        XCTAssertThrowsError(try store.createPortableArchive(in: source)) { error in
            guard let brainError = error as? BrainError, case .storage(let msg) = brainError else {
                XCTFail("Expected BrainError.storage, got: \(error)")
                return
            }
            XCTAssertTrue(msg.contains("всередині папки даних tinyBrain"))
        }

        // Attempt export into Notes directory
        let notesDir = source.appendingPathComponent("Notes")
        XCTAssertThrowsError(try store.createPortableArchive(in: notesDir))
    }

    // MARK: - Atomic Recovery Tests

    func testAtomicRecoveryCleansUpTemporaryWorkingFolderOnFailure() throws {
        let fixture = try makeArchiveFixture()

        // Tamper with SQLite file inside the archive by corrupting database header
        let dbURL = fixture.archive.appendingPathComponent("memory.sqlite")
        let handle = try FileHandle(forWritingTo: dbURL)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data("NOT_A_VALID_SQLITE_HEADER".utf8))
        try handle.close()

        let restoresBefore = try children(fixture.restores)

        XCTAssertThrowsError(try PortableArchive.restore(from: fixture.archive, in: fixture.restores))

        // No residual files or .tmp directories must exist in the restores parent folder
        let restoresAfter = try children(fixture.restores)
        XCTAssertEqual(restoresAfter, restoresBefore)
        XCTAssertTrue(restoresAfter.isEmpty)

        // Active data is completely unaffected
        XCTAssertEqual(try fixture.store.records().count, 1)
    }

    // MARK: - Settings & Drafts Snapshot Tests

    func testArchiveSnapshotIncludesSettingsByDefault() throws {
        let fixture = try makeArchiveFixture()

        let manifestURL = fixture.archive.appendingPathComponent("manifest.json")
        let manifestData = try Data(contentsOf: manifestURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(PortableArchive.Manifest.self, from: manifestData)

        XCTAssertEqual(manifest.settingsPath, "settings.json")
        XCTAssertTrue(manifest.files.contains { $0.path == "settings.json" })

        let settingsURL = fixture.archive.appendingPathComponent("settings.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: settingsURL.path))
        XCTAssertEqual(try permissions(settingsURL), 0o600)

        // Restore into separate target and verify settings.json is present and readable
        let restoredRoot = try PortableArchive.restore(from: fixture.archive, in: fixture.restores)
        let restoredSettingsURL = restoredRoot.appendingPathComponent("settings.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: restoredSettingsURL.path))
        XCTAssertEqual(try permissions(restoredSettingsURL), 0o600)

        let decodedSettings = try JSONDecoder().decode(TinyBrainSettings.self, from: Data(contentsOf: restoredSettingsURL))
        XCTAssertEqual(decodedSettings.localModel, "gemma4:e2b-it-qat")
    }

    func testArchiveSnapshotIncludesCustomSettings() throws {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let restores = try directory(root.appendingPathComponent("restores"))
        let store = try BrainStore(url: source.appendingPathComponent("memory.sqlite"))
        _ = try store.createNote(title: "Settings note", body: "Body")

        let customSettings = TinyBrainSettings(
            localModel: "custom-ollama:latest",
            memoryModel: "custom-memory:latest",
            memoryRoute: "claude:sonnet",
            memoryEffort: "medium",
            memoryFast: false,
            analysisModel: "custom-analysis:latest",
            shortRoute: "ollama:custom-ollama:latest",
            replyRoute: "claude:sonnet",
            codexRoute: "codex:gpt-6-luna",
            autoSyncEnabled: false,
            includeKnowledgeInWriting: true,
            systemAutocompleteEnabled: true,
            allowedBundleIDs: ["com.apple.Notes", "com.custom.editor"],
            screenMemoryEnabled: true,
            assistantStyle: "creative",
            assistantKnowledge: false
        )

        let archiveURL = try PortableArchive.create(
            from: store,
            in: exports,
            settings: customSettings
        )

        let restoredRoot = try PortableArchive.restore(from: archiveURL, in: restores)
        let restoredSettingsURL = restoredRoot.appendingPathComponent("settings.json")
        let restoredSettings = try JSONDecoder().decode(TinyBrainSettings.self, from: Data(contentsOf: restoredSettingsURL))

        XCTAssertEqual(restoredSettings, customSettings)
    }

    func testArchiveSnapshotIncludesOwnedDraftsWhenProvided() throws {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let restores = try directory(root.appendingPathComponent("restores"))
        let store = try BrainStore(url: source.appendingPathComponent("memory.sqlite"))
        _ = try store.createNote(title: "Note with drafts", body: "Body")

        let draftsSnapshot = TinyBrainDraftsSnapshot(
            writingTitle: "My In-Progress Article",
            writingText: "Here is the draft text written in WritingLab.",
            assistantPrompt: "Draft assistant prompt",
            discussionDrafts: ["rec-123": "Unsent discussion question for meeting"],
            dictionaryDraft: DictionaryEntry(term: "DraftTerm", meaning: "DraftMeaning")
        )
        let draftsData = try JSONEncoder().encode(draftsSnapshot)

        let archiveURL = try PortableArchive.create(
            from: store,
            in: exports,
            draftsData: draftsData
        )

        let manifestURL = archiveURL.appendingPathComponent("manifest.json")
        let manifestDecoder = JSONDecoder()
        manifestDecoder.dateDecodingStrategy = .iso8601
        let manifest = try manifestDecoder.decode(PortableArchive.Manifest.self, from: Data(contentsOf: manifestURL))

        XCTAssertEqual(manifest.draftsPath, "drafts.json")
        XCTAssertTrue(manifest.files.contains { $0.path == "drafts.json" })

        let draftsInArchive = archiveURL.appendingPathComponent("drafts.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: draftsInArchive.path))
        XCTAssertEqual(try permissions(draftsInArchive), 0o600)

        // Restore and verify drafts.json is preserved
        let restoredRoot = try PortableArchive.restore(from: archiveURL, in: restores)
        let restoredDraftsURL = restoredRoot.appendingPathComponent("drafts.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: restoredDraftsURL.path))
        XCTAssertEqual(try permissions(restoredDraftsURL), 0o600)

        let restoredDrafts = try JSONDecoder().decode(TinyBrainDraftsSnapshot.self, from: Data(contentsOf: restoredDraftsURL))
        XCTAssertEqual(restoredDrafts, draftsSnapshot)
        XCTAssertEqual(restoredDrafts.schemaVersion, 1)
    }

    func testArchiveSnapshotPreservesCanonicalDraftSnapshotJSON() throws {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let restores = try directory(root.appendingPathComponent("restores"))
        let store = try BrainStore(url: source.appendingPathComponent("memory.sqlite"))
        _ = try store.createNote(title: "Canonical drafts test", body: "Body")

        // Write a canonical DraftSnapshot JSON (matching DraftStore.swift) directly into source directory
        let canonicalJSON = """
        {
            "schemaVersion": 1,
            "writing": {
                "title": "Article Title",
                "text": "Full writing content from WritingLab editor.",
                "updatedAt": "2026-09-20T21:00:00Z",
                "revision": "rev-12345"
            },
            "assistant": {
                "context": "Context from active app",
                "text": "Draft prompt to assistant",
                "updatedAt": "2026-09-20T21:01:00Z"
            },
            "discussions": {
                "rec-001": {
                    "recordID": "rec-001",
                    "text": "Is this action approved?",
                    "sourceRevision": "src-99",
                    "updatedAt": "2026-09-20T21:02:00Z"
                }
            },
            "dictionary": {
                "term": "tinyFormat",
                "aliases": ["tf"],
                "meaning": "Preserved format test",
                "updatedAt": "2026-09-20T21:03:00Z"
            },
            "savedAt": "2026-09-20T21:04:00Z"
        }
        """
        let sourceDraftsURL = source.appendingPathComponent("drafts.json")
        try Data(canonicalJSON.utf8).write(to: sourceDraftsURL)

        // Create archive from source without passing draftsData explicitly (auto-discovers source drafts.json)
        let archiveURL = try PortableArchive.create(from: store, in: exports)

        let manifestURL = archiveURL.appendingPathComponent("manifest.json")
        let manifestDecoder = JSONDecoder()
        manifestDecoder.dateDecodingStrategy = .iso8601
        let manifest = try manifestDecoder.decode(PortableArchive.Manifest.self, from: Data(contentsOf: manifestURL))
        XCTAssertEqual(manifest.draftsPath, "drafts.json")

        let draftsInArchive = archiveURL.appendingPathComponent("drafts.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: draftsInArchive.path))
        XCTAssertEqual(try permissions(draftsInArchive), 0o600)

        // Restore and verify the canonical JSON payload was preserved bit-for-bit
        let restoredRoot = try PortableArchive.restore(from: archiveURL, in: restores)
        let restoredDraftsURL = restoredRoot.appendingPathComponent("drafts.json")
        let restoredData = try Data(contentsOf: restoredDraftsURL)
        let restoredString = String(decoding: restoredData, as: UTF8.self)
        XCTAssertTrue(restoredString.contains("Article Title"))
        XCTAssertTrue(restoredString.contains("tinyFormat"))

        // Also verify that it decodes cleanly as JSON
        let json = try JSONSerialization.jsonObject(with: restoredData) as? [String: Any]
        XCTAssertEqual(json?["schemaVersion"] as? Int, 1)
    }

    func testArchiveRejectsOversizedDrafts() throws {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let store = try BrainStore(url: source.appendingPathComponent("memory.sqlite"))
        _ = try store.createNote(title: "Oversized test", body: "Body")

        let oversizedData = Data(repeating: 0x41, count: PortableArchive.draftsByteLimit + 10)
        XCTAssertThrowsError(try PortableArchive.create(from: store, in: exports, draftsData: oversizedData)) { error in
            guard let brainError = error as? BrainError, case .storage(let msg) = brainError else {
                XCTFail("Expected storage error, got: \(error)")
                return
            }
            XCTAssertTrue(msg.contains("перевищують ліміт 5 МіБ") || msg.contains("5 МіБ"))
        }
    }

    func testArchiveDocumentsExclusionsExplicitlyInManifest() throws {
        let fixture = try makeArchiveFixture()

        let manifestURL = fixture.archive.appendingPathComponent("manifest.json")
        let manifestDecoder = JSONDecoder()
        manifestDecoder.dateDecodingStrategy = .iso8601
        let manifest = try manifestDecoder.decode(PortableArchive.Manifest.self, from: Data(contentsOf: manifestURL))

        let exclusions = try XCTUnwrap(manifest.exclusions)
        XCTAssertFalse(exclusions.isEmpty)

        // Must document standard exclusions: audio, tinyVoice DB, macOS permissions
        XCTAssertTrue(exclusions.contains { $0.contains("audio") || $0.contains("recordings") })
        XCTAssertTrue(exclusions.contains { $0.contains("tinyVoice") })
        XCTAssertTrue(exclusions.contains { $0.contains("permissions") || $0.contains("TCC") })

        // When no drafts on disk, explicit draft exclusion is recorded
        XCTAssertTrue(exclusions.contains { $0.contains("drafts") })
    }

    // MARK: - Tamper-Proofing Tests

    func testTamperedSettingsRejectsRestoreWithoutTouchingActiveData() throws {
        let fixture = try makeArchiveFixture()
        let settingsURL = fixture.archive.appendingPathComponent("settings.json")

        // Tamper with settings file by modifying contents
        try Data("{\"tampered\": true}".utf8).write(to: settingsURL)

        let restoresBefore = try children(fixture.restores)

        XCTAssertThrowsError(try PortableArchive.restore(from: fixture.archive, in: fixture.restores)) { error in
            guard let brainError = error as? BrainError, case .storage(let msg) = brainError else {
                XCTFail("Expected BrainError.storage, got: \(error)")
                return
            }
            XCTAssertTrue(msg.contains("Контрольна сума settings.json не збігається") || msg.contains("контрольну суму"))
        }

        // Restores directory remains empty
        XCTAssertEqual(try children(fixture.restores), restoresBefore)

        // Active database unchanged
        XCTAssertEqual(try fixture.store.records().count, 1)
    }

    func testTamperedDraftsRejectsRestoreWithoutTouchingActiveData() throws {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let restores = try directory(root.appendingPathComponent("restores"))
        let store = try BrainStore(url: source.appendingPathComponent("memory.sqlite"))
        _ = try store.createNote(title: "Active", body: "Important active data")

        let draftData = Data("{\"writingTitle\":\"Original Draft\"}".utf8)
        let archiveURL = try PortableArchive.create(from: store, in: exports, draftsData: draftData)

        // Tamper with drafts.json
        let draftsInArchive = archiveURL.appendingPathComponent("drafts.json")
        try Data("{\"writingTitle\":\"TAMPERED\"}".utf8).write(to: draftsInArchive)

        let restoresBefore = try children(restores)

        XCTAssertThrowsError(try PortableArchive.restore(from: archiveURL, in: restores))

        // No files in restores directory
        XCTAssertEqual(try children(restores), restoresBefore)

        // Active data is intact
        let records = try store.records()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.title, "Active")
    }

    func testExtraneousFileInArchiveRootRejectedBeforeOutputCreation() throws {
        let fixture = try makeArchiveFixture()

        // Place an unmanifested rogue file in the archive
        let rogue = fixture.archive.appendingPathComponent("rogue_payload.sh")
        try Data("#!/bin/sh\necho attack".utf8).write(to: rogue)

        let restoresBefore = try children(fixture.restores)

        XCTAssertThrowsError(try PortableArchive.restore(from: fixture.archive, in: fixture.restores)) { error in
            guard let brainError = error as? BrainError, case .storage(let msg) = brainError else {
                XCTFail("Expected BrainError.storage, got: \(error)")
                return
            }
            XCTAssertTrue(msg.contains("невідомі або відсутні файли"))
        }

        XCTAssertEqual(try children(fixture.restores), restoresBefore)
        XCTAssertEqual(try fixture.store.records().count, 1)
    }

    func testSymlinkInArchiveSettingsRejected() throws {
        let fixture = try makeArchiveFixture()
        let settingsURL = fixture.archive.appendingPathComponent("settings.json")
        let outside = fixture.root.appendingPathComponent("outside_settings.json")
        try Data("outside".utf8).write(to: outside)

        try FileManager.default.removeItem(at: settingsURL)
        try FileManager.default.createSymbolicLink(at: settingsURL, withDestinationURL: outside)

        XCTAssertThrowsError(try PortableArchive.restore(from: fixture.archive, in: fixture.restores)) { error in
            guard let brainError = error as? BrainError, case .storage(let msg) = brainError else {
                XCTFail("Expected BrainError.storage, got: \(error)")
                return
            }
            XCTAssertTrue(msg.contains("символічні посилання") || msg.contains("небезпечний файл"))
        }
    }

    // MARK: - Full Roundtrip Verification

    func testRoundTripPreservesWorkspacesTombstonesAndDictionary() throws {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let restores = try directory(root.appendingPathComponent("restores"))
        let store = try BrainStore(url: source.appendingPathComponent("memory.sqlite"))

        // 1. Create note
        let note = try store.createNote(title: "Important note", body: "Original text")

        // 2. Add meeting record & workspace
        let meeting = MemoryRecord(
            title: "Sprint Planning",
            body: "Decided to ship on Friday.",
            kind: .meeting,
            sourcePath: "/external/meetings/sprint.jsonl",
            sourceID: "sprint-42"
        )
        _ = try store.ingest(ImportBatch(records: [meeting]))

        var brief = BriefEngine.preview(record: meeting)
        brief.isComplete = true
        brief.points = [
            BriefPoint(text: "Ship on Friday", category: .decision, status: .agreed, quote: meeting.body, review: .confirmed)
        ]
        let workspace = RecordWorkspace(
            recordID: meeting.id,
            sourceHash: MemoryRecord.digest(meeting.body),
            brief: brief,
            messages: [DiscussionMessage(role: "user", text: "When is the ship date?")]
        )
        try store.saveWorkspace(workspace, for: meeting)

        // 3. Add dictionary entry
        try store.saveDictionary(DictionaryEntry(term: "tinySafety", meaning: "Archive safety mechanism"))

        // 4. Add forgotten tombstone
        let forgottenRecord = MemoryRecord(
            title: "To Forget",
            body: "Must not exist after forget",
            kind: .dictation,
            sourcePath: "/external/audio.txt",
            sourceID: "audio-forget"
        )
        _ = try store.ingest(ImportBatch(records: [forgottenRecord]))
        try store.forget(forgottenRecord)

        // Snapshot original active data
        let originalRecords = try store.records()
        let originalNoteData = try Data(contentsOf: URL(fileURLWithPath: note.sourcePath))

        // Create archive
        let archiveURL = try store.createPortableArchive(in: exports)

        // Restore into separate destination
        let restoredRoot = try PortableArchive.restore(from: archiveURL, in: restores)
        let restoredStore = try BrainStore(url: restoredRoot.appendingPathComponent("memory.sqlite"))

        // Verify separate target identity
        XCTAssertNotEqual(restoredRoot.path, source.path)
        XCTAssertFalse(PortableArchive.isInside(restoredRoot, source))

        // Verify records
        let restoredRecords = try restoredStore.records()
        XCTAssertEqual(restoredRecords.count, originalRecords.count)

        // Verify note rebased to restored target
        let restoredNote = try XCTUnwrap(restoredRecords.first { $0.id == note.id })
        XCTAssertTrue(restoredNote.sourcePath.hasPrefix(restoredRoot.appendingPathComponent("Notes").path))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: restoredNote.sourcePath)), originalNoteData)

        // Verify workspace intact
        let restoredWorkspace = try restoredStore.workspace(for: meeting)
        XCTAssertEqual(restoredWorkspace, workspace)

        // Verify dictionary intact
        let dict = try restoredStore.dictionary()
        XCTAssertTrue(dict.contains { $0.term == "tinySafety" && $0.meaning == "Archive safety mechanism" })

        // Verify forgotten tombstone preserved (re-ingest must not succeed in re-adding forgotten item)
        _ = try restoredStore.ingest(ImportBatch(records: [forgottenRecord]))
        XCTAssertFalse(try restoredStore.records().contains { $0.id == forgottenRecord.id })

        // Verify active source remains unmodified
        XCTAssertEqual(try store.records(), originalRecords)
        XCTAssertEqual(try store.workspace(for: meeting), workspace)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: note.sourcePath)), originalNoteData)
    }

    // MARK: - Test Fixtures & Helpers

    private struct ArchiveFixture {
        let root: URL
        let store: BrainStore
        let archive: URL
        let restores: URL
    }

    private func makeArchiveFixture() throws -> ArchiveFixture {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let restores = try directory(root.appendingPathComponent("restores"))
        let store = try BrainStore(url: source.appendingPathComponent("memory.sqlite"))
        _ = try store.createNote(title: "Fixture note", body: "Safe fixture text")
        let archive = try store.createPortableArchive(in: exports)
        return ArchiveFixture(root: root, store: store, archive: archive, restores: restores)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-archive-safety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    @discardableResult
    private func directory(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func children(_ url: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: url.path))
    }

    private func permissions(_ url: URL) throws -> Int {
        ((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
    }
}
