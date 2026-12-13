import Foundation
import XCTest
@testable import TinyBrainCore

final class ImportTests: XCTestCase {
    func testVoiceStorageDiscovery() throws {
        let support = try temporaryDirectory()
        let current = support.appendingPathComponent("tinyVoice", isDirectory: true)
        let legacy = support.appendingPathComponent("AED Whisper", isDirectory: true)
        let oldGlossary = support.appendingPathComponent("WhisperType/glossary.json")
        let newGlossary = current.appendingPathComponent("Glossary/glossary.json")
        func make(_ dir: URL) throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try make(legacy)
        try make(oldGlossary.deletingLastPathComponent())
        try Data("{}".utf8).write(to: oldGlossary)
        XCTAssertEqual(TinyVoiceBridge.locations(in: support).root, legacy)
        XCTAssertEqual(TinyVoiceBridge.locations(in: support).glossary, oldGlossary)
        try make(current)
        XCTAssertEqual(TinyVoiceBridge.locations(in: support).root, current)
        XCTAssertEqual(TinyVoiceBridge.locations(in: support).glossary, oldGlossary)
        try make(newGlossary.deletingLastPathComponent())
        try Data("{}".utf8).write(to: newGlossary)
        XCTAssertEqual(TinyVoiceBridge.locations(in: support).glossary, newGlossary)
        let fresh = try temporaryDirectory()
        try make(fresh.appendingPathComponent("tinyVoice"))
        let paths = TinyVoiceBridge.locations(in: fresh)
        XCTAssertEqual(paths.root.lastPathComponent, "tinyVoice")
        XCTAssertEqual(paths.glossary.path, fresh.appendingPathComponent("tinyVoice/Glossary/glossary.json").path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.glossary.path))
    }

    func testDictationUsesReferenceDateAndStablePruningIdentity() throws {
        let root = try temporaryDirectory()
        let history = root.appendingPathComponent("transcripts.jsonl")
        try """
        {"date":-10,"raw":"pruned","corrected":"old"}
        {"date":0,"raw":"native raw","corrected":"native corrected"}
        """.write(to: history, atomically: true, encoding: .utf8)

        let first = TinyVoiceBridge.load(root: root, glossaryURL: root.appendingPathComponent("missing.json"))
        let kept = try XCTUnwrap(first.records.first { $0.body.contains("native corrected") })
        XCTAssertEqual(kept.createdAt, Date(timeIntervalSinceReferenceDate: 0))
        XCTAssertEqual(kept.title, "native corrected")
        XCTAssertEqual(kept.body, "native corrected")

        try """
        {"date":0,"raw":"native raw","corrected":"native corrected"}
        """.write(to: history, atomically: true, encoding: .utf8)
        let second = TinyVoiceBridge.load(root: root, glossaryURL: root.appendingPathComponent("missing.json"))
        XCTAssertEqual(second.records.first?.id, kept.id)
        XCTAssertEqual(second.records.first?.sourceID, kept.sourceID)
    }

    func testLegacyMeetingFallbackWhenSegmentsAreEmpty() throws {
        let root = try temporaryDirectory()
        let meeting = try completedMeeting(at: root, id: "legacy", started: "2026-09-04T10:00:00Z")
        try Data().write(to: meeting.appendingPathComponent("segments.jsonl"))
        try """
        {"chunkIndex":0,"startedAt":"2026-09-04T10:00:01Z","endedAt":"2026-09-04T10:00:02Z","text":"legacy words"}
        """.write(to: meeting.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let batch = TinyVoiceBridge.load(root: root, glossaryURL: root.appendingPathComponent("missing.json"))
        let record = try XCTUnwrap(batch.records.first)
        XCTAssertTrue(record.sourcePath.hasSuffix("transcript.jsonl"))
        XCTAssertTrue(record.title.hasPrefix("Зустріч — "))
        XCTAssertTrue(record.body.hasPrefix("Початок: "))
        XCTAssertTrue(record.body.contains("Транскрипт:"))
        XCTAssertFalse(record.body.contains("Source ID"))
        XCTAssertTrue(record.body.contains("[00:00:01.000]"))
        XCTAssertTrue(record.body.contains("legacy words"))
    }

    func testHumanEditWinsEvenEmptyAndPartialSegmentsAreExcluded() throws {
        let root = try temporaryDirectory()
        let meeting = try completedMeeting(at: root, id: "segments", started: "2026-09-04T10:00:00Z")
        try """
        {"segment_id":"s1","meeting_id":"segments","speaker_id":"speaker-1","start_ms":1000,"end_ms":1500,"text":"recognizer text","text_edited":"human text","is_partial":false,"lane":"mic","chunk_index":0}
        {"segment_id":"s2","meeting_id":"segments","speaker_id":"speaker-1","start_ms":2000,"end_ms":2500,"text":"must disappear","text_edited":"","is_partial":false,"lane":"mic","chunk_index":0}
        {"segment_id":"s3","meeting_id":"segments","speaker_id":"speaker-2","start_ms":3000,"end_ms":3500,"text":"partial words","is_partial":true,"lane":"system","chunk_index":0}
        """.write(to: meeting.appendingPathComponent("segments.jsonl"), atomically: true, encoding: .utf8)

        let record = try XCTUnwrap(TinyVoiceBridge.load(root: root, glossaryURL: root.appendingPathComponent("missing.json")).records.first)
        XCTAssertTrue(record.body.contains("human text"))
        XCTAssertFalse(record.body.contains("recognizer text"))
        XCTAssertFalse(record.body.contains("must disappear"))
        XCTAssertFalse(record.body.contains("partial words"))
    }

    func testImportIsIdempotentThroughBrainStore() throws {
        let root = try temporaryDirectory()
        try """
        {"date":0,"raw":"same raw","corrected":"same text"}
        """.write(to: root.appendingPathComponent("transcripts.jsonl"), atomically: true, encoding: .utf8)
        let batch = TinyVoiceBridge.load(root: root, glossaryURL: root.appendingPathComponent("missing.json"))
        let store = try BrainStore(url: root.appendingPathComponent("brain.sqlite"))

        let first = try store.ingest(batch)
        let second = try store.ingest(batch)
        XCTAssertEqual(first.inserted, 1)
        XCTAssertEqual(second.unchanged, 1)
        XCTAssertEqual(try store.records().count, 1)
    }

    func testJSONLReportsMalformedRowAndKeepsValidRows() throws {
        let root = try temporaryDirectory()
        let url = root.appendingPathComponent("notes.jsonl")
        try """
        {"title":"Kept","text":"valid body","date":"2026-09-04T10:00:00Z"}
        {"title":
        {"kind":"control","cursor":4}
        """.write(to: url, atomically: true, encoding: .utf8)

        let batch = MemoryFileImporter.load([url], kind: .note)
        XCTAssertEqual(batch.records.map(\.body), ["valid body"])
        XCTAssertEqual(batch.issues.count, 1)
        XCTAssertTrue(batch.issues[0].contains("рядок 2"))
    }

    func testGlossaryIncludesAliasOnlyNamesAndPreservesKeepUnknownAndConflicts() throws {
        let original = Data("""
        {"terms":["Swift"],"aliases":{"свіфт":"Swift","гемма":"Gemma"},"keep":["ноч"],"future":{"enabled":true}}
        """.utf8)
        let root = try temporaryDirectory()
        let url = root.appendingPathComponent("glossary.json")
        try original.write(to: url)

        let entries = try TinyVoiceBridge.glossary(at: url)
        XCTAssertEqual(Set(entries.map(\.term)), Set(["Swift", "Gemma", "ноч"]))
        XCTAssertEqual(entries.first { $0.term == "Gemma" }?.aliases, ["гемма"])
        XCTAssertEqual(entries.first { $0.term == "ноч" }?.source, "tinyVoice keep")

        let merged = try TinyVoiceBridge.mergedGlossaryData(
            [
                DictionaryEntry(term: "GitHub", aliases: ["гітхаб"]),
                DictionaryEntry(term: "глов", source: "tinyVoice keep")
            ],
            originalData: original
        )
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: merged) as? [String: Any])
        XCTAssertEqual(object["keep"] as? [String], ["ноч", "глов"])
        XCTAssertEqual((object["future"] as? [String: Bool])?["enabled"], true)
        XCTAssertEqual((object["aliases"] as? [String: String])?["гітхаб"], "GitHub")

        XCTAssertThrowsError(try TinyVoiceBridge.mergedGlossaryData(
            [DictionaryEntry(term: "Rust", aliases: ["свіфт"])],
            originalData: original
        ))
    }

    func testRunningTinyVoiceBlocksExplicitMergeWithoutTouchingFile() throws {
        guard TinyVoiceBridge.isTinyVoiceRunning() else { throw XCTSkip("tinyVoice is not running") }
        let root = try temporaryDirectory()
        let url = root.appendingPathComponent("glossary.json")
        let original = Data("{\"terms\":[],\"aliases\":{},\"keep\":[]}".utf8)
        try original.write(to: url)

        XCTAssertThrowsError(try TinyVoiceBridge.mergeGlossary([DictionaryEntry(term: "Safe")], at: url))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["glossary.json"])
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func completedMeeting(at root: URL, id: String, started: String) throws -> URL {
        let directory = root.appendingPathComponent("Meetings/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try """
        {"session":{"id":"\(id)","startedAt":"\(started)","endedAt":"2026-09-04T11:00:00Z"},"sampleRate":16000,"channels":1,"chunks":[]}
        """.write(to: directory.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        return directory
    }
}
