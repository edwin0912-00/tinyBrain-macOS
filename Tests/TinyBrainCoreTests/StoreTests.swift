import XCTest
@testable import TinyBrainCore

final class StoreTests: XCTestCase {
    func testGeneratedMemoryDraftRequiresLiteralEvidence() {
        let record = MemoryRecord(title: "Зустріч", body: "Вирішили: п’ятниця.", kind: .meeting,
                                  sourcePath: "/fixture/meeting", sourceID: "meeting")
        let hits = [SearchHit(record: record, excerpt: record.body)]
        let valid = #"{"answer":"Зустріч у п’ятницю.","items":[{"source":1,"quote":"Вирішили: п’ятниця."}]}"#
        XCTAssertEqual(EvidenceQuotes.draftAnswer(valid, sources: hits), "Зустріч у п’ятницю.")
        let fenced = "```json\n" + valid + "\n```"
        XCTAssertEqual(EvidenceQuotes.draftAnswer(fenced, sources: hits), "Зустріч у п’ятницю.")
        XCTAssertEqual(EvidenceQuotes.validate(fenced, sources: hits).count, 1)
        XCTAssertTrue(EvidenceQuotes.validate("prefix\n" + fenced, sources: hits).isEmpty)
        let invented = #"{"answer":"Зустріч завтра.","items":[{"source":1,"quote":"Вирішили: завтра."}]}"#
        XCTAssertNil(EvidenceQuotes.draftAnswer(invented, sources: hits))
    }

