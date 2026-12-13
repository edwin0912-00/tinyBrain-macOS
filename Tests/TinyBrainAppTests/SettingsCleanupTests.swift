import XCTest
import CryptoKit
@testable import TinyBrain
import TinyBrainCore

@MainActor final class SettingsCleanupTests: XCTestCase {
    func testSettingsHaveFourStableTaskGroups() {
        XCTAssertEqual(SettingsGroup.allCases.map(\.rawValue), ["suggestions", "memory", "tinyVoice", "data"])
        XCTAssertEqual(SettingsGroup.allCases.map(\.title), ["Підказки", "Пам’ять", "tinyVoice", "Дані"])
        XCTAssertEqual(BrainSection.connections.title, "Налаштування")
    }

    func testMemoryStatsLoadExistingRawRecordsWithCaptureOff() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-settings-" + UUID().uuidString)
        let suite = "tinybrain-settings-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let key = SymmetricKey(size: .bits256)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false,
                               encryptedObservationKeyProvider: { key })
        XCTAssertFalse(model.screenMemory.enabled)
        XCTAssertTrue(model.openEncryptedVault())
        let observation = ScreenObservation(bundleID: "com.apple.TextEdit", appName: "TextEdit", windowID: 42,
                                            windowTitle: "Fixture only", text: "Synthetic local context.", method: .ax, generation: 1)
        _ = try model.encryptedVault!.ingest(observation)
        XCTAssertTrue(model.openEncryptedVault())
        XCTAssertEqual(model.encryptedVaultStats?.count, 1)
        XCTAssertFalse(model.screenMemory.enabled)
        model.clearEncryptedObservations()
        XCTAssertEqual(model.encryptedVaultStats?.count, 0)
    }

    func testDuplicateDictionarySaveKeepsDraftAndSuccessfulRetryClearsIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-settings-" + UUID().uuidString)
        let suite = "tinybrain-settings-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false)
        XCTAssertTrue(model.saveEntry(DictionaryEntry(term: "Aurora", meaning: "Оригінал")))
        let draft = DictionaryDraft(draftStore: model.draftStore)
        draft.term = "Aurora"; draft.meaning = "Незбережені зміни"
        XCTAssertFalse(draft.save { model.saveEntry($0, original: $1) })
        XCTAssertEqual(model.draftStore.dictionary?.meaning, "Незбережені зміни")
        XCTAssertEqual(try model.store?.dictionary().first?.meaning, "Оригінал")
        draft.term = "Aurora 2"
        XCTAssertTrue(draft.save { model.saveEntry($0, original: $1) })
        XCTAssertNil(model.draftStore.dictionary)
        model.writingTitle = "Назва"; model.writingText = "Текст"
        model.saveNote(title: model.writingTitle, body: model.writingText)
        XCTAssertTrue(model.writingTitle.isEmpty)
        XCTAssertTrue(model.writingText.isEmpty)
    }

    func testFailedDictionarySaveRetainsDraftForRetry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-settings-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DraftStore(dataRoot: root)
        let draft = DictionaryDraft(draftStore: store)
        draft.term = " Aurora "
        draft.aliases = " Alias, , Альфа "
        draft.meaning = " Проєкт "
        var submitted: DictionaryEntry?
        XCTAssertFalse(draft.save { entry, _ in submitted = entry; return false })
        XCTAssertEqual(submitted?.term, "Aurora")
        XCTAssertEqual(submitted?.aliases, ["Alias", "Альфа"])
        XCTAssertEqual(store.dictionary?.term, " Aurora ")
        XCTAssertEqual(draft.meaning, " Проєкт ")
        XCTAssertTrue(draft.save { _, _ in true })
        XCTAssertTrue(store.dictionary?.isEmpty ?? true)
    }

    func testMissingDictionaryStoreCannotReportSuccessfulSave() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-settings-" + UUID().uuidString)
        let suite = "tinybrain-settings-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try Data("not a directory".utf8).write(to: root)
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false)
        XCTAssertNil(model.store)
        XCTAssertFalse(model.saveEntry(DictionaryEntry(term: "Aurora")))
        XCTAssertNotNil(model.errorMessage)
        model.writingTitle = "Важлива назва"
        model.writingText = "Важливий текст"
        model.errorMessage = nil
        model.saveNote(title: model.writingTitle, body: model.writingText)
        XCTAssertEqual(model.writingTitle, "Важлива назва")
        XCTAssertEqual(model.writingText, "Важливий текст")
        XCTAssertNotNil(model.errorMessage)
    }

    func testChangingToKnowledgeClearsPendingMemoryReview() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-settings-" + UUID().uuidString)
        let suite = "tinybrain-settings-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false)
        let choice = ModelChoice(channel: .claude, model: "sonnet", title: "Synthetic Sonnet", effectiveModel: "synthetic-sonnet")
        model.channelInventory = ModelChannelInventory(choices: [choice], claudeStatus: "fixture", codexStatus: "fixture")
        model.selectSmartRoute(choice.id)
        let record = MemoryRecord(title: "Aurora", body: "Aurora fixture plan.", kind: .note, sourcePath: "/fixture/one", sourceID: "one")
        _ = try model.store!.ingest(ImportBatch(records: [record]))
        model.query = "Aurora"; model.refreshSearch(); model.ask()
        XCTAssertNotNil(model.pendingMemoryRequest)
        model.selectedSection = .knowledge; model.refreshSearch()
        XCTAssertNil(model.pendingMemoryRequest)
        XCTAssertTrue(model.answer.isEmpty)
        model.selectedSection = .library; model.refreshSearch()
        XCTAssertNil(model.pendingMemoryRequest)
    }

    func testActiveDiscussionDraftSurvivesWithoutNavigationOrQuit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-settings-" + UUID().uuidString)
        let suite = "tinybrain-settings-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false)
        let record = MemoryRecord(title: "Aurora", body: "Fixture only", kind: .note, sourcePath: "/fixture/one", sourceID: "one")
        _ = try model.store!.ingest(ImportBatch(records: [record]))
        model.reload(); model.selectedID = record.id; model.processSelectedRecord()
        model.discussionInput = "Не втратити це питання"
        model.draftStore.save()
        let reopened = DraftStore(dataRoot: root)
        XCTAssertEqual(reopened.discussions[record.id]?.text, "Не втратити це питання")
        model.discussionInput = ""
        model.draftStore.save()
        XCTAssertNil(DraftStore(dataRoot: root).discussions[record.id])
    }
}
