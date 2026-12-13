import XCTest
@testable import TinyBrain
import TinyBrainCore

final class PaletteRowTests: XCTestCase {
    private func record(_ title: String, updated: TimeInterval) -> MemoryRecord {
        MemoryRecord(title: title, body: "body of " + title, kind: .note, sourcePath: "/tmp/" + title,
                     sourceID: title, createdAt: Date(timeIntervalSince1970: 0),
                     updatedAt: Date(timeIntervalSince1970: updated))
    }

    func testEmptyQueryShowsWindowActionsThenNewestRecords() {
        let records = (1...6).map { record("r\($0)", updated: TimeInterval($0)) }
        let rows = PaletteRow.build(query: "  ", hits: [], records: records, originName: "Telegram")
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(rows[0], .reply(origin: "Telegram"))
        XCTAssertEqual(rows[1], .complete)
        guard case .record(let newest, _) = rows[2] else { return XCTFail("expected a record row") }
        XCTAssertEqual(newest.title, "r6")
    }

    func testNoOriginMeansNoWritingActions() {
        let rows = PaletteRow.build(query: "", hits: [], records: [record("a", updated: 1)], originName: nil)
        XCTAssertEqual(rows.map(\.id), [record("a", updated: 1).id])
    }

    func testTypedQueryShowsOnlySearchHits() {
        let hit = SearchHit(record: record("hit", updated: 1), excerpt: "found text")
        let rows = PaletteRow.build(query: "found", hits: [hit], records: [record("other", updated: 9)],
                                    originName: "Telegram")
        XCTAssertEqual(rows, [.record(hit.record, excerpt: "found text")])
    }
}
