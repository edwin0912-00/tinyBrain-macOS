import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor
final class AutomaticWritingTests: XCTestCase {
    func testAutomaticWritingSuggestionAppearsOnlyAfterOptInAndTypingPause() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-auto-writing-\(UUID().uuidString)")
        let suite = "tinybrain-auto-writing-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.set(false, forKey: "automaticWritingSuggestionsEnabled")
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false)
        model.selectedSection = .writing
        model.dictionaryEntries = [DictionaryEntry(term: "tinyVoice")]
        model.writingText = "Open tinyV"
        model.writingDidChange(scheduleAutomatic: true)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(model.writingSuggestion.isEmpty)

        model.automaticWritingSuggestionsEnabled = true
        model.writingDidChange(scheduleAutomatic: true)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(model.writingSuggestion, "oice")
        XCTAssertEqual(model.writingOrigin, "Спільний словник")
        XCTAssertTrue(preferences.bool(forKey: "automaticWritingSuggestionsEnabled"))
    }

    func testSelectionChangeCancelsPendingAutomaticWritingSuggestion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-auto-writing-\(UUID().uuidString)")
        let suite = "tinybrain-auto-writing-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false)
        model.selectedSection = .writing
        model.dictionaryEntries = [DictionaryEntry(term: "tinyVoice")]
        model.automaticWritingSuggestionsEnabled = true
        model.writingText = "Open tinyV"
        model.writingDidChange(scheduleAutomatic: true)
        model.writingDidChange(scheduleAutomatic: false)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(model.writingSuggestion.isEmpty)
    }
}
