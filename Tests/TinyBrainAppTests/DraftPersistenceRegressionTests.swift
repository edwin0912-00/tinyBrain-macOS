import AppKit
import SwiftUI
import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor
final class DraftPersistenceRegressionTests: XCTestCase {

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-draft-persistence-tests-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cleanupDir(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - 1. Atomic Disk Writes & POSIX Permissions

    func testAtomicDiskWritesAndPOSIXPermissions() throws {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let store = DraftStore(dataRoot: dir)
        let fileURL = dir.appendingPathComponent(DraftStore.defaultFileName)

        store.saveWritingDraft(title: "Есе про автономність", text: "Атомарний запис у файлову систему.")
        store.saveAssistantDraft(context: "Контекст запиту", text: "Пропозиція чернетки.")
        store.saveDiscussionDraft(recordID: "rec-100", text: "Питання по пункту 1", sourceRevision: "rev-v1")
        store.saveDictionaryDraft(
            entryID: "term-1",
            originalTerm: "LLM",
            term: "Large Language Model",
            aliases: ["ВММ", "Велика мовна модель"],
            meaning: "Модель глибокого навчання"
        )

        XCTAssertTrue(store.isDirty)
        let saveSuccess = store.save()
        XCTAssertTrue(saveSuccess)
        XCTAssertFalse(store.isDirty)
        XCTAssertNotNil(store.lastSavedAt)

        // Check file exists on disk
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // Verify private 0o600 permissions
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        if let perms = attrs[.posixPermissions] as? NSNumber {
            XCTAssertEqual(perms.intValue & 0o777, 0o600, "Draft file must have private permissions 0o600")
        }

        // Verify no leftover temporary files in directory
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let tmpFiles = contents.filter { $0.hasPrefix(".") && $0.contains(".tmp.") }
        XCTAssertTrue(tmpFiles.isEmpty, "Temporary write files must be cleaned up")

        // Read raw data and verify valid JSON structure
        let rawData = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(DraftSnapshot.self, from: rawData)
        XCTAssertEqual(snapshot.schemaVersion, 1)
        XCTAssertEqual(snapshot.writing?.title, "Есе про автономність")
        XCTAssertEqual(snapshot.assistant?.text, "Пропозиція чернетки.")
        XCTAssertEqual(snapshot.discussions["rec-100"]?.text, "Питання по пункту 1")
        XCTAssertEqual(snapshot.dictionary?.term, "Large Language Model")
    }

    // MARK: - 2. Oversized Refusal & Preservation of Prior Valid Drafts

    func testOversizedRefusalDoesNotDestroyPreviousValidDrafts() {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let store = DraftStore(dataRoot: dir)

        // Step 1: Save valid initial drafts across all domains
        XCTAssertTrue(store.saveWritingDraft(title: "Початковий заголовок", text: "Початковий валідний текст"))
        XCTAssertTrue(store.saveAssistantDraft(context: "Контекст", text: "Початкова чернетка асистента"))
        XCTAssertTrue(store.saveDiscussionDraft(recordID: "rec-disc", text: "Початкове питання", sourceRevision: "rev-0"))
        XCTAssertTrue(store.saveDictionaryDraft(
            entryID: "d-1",
            originalTerm: nil,
            term: "Термін",
            aliases: ["Синонім"],
            meaning: "Початкове визначення"
        ))
        XCTAssertTrue(store.save())

        // Step 2: Attempt to save oversized writing title (> 1000 characters)
        let oversizedTitle = String(repeating: "T", count: DraftStore.maxTitleLength + 10)
        XCTAssertFalse(store.saveWritingDraft(title: oversizedTitle, text: "Новий текст"))
        XCTAssertNotNil(store.persistenceError)
        // Prior valid writing draft must remain untouched
        XCTAssertEqual(store.writing?.title, "Початковий заголовок")
        XCTAssertEqual(store.writing?.text, "Початковий валідний текст")

        // Step 3: Attempt to save oversized writing text (> 100,000 characters)
        let oversizedText = String(repeating: "X", count: DraftStore.maxTextLength + 50)
        XCTAssertFalse(store.saveWritingDraft(title: "Новий заголовок", text: oversizedText))
        XCTAssertNotNil(store.persistenceError)
        XCTAssertEqual(store.writing?.title, "Початковий заголовок")
        XCTAssertEqual(store.writing?.text, "Початковий валідний текст")

        // Step 4: Attempt to save oversized assistant draft
        XCTAssertFalse(store.saveAssistantDraft(context: oversizedText, text: "Текст"))
        XCTAssertNotNil(store.persistenceError)
        XCTAssertEqual(store.assistant?.context, "Контекст")
        XCTAssertEqual(store.assistant?.text, "Початкова чернетка асистента")

        XCTAssertFalse(store.saveAssistantDraft(context: "Контекст", text: oversizedText))
        XCTAssertNotNil(store.persistenceError)
        XCTAssertEqual(store.assistant?.text, "Початкова чернетка асистента")

        // Step 5: Attempt to save oversized discussion text
        XCTAssertFalse(store.saveDiscussionDraft(recordID: "rec-disc", text: oversizedText, sourceRevision: "rev-new"))
        XCTAssertNotNil(store.persistenceError)
        XCTAssertEqual(store.discussionDraft(for: "rec-disc")?.text, "Початкове питання")
        XCTAssertEqual(store.discussionDraft(for: "rec-disc")?.sourceRevision, "rev-0")

        // Step 6: Attempt to save oversized dictionary term and meaning
        XCTAssertFalse(store.saveDictionaryDraft(term: oversizedTitle, meaning: "Визначення"))
        XCTAssertNotNil(store.persistenceError)
        XCTAssertEqual(store.dictionary?.term, "Термін")

        XCTAssertFalse(store.saveDictionaryDraft(term: "Термін", meaning: oversizedText))
        XCTAssertNotNil(store.persistenceError)
        XCTAssertEqual(store.dictionary?.meaning, "Початкове визначення")

        XCTAssertFalse(store.saveDictionaryDraft(term: "Термін", aliases: [oversizedTitle], meaning: "Визначення"))
        XCTAssertNotNil(store.persistenceError)
        XCTAssertEqual(store.dictionary?.aliases, ["Синонім"])

        // Ensure disk persistence survives unchanged after re-load
        let storeReloaded = DraftStore(dataRoot: dir)
        XCTAssertEqual(storeReloaded.writing?.title, "Початковий заголовок")
        XCTAssertEqual(storeReloaded.writing?.text, "Початковий валідний текст")
        XCTAssertEqual(storeReloaded.assistant?.text, "Початкова чернетка асистента")
        XCTAssertEqual(storeReloaded.discussionDraft(for: "rec-disc")?.text, "Початкове питання")
        XCTAssertEqual(storeReloaded.dictionary?.meaning, "Початкове визначення")
    }

    // MARK: - 3. Symlink Rejection on Read and Write

    func testSymlinkRejectionPreventsEscapesOnReadAndWrite() throws {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let targetDir = makeTempDir()
        defer { cleanupDir(targetDir) }

        let sensitiveTargetURL = targetDir.appendingPathComponent("sensitive_target.json")
        try "{\"secret\": \"DO_NOT_OVERWRITE\"}".write(to: sensitiveTargetURL, atomically: true, encoding: .utf8)

        let symlinkDraftURL = dir.appendingPathComponent(DraftStore.defaultFileName)

        // Create symlink pointing drafts.json -> sensitive_target.json
        try FileManager.default.createSymbolicLink(at: symlinkDraftURL, withDestinationURL: sensitiveTargetURL)
        XCTAssertTrue(DraftStore.isSymbolicLink(at: symlinkDraftURL))

        // 1. Reading from symlink must be rejected
        let store = DraftStore(fileURL: symlinkDraftURL)
        XCTAssertNotNil(store.loadError, "Loading from symlink must set loadError")
        XCTAssertTrue(store.loadError?.contains("символь") == true)
        XCTAssertNil(store.writing)
        XCTAssertTrue(store.discussions.isEmpty)

        // 2. Writing to symlink must be blocked to prevent arbitrary file corruption/overwrite
        store.saveWritingDraft(title: "Зловмисний заголовок", text: "Спроба перезапису цілі")
        let saveResult = store.save()
        XCTAssertFalse(saveResult, "Saving to symlink must fail")
        XCTAssertNotNil(store.persistenceError)

        // Ensure sensitive target remained untouched
        let sensitiveContent = try String(contentsOf: sensitiveTargetURL, encoding: .utf8)
        XCTAssertEqual(sensitiveContent, "{\"secret\": \"DO_NOT_OVERWRITE\"}")

        // 3. Broken symlink test
        try? FileManager.default.removeItem(at: sensitiveTargetURL)
        let storeBroken = DraftStore(fileURL: symlinkDraftURL)
        XCTAssertNotNil(storeBroken.loadError, "Loading from broken symlink must also set loadError")
        XCTAssertFalse(storeBroken.save())
    }

    // MARK: - 4. Corruption Recovery & File Protection

    func testCorruptionRecoveryPreservesCorruptedFileWithoutOverwriting() throws {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let fileURL = dir.appendingPathComponent(DraftStore.defaultFileName)
        let corruptedBytes = "{ \"writing\": { \"incomplete_json\": true ...".data(using: .utf8)!
        try corruptedBytes.write(to: fileURL)

        let store = DraftStore(dataRoot: dir)

        // Must record loadError
        XCTAssertNotNil(store.loadError)
        XCTAssertNil(store.writing)
        XCTAssertTrue(store.discussions.isEmpty)

        // Saving must fail while loadError is present to avoid clobbering forensics
        store.saveWritingDraft(title: "Новий текст", text: "Спроба перетерти битий файл")
        let saved = store.save()
        XCTAssertFalse(saved, "Must not overwrite corrupted draft file on disk")
        XCTAssertNotNil(store.persistenceError)

        // Verify corrupted file contents on disk remain exactly identical
        let diskData = try Data(contentsOf: fileURL)
        XCTAssertEqual(diskData, corruptedBytes)
    }

    func testUnsupportedSchemaVersionSafelyRejected() throws {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let fileURL = dir.appendingPathComponent(DraftStore.defaultFileName)
        let unsupportedSnapshotJSON = """
        {
            "schemaVersion": 999,
            "writing": { "title": "T", "text": "X", "updatedAt": "2026-09-20T20:00:00Z", "revision": "rev" },
            "discussions": {},
            "savedAt": "2026-09-20T20:00:00Z"
        }
        """
        try unsupportedSnapshotJSON.write(to: fileURL, atomically: true, encoding: .utf8)

        let store = DraftStore(dataRoot: dir)
        XCTAssertNotNil(store.loadError)
        XCTAssertTrue(store.loadError?.contains("версія") == true)
        XCTAssertNil(store.writing)
        XCTAssertFalse(store.save())
    }

    // MARK: - 5. Per-Record Discussion & Dictionary Editing Recovery

    func testPerRecordDiscussionEditingRecovery() {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let store1 = DraftStore(dataRoot: dir)
        store1.saveDiscussionDraft(recordID: "note-1", text: "Питання по нотатці 1", sourceRevision: "rev-10")
        store1.saveDiscussionDraft(recordID: "note-2", text: "Питання по нотатці 2", sourceRevision: "rev-20")
        store1.saveDiscussionDraft(recordID: "note-3", text: "Питання по нотатці 3", sourceRevision: "rev-30")
        XCTAssertTrue(store1.save())

        // Clearing one discussion draft does not affect the others
        store1.clearDiscussionDraft(for: "note-2")
        XCTAssertNil(store1.discussionDraft(for: "note-2"))
        XCTAssertNotNil(store1.discussionDraft(for: "note-1"))
        XCTAssertNotNil(store1.discussionDraft(for: "note-3"))
        XCTAssertTrue(store1.save())

        // Reload from disk and verify per-record isolation
        let store2 = DraftStore(dataRoot: dir)
        XCTAssertNil(store2.discussionDraft(for: "note-2"))
        XCTAssertEqual(store2.discussionDraft(for: "note-1")?.text, "Питання по нотатці 1")
        XCTAssertEqual(store2.discussionDraft(for: "note-3")?.text, "Питання по нотатці 3")

        // Safe restore checks
        XCTAssertTrue(store2.canSafelyRestoreDiscussionDraft(for: "note-1", currentInput: ""))
        XCTAssertTrue(store2.canSafelyRestoreDiscussionDraft(for: "note-1", currentInput: "Питання по нотатці 1"))
        XCTAssertFalse(store2.canSafelyRestoreDiscussionDraft(for: "note-1", currentInput: "Користувач уже щось ввів"))

        // Stale detection
        XCTAssertFalse(store2.isDiscussionDraftStale(for: "note-1", currentRevision: "rev-10"))
        XCTAssertTrue(store2.isDiscussionDraftStale(for: "note-1", currentRevision: "rev-11"))
        XCTAssertEqual(store2.staleWarning(for: "note-1", currentRevision: "rev-11"), DraftStore.staleSourceWarningMessage)
    }

    func testDictionaryEditingRecoveryAndRoundtrip() {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let store1 = DraftStore(dataRoot: dir)
        store1.saveDictionaryDraft(
            entryID: "e-42",
            originalTerm: "API",
            term: "Application Programming Interface",
            aliases: ["Інтерфейс прикладного програмування", "ІПП"],
            meaning: "Набір правил та протоколів для побудови взаємодії між програмами"
        )
        XCTAssertTrue(store1.save())

        let store2 = DraftStore(dataRoot: dir)
        XCTAssertNotNil(store2.dictionary)
        XCTAssertEqual(store2.dictionary?.entryID, "e-42")
        XCTAssertEqual(store2.dictionary?.originalTerm, "API")
        XCTAssertEqual(store2.dictionary?.term, "Application Programming Interface")
        XCTAssertEqual(store2.dictionary?.aliases.count, 2)
        XCTAssertEqual(store2.dictionary?.meaning, "Набір правил та протоколів для побудови взаємодії між програмами")

        // Test restoring via dictionary bridge
        let restoredBridge = store2.restoreDictionaryDraft()
        XCTAssertNotNil(restoredBridge)
        XCTAssertEqual(restoredBridge?.originalTerm, "API")
        XCTAssertEqual(restoredBridge?.entry.id, "e-42")
        XCTAssertEqual(restoredBridge?.entry.term, "Application Programming Interface")

        // Update dictionary draft
        store2.saveDictionaryDraft(
            entryID: "e-42",
            originalTerm: "API",
            term: "API Updated",
            aliasesString: "New Alias, Another Alias",
            meaning: "Оновлене значення"
        )
        XCTAssertEqual(store2.dictionary?.aliases, ["New Alias", "Another Alias"])
        XCTAssertTrue(store2.save())

        let store3 = DraftStore(dataRoot: dir)
        XCTAssertEqual(store3.dictionary?.term, "API Updated")
        XCTAssertEqual(store3.dictionary?.meaning, "Оновлене значення")
        XCTAssertEqual(store3.dictionary?.aliases, ["New Alias", "Another Alias"])
    }
}