    func makeStore() throws -> BrainStore {
        try BrainStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-test-"+UUID().uuidString).appendingPathComponent("memory.sqlite"))
    }
    func testIdempotentImportAndEdit() throws {
        let db = try makeStore()
        var item = MemoryRecord(title:"Команда",body:"Олена: реліз у п’ятницю.",kind:.meeting,sourcePath:"/fixture/meeting",sourceID:"42")
        XCTAssertEqual(try db.ingest(ImportBatch(records:[item])).inserted,1)
        XCTAssertEqual(try db.ingest(ImportBatch(records:[item])).unchanged,1)
        item.body = "Олена: перенесли реліз на понеділок."
        XCTAssertEqual(try db.ingest(ImportBatch(records:[item])).updated,1)
        XCTAssertEqual(try db.records().count,1)
        XCTAssertEqual(try db.search("понеділок").first?.record.id,item.id)
        XCTAssertTrue(try db.search("п’ятницю").isEmpty)
    }
    func testCyrillicAliasAndFTSSyntaxAreSafe() throws {
        let db = try makeStore()
        let item = MemoryRecord(title:"Розробка",body:"Олена опублікує проєкт на GitHub.",kind:.note,sourcePath:"/fixture/note",sourceID:"1")
        _ = try db.ingest(ImportBatch(records:[item],dictionary:[DictionaryEntry(term:"GitHub",aliases:["гітхаб"])]))
        XCTAssertEqual(try db.search("гітхаб").first?.record.id,item.id)
        XCTAssertEqual(try db.search("Олена").first?.record.id,item.id)
        XCTAssertNoThrow(try db.search("\" OR * ( ) NEAR --"))
        XCTAssertEqual(try db.records().count,1)
    }
    func testForgottenRecordsDoNotResurrect() throws {
        let db = try makeStore()
        let item = MemoryRecord(title:"Забути",body:"Секретний тестовий текст.",kind:.note,sourcePath:"fixture",sourceID:"1")
        _ = try db.ingest(ImportBatch(records:[item]))
        try db.forget(item)
        _ = try db.ingest(ImportBatch(records:[item]))
        XCTAssertTrue(try db.records().isEmpty)
        XCTAssertTrue(try db.search("тестовий").isEmpty)
    }
    func testDictionaryImportPreservesUserDefinitionAndReopen() throws {
        let db = try makeStore()
        try db.saveDictionary(DictionaryEntry(term:"tinyVoice",aliases:["тайнівойс"],meaning:"Наш словник"))
        _ = try db.ingest(ImportBatch(dictionary:[DictionaryEntry(term:"tinyVoice",aliases:["тіні войс"],meaning:"imported")]))
        let reopened = try BrainStore(url:db.url)
        XCTAssertEqual(try reopened.dictionary().count,1)
        XCTAssertEqual(try reopened.dictionary().first?.meaning,"Наш словник")
        XCTAssertEqual(try reopened.dictionary().first?.aliases,["тайнівойс"])
    }
    func testInventedQuotesAndCitationIDsAreRejected() {
        let record = MemoryRecord(title:"Реліз",body:"Пропонували вівторок. Вирішили: п’ятниця. Власника не визначили.",kind:.meeting,sourcePath:"fixture",sourceID:"1")
        let hits = [SearchHit(record:record,excerpt:record.body)]
        XCTAssertEqual(EvidenceQuotes.validate(#"{"items":[{"source":1,"quote":"Вирішили: п’ятниця."}]}"#,sources:hits).count,1)
        XCTAssertTrue(EvidenceQuotes.validate(#"{"items":[{"source":1,"quote":"Власник: Олена."},{"source":8,"quote":"Вирішили: п’ятниця."}]}"#,sources:hits).isEmpty)
    }
    func testSearchPerformanceOnTwoThousandRecords() throws {
        let db = try makeStore()
        let records = (0..<2000).map { MemoryRecord(title:"Meeting \($0)",body:"Олена перевірить GitHub ticket \($0) before Friday.",kind:.meeting,sourcePath:"fixture",sourceID:String($0)) }
        _ = try db.ingest(ImportBatch(records:records))
        let start = Date()
        let hits = try db.search("GitHub Friday")
        let milliseconds = Date().timeIntervalSince(start)*1000
        print("BENCH FTS_2000_RECORDS_MS=\(milliseconds)")
        XCTAssertEqual(hits.count,40)
        XCTAssertLessThan(milliseconds,1000)
    }
    func testClearedSourceDropsOldSearchText() throws {
        let db = try makeStore()
        var record = MemoryRecord(title:"Clear",body:"Old private sentence",kind:.note,sourcePath:"fixture",sourceID:"1")
        _ = try db.ingest(ImportBatch(records:[record]))
        record.body = ""
        _ = try db.ingest(ImportBatch(records:[record]))
        XCTAssertTrue(try db.records().isEmpty)
        XCTAssertTrue(try db.search("private").isEmpty)
    }
    func testNativeNoteOriginalSurvivesForget() throws {
        let db = try makeStore()
        let record = try db.createNote(title:"Local note",body:"My original note")
        try db.forget(record)
        XCTAssertTrue(try db.search("original").isEmpty)
        XCTAssertEqual(try String(contentsOfFile:record.sourcePath,encoding:.utf8),"# Local note\n\nMy original note")
        _ = try db.ingest(MemoryFileImporter.load([URL(fileURLWithPath:record.sourcePath)],kind:.note))
        XCTAssertTrue(try db.records().isEmpty)
    }
    func testManualAliasRemovalRenameAndDuplicateProtection() throws {
        let db = try makeStore()
        let imported = DictionaryEntry(id:"source-term-1",term:"Original",aliases:["remove","keep"],source:"tinyVoice")
        _ = try db.ingest(ImportBatch(dictionary:[imported]))
        var edited = imported; edited.aliases = ["keep"]
        try db.saveDictionary(edited,replacing:"Original")
        _ = try db.ingest(ImportBatch(dictionary:[imported]))
        XCTAssertEqual(try db.dictionary().first?.aliases,["keep"])
        edited.term = "Renamed"
        try db.saveDictionary(edited,replacing:"Original")
        _ = try db.ingest(ImportBatch(dictionary:[imported]))
        XCTAssertEqual(try db.dictionary().map(\.term),["Renamed"])
        XCTAssertThrowsError(try db.saveDictionary(DictionaryEntry(term:"Renamed",meaning:"overwrite")))
        try db.removeDictionary("Renamed")
        _ = try db.ingest(ImportBatch(dictionary:[edited]))
        XCTAssertTrue(try db.dictionary().isEmpty)
    }
    func testSummaryTextCannotMasqueradeAsTranscriptQuote() {
        let record = MemoryRecord(title:"Meeting",body:"[00:01] Нічого не погодили.\nПохідний підсумок:\nРеліз затвердили на завтра.",kind:.meeting,sourcePath:"/fixture/segments.jsonl",sourceID:"1")
        XCTAssertTrue(EvidenceQuotes.validate(#"{"items":[{"source":1,"quote":"Реліз затвердили на завтра."}]}"#,sources:[SearchHit(record:record,excerpt:record.body)]).isEmpty)
    }
    func testJSONEditsAndClearedArrayReconcile() throws {
        let db = try makeStore()
        let url = db.url.deletingLastPathComponent().appendingPathComponent("notes.json")
        try Data(#"[{"text":"Original content"}]"#.utf8).write(to:url)
        let first = MemoryFileImporter.load([url],kind:.note)
        _ = try db.ingest(first)
        try Data(#"[{"text":"Changed content"}]"#.utf8).write(to:url)
        let second = MemoryFileImporter.load([url],kind:.note)
        XCTAssertEqual(first.records.first?.id,second.records.first?.id)
        _ = try db.ingest(second)
        XCTAssertEqual(try db.records().count,1)
        XCTAssertTrue(try db.search("Original").isEmpty)
        try Data("[]".utf8).write(to:url)
        _ = try db.ingest(MemoryFileImporter.load([url],kind:.note))
        XCTAssertTrue(try db.records().isEmpty)
    }
    func testAnonymousJSONReorderingCannotResurrectForgottenSource() throws {
        let db = try makeStore()
        let url = db.url.deletingLastPathComponent().appendingPathComponent("array.json")
        try Data(#"[{"text":"Alpha"},{"text":"Beta"}]"#.utf8).write(to:url)
        _ = try db.ingest(MemoryFileImporter.load([url],kind:.note))
        XCTAssertEqual(try db.records().count,1)
        try db.forget(XCTUnwrap(try db.records().first))
        try Data(#"[{"text":"Beta"},{"text":"Alpha"}]"#.utf8).write(to:url)
        _ = try db.ingest(MemoryFileImporter.load([url],kind:.note))
        XCTAssertTrue(try db.records().isEmpty)
    }
    func testAnonymousAdditionPreservesExplicitIDTombstone() throws {
        let db = try makeStore()
        let url = db.url.deletingLastPathComponent().appendingPathComponent("mixed.json")
        try Data(#"[{"id":"explicit-1","text":"Forgotten private material"}]"#.utf8).write(to:url)
        _ = try db.ingest(MemoryFileImporter.load([url],kind:.note))
        try db.forget(XCTUnwrap(try db.records().first))
        try Data(#"[{"id":"explicit-1","text":"Forgotten private material"},{"text":"Public new material"}]"#.utf8).write(to:url)
        _ = try db.ingest(MemoryFileImporter.load([url],kind:.note))
        XCTAssertEqual(try db.records().count,1)
        XCTAssertTrue(try db.search("Forgotten").isEmpty)
        XCTAssertEqual(try db.records().first?.body,"Public new material")
    }
}
