import XCTest
@testable import TinyBrainCore

final class BriefEngineTests: XCTestCase {
    func testChunksPreserveEveryCharacterIncludingLongUnicodeLines() {
        let text = String(repeating: "A😀Б", count: 10_001) + "\nкінець"
        let chunks = BriefEngine.chunks(text, maxCharacters: 6_500)
        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 6_500 })
        XCTAssertEqual(chunks.count, 5)
    }

    func testParseRejectsInventedQuoteAndDemotesUnsupportedAgreement() throws {
        let record = meeting("[00:00:03] Треба надіслати звіт.\n[00:00:09] Нічого не погодили.\n[00:00:12] If we agreed on Friday, we could ship.\n[00:00:15] The team has not yet agreed on Friday.\n[00:00:18] The draft remains unapproved.\n[00:00:21] Погодили реліз?")
        let brief = try BriefEngine.parse(#"{"title":"Звіт","summary":"Обговорили звіт.","items":[{"text":"Надіслати звіт","category":"action","status":"agreed","quote":"Треба надіслати звіт."},{"text":"Нібито погодили","category":"decision","status":"agreed","quote":"Нічого не погодили."},{"text":"Умовна згода","category":"decision","status":"agreed","quote":"If we agreed on Friday, we could ship."},{"text":"Заперечена згода","category":"decision","status":"agreed","quote":"The team has not yet agreed on Friday."},{"text":"Частина слова","category":"decision","status":"agreed","quote":"The draft remains unapproved."},{"text":"Питання","category":"decision","status":"agreed","quote":"Погодили реліз?"},{"text":"Вигадка","category":"decision","status":"agreed","quote":"Реліз затвердили."}]}"#, record: record)

        XCTAssertEqual(brief.points.count, 6)
        XCTAssertEqual(brief.points.map(\.status), Array(repeating: .unclear, count: 6))
        XCTAssertEqual(brief.points.map(\.timecode), ["00:00:03", "00:00:09", "00:00:12", "00:00:15", "00:00:18", "00:00:21"])
    }

    func testParseKeepsSupportedRejectedAndDeferredStatuses() throws {
        let record = meeting("[00:00:30] Команда погодила реліз.\n[00:01:00] Варіант B відхилили.\n[00:02:00] Реліз перенесли на п’ятницю.")
        let brief = try BriefEngine.parse(#"{"title":"Статуси","summary":"Зафіксовано три результати.","items":[{"text":"Реліз погоджено","category":"decision","status":"agreed","quote":"Команда погодила реліз."},{"text":"Варіант B не прийнято","category":"decision","status":"rejected","quote":"Варіант B відхилили."},{"text":"Реліз відкладено","category":"decision","status":"deferred","quote":"Реліз перенесли на п’ятницю."}]}"#, record: record)

        XCTAssertEqual(brief.points.map(\.status), [.agreed, .rejected, .deferred])
    }

    func testOwnerAndDueRequireLiteralSupportInQuote() throws {
        let record = meeting("Команда підготує чернетку. Олена надішле звіт у п’ятницю.")
        let brief = try BriefEngine.parse(#"{"title":"Звіт","summary":"Наступні дії.","items":[{"text":"Підготувати чернетку","category":"action","status":"proposed","quote":"Команда підготує чернетку.","owner":"Іван","due":"завтра"},{"text":"Надіслати звіт","category":"action","status":"proposed","quote":"Олена надішле звіт у п’ятницю.","owner":"Олена","due":"п’ятницю"}]}"#, record: record)

        XCTAssertNil(brief.points[0].owner)
        XCTAssertNil(brief.points[0].due)
        XCTAssertEqual(brief.points[1].owner, "Олена")
        XCTAssertEqual(brief.points[1].due, "п’ятницю")
    }

    func testPreviewUsesDerivedSectionsAndExcludesRawDialogue() {
        let record = MemoryRecord(
            title: "Зустріч",
            body: "[00:00:01] Первинна репліка.\nПохідний підсумок:\nWhat this was about:\nПлан релізу.\nDecisions:\n- Запропоновано п’ятницю\nRaw transcript:\nSECRET RAW DIALOGUE",
            kind: .meeting,
            sourcePath: "/fixture/segments.jsonl",
            sourceID: "preview"
        )
        let brief = BriefEngine.preview(record: record)

        XCTAssertTrue(brief.summary.contains("План релізу"))
        XCTAssertFalse(brief.summary.contains("SECRET RAW DIALOGUE"))
        XCTAssertEqual(brief.points.map(\.text), ["Запропоновано п’ятницю"])
        XCTAssertEqual(brief.points.first?.status, .unclear)
        XCTAssertEqual(brief.points.first?.origin, "tinyvoice-summary")
        XCTAssertTrue(brief.points.first?.quote.isEmpty == true)
    }

    func testPreviewKeepsDeadlinesAndRecognizesActionHeadings() {
        let record = MemoryRecord(
            title: "Зустріч",
            body: "Похідний підсумок:\nMy actions:\n15 вересня\nTeam actions:\n1. Перевірити збірку\nCommitments:\n- Надіслати звіт\nSuggested next steps:\n• Узгодити дату\nМої дії:\n2) Підготувати нотатки\nДії команди:\nNo speech was transcribed.",
            kind: .meeting,
            sourcePath: "/fixture/segments.jsonl",
            sourceID: "actions"
        )

        XCTAssertEqual(
            BriefEngine.preview(record: record).points.map(\.text),
            ["15 вересня", "Перевірити збірку", "Надіслати звіт", "Узгодити дату", "Підготувати нотатки"]
        )
    }

    func testSourceHashUsesWholeStableBody() throws {
        let record = meeting("Первинний текст.\nПохідний підсумок:\nПохідний текст.")
        let brief = try BriefEngine.parse(#"{"title":"Назва","summary":"Суть.","items":[]}"#, record: record)

        XCTAssertEqual(brief.sourceHash, MemoryRecord.digest(record.body))
        XCTAssertEqual(brief.sourceHash, BriefEngine.preview(record: record).sourceHash)
    }

    func testMalformedRootThrowsMeaningfulError() {
        XCTAssertThrowsError(try BriefEngine.parse(#"{"title":"Без items"}"#, record: meeting("Текст"))) { error in
            XCTAssertTrue(error.localizedDescription.contains("некоректний JSON"))
        }
    }

    func testDistinctActionsSharingOneQuoteAreNotCollapsed() throws {
        let record = meeting("[00:00:03] Олена надішле звіт, Іван перевірить збірку.")
        let brief = try BriefEngine.parse(#"{"title":"Дії","summary":"Дві наступні дії.","items":[{"text":"Надіслати звіт","category":"action","status":"proposed","quote":"[00:00:03] Олена надішле звіт, Іван перевірить збірку.","owner":"Олена"},{"text":"Перевірити збірку","category":"action","status":"proposed","quote":"[00:00:03] Олена надішле звіт, Іван перевірить збірку.","owner":"Іван"}]}"#,record:record)
        XCTAssertEqual(brief.points.count,2)
        XCTAssertEqual(brief.points.map(\.owner),["Олена","Іван"])
        XCTAssertEqual(brief.points.map(\.timecode),["00:00:03","00:00:03"])
    }

    func testSummaryOnlyMeetingCannotBecomeTranscriptEvidence() async {
        let record = MemoryRecord(title:"Підсумок",body:"Команда погодила реліз.",kind:.meeting,sourcePath:"/fixture/summary.md",sourceID:"summary")
        XCTAssertFalse(BriefEngine.hasPrimaryDialogue(record))
        XCTAssertThrowsError(try BriefEngine.parse(#"{"title":"Реліз","summary":"Погодили реліз.","items":[]}"#,record:record))
        do {
            _ = try await BriefEngine.analyze(record:record,model:"must-not-be-called")
            XCTFail("A derived summary must not be analyzed as a primary dialogue")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Первинний діалог відсутній")) }
    }

    func testSelectedRouteAnalysisKeepsLiteralQuoteAndDecisionValidation() async throws {
        let record = meeting("[00:00:10] Розглянемо запуск у понеділок.")
        let choice = ModelChoice(channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna")
        let response = #"{"title":"План","summary":"Обговорили можливий запуск.","items":[{"text":"Запустити в понеділок","category":"decision","status":"agreed","quote":"Розглянемо запуск у понеділок."}]}"#
        let generator: @Sendable (String, String, Bool) async throws -> String = { _, _, _ in response }

        let brief = try await BriefEngine.analyze(
            record: record, choice: choice, generator: generator
        )

        XCTAssertEqual(brief.model, choice.id)
        XCTAssertEqual(brief.points.count, 1)
        XCTAssertEqual(brief.points[0].quote, "Розглянемо запуск у понеділок.")
        XCTAssertEqual(brief.points[0].status, .unclear)
        XCTAssertTrue(brief.note.contains("знижено"))
    }

    func testSelectedRouteAnalysisRejectsUnsupportedEffortAndFastBeforeProvider() async {
        let record = meeting("Команда обговорила план.")
        let choice = ModelChoice(
            channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna", effectiveModel: "gpt-6-luna",
            capabilities: ModelCapabilities(reasoningEfforts: ["low"])
        )

        do {
            _ = try await BriefEngine.analyze(record: record, choice: choice, effort: "high")
            XCTFail("Unsupported effort must be rejected before provider execution")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("effort"))
        }

        do {
            _ = try await BriefEngine.analyze(record: record, choice: choice, fast: true)
            XCTFail("Unconfirmed Fast must be rejected before provider execution")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Fast"))
        }
    }

    func testRemoteAnalysisRejectsUnboundedChunkCountBeforeFirstProviderCall() async {
        let record = meeting(String(repeating: "One synthetic line.\n", count: 10_000))
        let choice = ModelChoice(channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna")
        do {
            _ = try await BriefEngine.analyze(record: record, choice: choice, generator: { _, _, _ in
                throw BrainError.model("provider was reached")
            })
            XCTFail("An oversized remote meeting must be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("частин"), "Unexpected error: \(error.localizedDescription)")
        }
    }

    func testProposalDecisionNotTreatedAsAgreed() throws {
        let record = meeting("[00:00:10] Petro: Пропоную перенести реліз на вівторок.")
        let brief = try BriefEngine.parse(#"{"title":"Пропозиція","summary":"Обговорили перенесення.","items":[{"text":"Перенести реліз","category":"proposal","status":"proposed","quote":"Пропоную перенести реліз на вівторок."},{"text":"Альтернатива","category":"decision","status":"proposed","quote":"Пропоную перенести реліз на вівторок."}]}"#, record: record)
        XCTAssertEqual(brief.points.count, 2)
        XCTAssertEqual(brief.points[0].status, .proposed)
        XCTAssertEqual(brief.points[1].status, .proposed)
        XCTAssertEqual(brief.points[0].review, .pending)
        XCTAssertEqual(brief.points[1].review, .pending)
    }

    private func meeting(_ body: String) -> MemoryRecord {
        MemoryRecord(title: "Test", body: body, kind: .meeting, sourcePath: "/fixture/segments.jsonl", sourceID: body)
    }
}
