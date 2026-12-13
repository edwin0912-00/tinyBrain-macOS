import XCTest
@testable import TinyBrainCore

final class LiveBriefChecks:XCTestCase {
    func testLocalModelBuildsEvidenceBackedBrief() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_BRIEF_CHECK"] == "1" else { throw XCTSkip("Opt-in local meeting analysis; synthetic source only") }
        let text = """
        [00:00:05] Петро: Пропоную перенести пілот на п’ятницю.
        [00:00:20] Олена: Варіант перенесення пілоту на п’ятницю відхилили.
        [00:00:30] Петро: Домовилися: запускаємо короткий пілот у вівторок.
        [00:01:00] Олена: Я, Олена, підготую інструкцію до понеділка.
        [00:01:30] Петро: Закупівлю сервера не погодили, це лише пропозиція.
        [00:02:00] Олена: Обговорення мобільної версії відклали на наступний тиждень.
        [00:02:30] Петро: Які метрики успіху пілоту використаємо? Відповіді поки немає.
        """
        let record = MemoryRecord(title:"Тестовий пілот",body:text,kind:.meeting,sourcePath:"/synthetic/segments.jsonl",sourceID:"synthetic-brief")
        let start = Date()
        let result = try await BriefEngine.analyze(record:record,model:"gemma4:12b-it-qat")
        XCTAssertTrue(result.isComplete)
        XCTAssertEqual(result.processedChunks,result.totalChunks)
        XCTAssertFalse(result.summary.isEmpty)
        XCTAssertGreaterThanOrEqual(result.points.count,3)
        XCTAssertTrue(result.points.allSatisfy { text.contains($0.quote) })
        XCTAssertTrue(result.points.contains { $0.status == .agreed })
        XCTAssertTrue(result.points.contains { $0.status == .rejected })
        XCTAssertTrue(result.points.contains { $0.status == .deferred })
        XCTAssertFalse(result.points.contains { $0.status == .agreed && $0.quote.contains("сервер") })
        print("LIVE_BRIEF ms=\(Int(Date().timeIntervalSince(start)*1000)) chunks=\(result.totalChunks) points=\(result.points.count) statuses=\(result.points.map { $0.status.rawValue }.joined(separator:","))")
    }
}
