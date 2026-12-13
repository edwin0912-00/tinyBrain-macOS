import XCTest
@testable import TinyBrainCore

final class BriefWorkspaceTests:XCTestCase {
    private func fixture() throws -> (BrainStore,MemoryRecord) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("brief-test-"+UUID().uuidString)
        let store = try BrainStore(url:folder.appendingPathComponent("memory.sqlite"))
        let record = MemoryRecord(title:"План",body:"Команда погодила короткий пілот.",kind:.meeting,sourcePath:"/fixture/segments.jsonl",sourceID:"one")
        _ = try store.ingest(ImportBatch(records:[record])); return (store,record)
    }
    func testBriefReviewAndDiscussionPersistWithoutEditingSource() throws {
        let (store,record) = try fixture()
        var brief = BriefEngine.preview(record:record)
        brief.isComplete = true; brief.model = "fixture"
        brief.points = [BriefPoint(text:"Пілот",category:.decision,status:.agreed,quote:record.body,review:.confirmed)]
        let workspace = RecordWorkspace(recordID:record.id,sourceHash:MemoryRecord.digest(record.body),brief:brief,messages:[DiscussionMessage(role:"user",text:"Які наступні кроки?")])
        try store.saveWorkspace(workspace,for:record)
        let reopened = try BrainStore(url:store.url)
        XCTAssertEqual(try reopened.workspace(for:record),workspace)
        XCTAssertEqual(try reopened.records().first?.body,record.body)
    }
    func testSourceEditInvalidatesOldBriefAndLateSave() throws {
        let (store,record) = try fixture()
        let workspace = RecordWorkspace(recordID:record.id,sourceHash:MemoryRecord.digest(record.body),brief:BriefEngine.preview(record:record))
        try store.saveWorkspace(workspace,for:record)
        var changed = record; changed.body = "Пілот відклали."
        _ = try store.ingest(ImportBatch(records:[changed]))
        XCTAssertNil(try store.workspace(for:changed))
        XCTAssertNil(try store.workspace(for:record))
        XCTAssertThrowsError(try store.saveWorkspace(workspace,for:record))
    }
    func testForgottenRecordCannotLoadOrResaveWorkspace() throws {
        let (store,record) = try fixture()
        let workspace = RecordWorkspace(recordID:record.id,sourceHash:MemoryRecord.digest(record.body),brief:BriefEngine.preview(record:record))
        try store.saveWorkspace(workspace,for:record)
        try store.forget(record)
        XCTAssertNil(try store.workspace(for:record))
        XCTAssertThrowsError(try store.saveWorkspace(workspace,for:record))
    }
    func testForeignIdentityAndRevisionAreRejected() throws {
        let (store,record) = try fixture()
        var value = RecordWorkspace(recordID:"another",sourceHash:MemoryRecord.digest(record.body),brief:BriefEngine.preview(record:record))
        XCTAssertThrowsError(try store.saveWorkspace(value,for:record))
        value.recordID = record.id; value.brief.sourceHash = "wrong"
        XCTAssertThrowsError(try store.saveWorkspace(value,for:record))
    }

    func testReanalysisKeepsReviewedOriginalWordingAndDiscussionIdeas() {
        let confirmed = BriefPoint(text:"Пілот погодили",category:.decision,status:.agreed,quote:"Погодили пілот.",review:.confirmed)
        let dismissed = BriefPoint(text:"Реліз погодили",category:.decision,status:.agreed,quote:"Не погодили реліз.",review:.dismissed)
        let idea = BriefPoint(text:"Почати з двох людей",category:.proposal,status:.proposed,origin:"discussion")
        let previous = ProcessedBrief(sourceHash:"one",title:"Пілот",summary:"Суть",points:[confirmed,dismissed,idea])
        var refreshed = ProcessedBrief(sourceHash:"one",title:"Пілот",summary:"Нова суть",points:[BriefPoint(text:"Схвалений короткий пілот",category:.decision,status:.agreed,quote:"Погодили пілот.")])
        let merged = refreshed.keepingReviewed(from:previous)
        XCTAssertTrue(merged.points.contains(confirmed))
        XCTAssertTrue(merged.points.contains(dismissed))
        XCTAssertTrue(merged.points.contains(idea))
        let invalidated = ProcessedBrief(sourceHash:"one",title:"Попередній огляд",summary:"Повний аналіз ще не завершено").keepingReviewed(from:previous)
        XCTAssertFalse(invalidated.isComplete)
        XCTAssertEqual(invalidated.points,[confirmed,dismissed,idea])
        refreshed.sourceHash = "changed"
        XCTAssertEqual(refreshed.keepingReviewed(from:previous),refreshed)
    }

    func testDiscussionPreservesFullCurrentQuestionWhileBoundingOlderContext() {
        let question = String(repeating:"Питання ",count:600) + "ОСТАННЯ ВАЖЛИВА УМОВА"
        let longText = String(repeating:"старий контекст ",count:1000)
        let brief = ProcessedBrief(sourceHash:"one",title:"Назва",summary:longText)
        let history = (0..<20).map { DiscussionMessage(role:"user",text:"\($0):"+longText) }
        let prompt = DiscussionContext.build(question:question,title:"Назва",brief:brief,history:history,evidence:longText)
        XCTAssertTrue(prompt.hasSuffix(question))
        XCTAssertLessThan(prompt.count,question.count+4200)
        XCTAssertFalse(prompt.contains("0:"+String(longText.prefix(100))))
    }
}
