import XCTest
@testable import TinyBrainCore

final class LiveChecks: XCTestCase {
    func testLiveTinyVoiceReadOnlyImport() throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_LIVE_CHECK"] == "1" else { throw XCTSkip("Opt-in read-only live tinyVoice check") }
        let batch = TinyVoiceBridge.load()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-live-check-"+UUID().uuidString).appendingPathComponent("index.sqlite")
        let db = try BrainStore(url:url)
        let first = try db.ingest(batch)
        let second = try db.ingest(batch)
        XCTAssertGreaterThan(first.inserted,0)
        XCTAssertEqual(second.inserted,0)
        XCTAssertEqual(second.updated,0)
        let counts = try db.counts()
        print("LIVE_IMPORT dictations=\(counts[.dictation,default:0]) meetings=\(counts[.meeting,default:0]) notes=\(counts[.note,default:0]) dictionary=\(try db.dictionary().count) duplicate_inserts=\(second.inserted)")
        XCTAssertFalse(try db.search("GitHub").isEmpty)
        XCTAssertFalse(try db.search("гітхаб").isEmpty)
    }
    @MainActor func testLiveLocalCompletions() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_LLM_CHECK"] == "1" else { throw XCTSkip("Opt-in local Ollama check, synthetic text only") }
        let model = "gemma4:e2b-it-qat"
        let available = try await LocalModel.models()
        XCTAssertTrue(available.contains(model))
        for prefix in ["Олено, перевір будь ласка pull request на GitHub та ","Thanks for the meeting, I will ","Привіт, команда! Сьогодні ми ","Please rev"] {
            let start = Date()
            let raw = try await LocalModel.complete(model:model,prefix:prefix,after:"",dictionary:"GitHub, tinyVoice")
            let result = CompletionBlocks.normalizeModelOutput(raw,prefix:prefix,after:"")
            print("LIVE_COMPLETION ms=\(Int(Date().timeIntervalSince(start)*1000)) prefix=\(prefix) result=\(result ?? "SUPPRESSED")")
            XCTAssertNotNil(result)
            XCTAssertFalse(result?.contains("\n") ?? true)
            XCTAssertLessThan(result?.count ?? 1000,160)
        }
    }
}
