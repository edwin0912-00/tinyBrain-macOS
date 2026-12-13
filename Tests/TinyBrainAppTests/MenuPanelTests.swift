import XCTest
import SwiftUI
import TinyBrainCore
@testable import TinyBrain

@MainActor final class MenuPanelTests: XCTestCase {
    private actor MemoryInferenceProbe {
        private(set) var calls = 0
        func generate(_ choice: ModelChoice, _ packet: MemoryEvidencePacket) -> String {
            calls += 1
            return #"{"answer":"План Aurora погодили.","items":[{"source":1,"quote":"План Aurora погодили."}]}"#
        }
    }

    func testExternalMemoryQuestionRequiresSelectedEvidenceAndExplicitSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-memory-"+UUID().uuidString)
        let suite = "tinybrain-memory-"+UUID().uuidString
        let prefs = UserDefaults(suiteName:suite)!
        defer { cleanup(root,prefs,suite) }
        let probe = MemoryInferenceProbe()
        let model = BrainModel(dataRoot:root,preferences:prefs,startsServices:false,
                               memoryInference:{ choice,packet,_,_ in await probe.generate(choice,packet) })
        let choice = ModelChoice(channel:.claude,model:"sonnet",title:"Claude Sonnet 5",effectiveModel:"claude-sonnet-5")
        model.channelInventory = ModelChannelInventory(choices:[choice],claudeStatus:"ok",codexStatus:"none")
        model.selectMemoryRoute(choice.id)
        let record = MemoryRecord(title:"Aurora",body:"План Aurora погодили.",kind:.meeting,
                                  sourcePath:"/fixture/meeting",sourceID:"meeting")
        _ = try model.store!.ingest(ImportBatch(records:[record]))
        model.query = "Aurora"
        model.ask()
        let beforeSend = await probe.calls
        XCTAssertEqual(beforeSend,0)
        XCTAssertNotNil(model.pendingMemoryRequest)
        XCTAssertTrue(model.pendingMemoryRequest?.selectedIDs.isEmpty == true)
        XCTAssertNil(model.confirmMemoryRequest())
        model.setMemorySourceSelected(record.id,selected:true)
        let task = try XCTUnwrap(model.confirmMemoryRequest())
        await task.value
        let afterSend = await probe.calls
        XCTAssertEqual(afterSend,1)
        XCTAssertTrue(model.answer.contains("План Aurora погодили."))
        let reopened = BrainModel(dataRoot:root,preferences:prefs,startsServices:false)
        XCTAssertEqual(reopened.selectedMemoryRoute, choice.id)
    }

    func testMemoryReviewRejectsChangedSourceAndRouteBeforeSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-memory-"+UUID().uuidString)
        let suite = "tinybrain-memory-"+UUID().uuidString
        let prefs = UserDefaults(suiteName:suite)!
        defer { cleanup(root,prefs,suite) }
        let probe = MemoryInferenceProbe()
        let model = BrainModel(dataRoot:root,preferences:prefs,startsServices:false,
                               memoryInference:{ choice,packet,_,_ in await probe.generate(choice,packet) })
        let sonnet = ModelChoice(channel:.claude,model:"sonnet",title:"Claude Sonnet 5",effectiveModel:"claude-sonnet-5")
        let codex = ModelChoice(channel:.codex,model:"gpt-6-sol",title:"GPT-6 Sol",effectiveModel:"gpt-6-sol")
        model.channelInventory = ModelChannelInventory(choices:[sonnet,codex],claudeStatus:"ok",codexStatus:"ok")
        model.selectMemoryRoute(sonnet.id)
        var record = MemoryRecord(title:"Aurora",body:"План Aurora погодили.",kind:.meeting,
                                  sourcePath:"/fixture/meeting",sourceID:"meeting")
        _ = try model.store!.ingest(ImportBatch(records:[record]))
        model.query = "Aurora"; model.ask(); model.setMemorySourceSelected(record.id,selected:true)
        record.body = "План Aurora змінили."
        _ = try model.store!.ingest(ImportBatch(records:[record]))
        XCTAssertNil(model.confirmMemoryRequest())
        let afterChangedSource = await probe.calls
        XCTAssertEqual(afterChangedSource,0)
        model.query = "Aurora"; model.ask(); model.setMemorySourceSelected(record.id,selected:true)
        model.selectMemoryRoute(codex.id)
        XCTAssertNil(model.confirmMemoryRequest())
        let afterChangedRoute = await probe.calls
        XCTAssertEqual(afterChangedRoute,0)
        model.selectMemoryRoute(sonnet.id)
        model.query = "Aurora"; model.ask(); model.setMemorySourceSelected(record.id,selected:true)
        model.query = "Інше питання"
        XCTAssertNil(model.confirmMemoryRequest())
        let afterChangedQuestion = await probe.calls
        XCTAssertEqual(afterChangedQuestion,0)
    }

    func testMemoryReviewRejectsKnownSecretBeforeInjectedProvider() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-memory-"+UUID().uuidString)
        let suite = "tinybrain-memory-"+UUID().uuidString
        let prefs = UserDefaults(suiteName:suite)!
        defer { cleanup(root,prefs,suite) }
        let probe = MemoryInferenceProbe()
        let model = BrainModel(dataRoot:root,preferences:prefs,startsServices:false,
                               memoryInference:{ choice,packet,_,_ in await probe.generate(choice,packet) })
        let choice = ModelChoice(channel:.claude,model:"sonnet",title:"Claude Sonnet 5",effectiveModel:"claude-sonnet-5")
        model.channelInventory = ModelChannelInventory(choices:[choice],claudeStatus:"ok",codexStatus:"none")
        model.selectMemoryRoute(choice.id)
        let record = MemoryRecord(title:"Aurora",body:"Aurora sk-proj-0123456789abcdefghijklmnop",kind:.note,
                                  sourcePath:"/fixture/secret",sourceID:"secret")
        _ = try model.store!.ingest(ImportBatch(records:[record]))
        model.query = "Aurora"; model.ask(); model.setMemorySourceSelected(record.id,selected:true)
        XCTAssertNil(model.confirmMemoryRequest())
        XCTAssertTrue(model.memoryReviewError?.contains("секрету") == true)
        let count = await probe.calls
        XCTAssertEqual(count,0)
    }

    func testPermissionSetupRequestsMissingGrantInOrder() {
        XCTAssertEqual(DataSafetySection.nextPermissionStep(accessibility: false, screen: false), .accessibility)
        XCTAssertEqual(DataSafetySection.nextPermissionStep(accessibility: true, screen: false), .screen)
        XCTAssertEqual(DataSafetySection.nextPermissionStep(accessibility: true, screen: true), .complete)
    }

    private func fixture() -> (BrainModel,URL,UserDefaults,String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-panel-"+UUID().uuidString)
        let suite = "tinybrain-panel-"+UUID().uuidString
        let preferences = UserDefaults(suiteName:suite)!
        return (BrainModel(dataRoot:root,preferences:preferences,startsServices:false),root,preferences,suite)
    }
    private func cleanup(_ root:URL,_ preferences:UserDefaults,_ suite:String) {
        preferences.removePersistentDomain(forName:suite)
        try? FileManager.default.removeItem(at:root)
    }

    func testPanelSearchLeavesLibraryAndDraftsUntouched() async throws {
        let (model,root,prefs,suite) = fixture(); defer { cleanup(root,prefs,suite) }
        let record = MemoryRecord(title:"Тестовий мітинг",body:"Обговорили Aurora.",kind:.meeting,sourcePath:"/fixture/meeting.txt",sourceID:"meeting")
        _ = try model.store!.ingest(ImportBatch(records:[record]))
        model.reload(); model.query = "інший пошук"; model.writingText = "Моя чернетка"; model.discussionInput = "Не надіслано"
        let selection = model.selectedID
        let hits = try await model.panelSearch("Aurora")
        XCTAssertEqual(hits.map(\.id),[record.id])
        XCTAssertEqual(model.query,"інший пошук")
        XCTAssertEqual(model.selectedID,selection)
        XCTAssertEqual(model.writingText,"Моя чернетка")
        XCTAssertEqual(model.discussionInput,"Не надіслано")
    }

    func testExplicitNavigationOpensTargetWithoutClearingDrafts() async throws {
        let (model,root,prefs,suite) = fixture(); defer { cleanup(root,prefs,suite) }
        let first = MemoryRecord(title:"Один",body:"Перший запис",kind:.meeting,sourcePath:"/fixture/one",sourceID:"one")
        let second = MemoryRecord(title:"Два",body:"Другий запис",kind:.note,sourcePath:"/fixture/two",sourceID:"two")
        _ = try model.store!.ingest(ImportBatch(records:[first,second])); model.reload()
        model.writingText = "Мій текст"; model.draftText = "Моя виправлена версія"; model.discussionInput = "Моє питання"
        model.navigate(to:.library,search:"",recordID:first.id)
        XCTAssertEqual(model.selectedID,first.id)
        XCTAssertEqual(model.query,"")
        XCTAssertEqual(model.writingText,"Мій текст")
        XCTAssertEqual(model.draftText,"Моя виправлена версія")
        XCTAssertEqual(model.discussionInput,"Моє питання")
    }

    func testMenuPreferencesPersistWithoutLibraryObservers() async {
        let (model,root,prefs,suite) = fixture(); defer { cleanup(root,prefs,suite) }
        model.syncEnabled = false; model.includeKnowledgeInWriting = true
        model.models = ["local-quick","local-analysis"]
        model.writingText = "Текст"; model.draftText = "Збережи цю чернетку"; model.writingSuggestion = "стара підказка"
        model.selectModel("local-quick"); model.selectModel("local-analysis",forAnalysis:true)
        XCTAssertEqual(model.writingSuggestion,"")
        XCTAssertEqual(model.draftText,"Збережи цю чернетку")
        let reopened = BrainModel(dataRoot:root,preferences:prefs,startsServices:false)
        XCTAssertFalse(reopened.syncEnabled)
        XCTAssertTrue(reopened.includeKnowledgeInWriting)
        XCTAssertEqual(reopened.selectedModel,"local-quick")
        XCTAssertEqual(reopened.selectedAnalysisModel,"local-analysis")
        XCTAssertNil(reopened.lastSync)
        model.selectModel("missing")
        XCTAssertEqual(model.selectedModel,"local-quick")
    }

    func testCodexUsesTheSharedSmartBrainRoute() {
        let (model,root,prefs,suite) = fixture(); defer { cleanup(root,prefs,suite) }
        model.assistant.shortRoute = "ollama:local-quick"
        model.assistant.replyRoute = "claude:sonnet"
        model.assistant.codexRoute = "codex:gpt-6-sol"
        XCTAssertEqual(model.replyRoute(for: "com.openai.codex"), "claude:sonnet")
        XCTAssertEqual(model.replyRoute(for: "com.apple.mail"), "claude:sonnet")
        let reopened = BrainModel(dataRoot:root,preferences:prefs,startsServices:false)
        XCTAssertEqual(reopened.assistant.shortRoute, "ollama:local-quick")
        XCTAssertEqual(reopened.assistant.replyRoute, "claude:sonnet")
        XCTAssertEqual(reopened.assistant.codexRoute, "codex:gpt-6-sol")
    }

    func testListRefreshDoesNotReplaceChosenModelsOrStartAnalysis() async throws {
        let (_,root,prefs,suite) = fixture(); defer { cleanup(root,prefs,suite) }
        prefs.set("my-chosen-model",forKey:"analysisModel")
        let model = BrainModel(dataRoot:root,preferences:prefs,startsServices:false,loadModels:{["another-model"]})
        let record = MemoryRecord(title:"Документ",body:"Не аналізуй під час refresh.",kind:.note,sourcePath:"/fixture/one",sourceID:"one")
        _ = try model.store!.ingest(ImportBatch(records:[record])); model.reload()
        await model.refreshModels()
        XCTAssertEqual(model.models,["another-model"])
        XCTAssertEqual(model.selectedAnalysisModel,"my-chosen-model")
        XCTAssertFalse(model.isRefreshingModels)
        XCTAssertFalse(model.isAnalyzing)
        XCTAssertNil(model.recordWorkspace)
    }

    func testModelRefreshDoesNotAutoAnalyzePersistedLibrarySelection() async throws {
        let (model, root, prefs, suite) = fixture(); defer { cleanup(root, prefs, suite) }
        let record = MemoryRecord(title:"Synthetic plan", body:"Private synthetic meeting facts", kind:.meeting,
                                  sourcePath:"/fixture/meeting", sourceID:"meeting")
        _ = try model.store!.ingest(ImportBatch(records:[record])); model.reload()
        model.selectedSection = .meetings
        model.selectedID = record.id
        await model.refreshModels()
        XCTAssertFalse(model.isAnalyzing)
        XCTAssertNil(model.recordWorkspace)
    }

    func testDiscussionDraftSurvivesSameRecordRevisionChange() async throws {
        let (model,root,prefs,suite) = fixture(); defer { cleanup(root,prefs,suite) }
        var record = MemoryRecord(title:"Зустріч",body:"Перший текст.",kind:.meeting,sourcePath:"/fixture/segments.jsonl",sourceID:"one")
        _ = try model.store!.ingest(ImportBatch(records:[record])); model.reload(); model.processSelectedRecord()
        model.discussionInput = "Моє незавершене питання"
        record.body = "Джерело змінилось після синхронізації."
        _ = try model.store!.ingest(ImportBatch(records:[record])); model.reload(); model.processSelectedRecord()
        XCTAssertEqual(model.discussionInput,"Моє незавершене питання")
        XCTAssertTrue(model.discussionError?.contains("оновилося") == true)
    }

    func testPanelLookupAndNavigationUseTheSameBoundedQuery() async throws {
        let (model,root,prefs,suite) = fixture(); defer { cleanup(root,prefs,suite) }
        let record = MemoryRecord(title:"Aurora",body:"План Aurora.",kind:.note,sourcePath:"/fixture/one",sourceID:"one")
        _ = try model.store!.ingest(ImportBatch(records:[record])); model.reload()
        let longQuery = "Aurora " + String(repeating:" ",count:300) + "not-in-source"
        let hits = try await model.panelSearch(longQuery)
        model.navigate(to:.library,search:BrainModel.panelQuery(longQuery),recordID:hits.first?.id)
        XCTAssertEqual(model.selectedID,record.id)
        XCTAssertEqual(model.query.count,300)
    }

    func testTitleAndDictionaryDraftAreOwnedBySharedModel() async {
        let (model,root,prefs,suite) = fixture(); defer { cleanup(root,prefs,suite) }
        model.writingTitle = "Не загуби назву"
        model.dictionaryDraft = DictionaryDraft()
        model.dictionaryDraft?.term = "Незбережений термін"
        model.dictionaryDraft?.aliases = "Alias"
        model.navigate(to:.writing)
        model.navigate(to:.library)
        XCTAssertEqual(model.writingTitle,"Не загуби назву")
        XCTAssertEqual(model.dictionaryDraft?.term,"Незбережений термін")
        XCTAssertEqual(model.dictionaryDraft?.aliases,"Alias")
    }

    func testDiscussionReturnDistinguishesNewlineAndComposition() {
        XCTAssertEqual(DiscussionReturnAction.resolve(modifiers:[],hasMarkedText:false),.send)
        XCTAssertEqual(DiscussionReturnAction.resolve(modifiers:.capsLock,hasMarkedText:false),.send)
        XCTAssertEqual(DiscussionReturnAction.resolve(modifiers:.shift,hasMarkedText:false),.newline)
        for modifiers:EventModifiers in [.command,.control,.option,[.command,.shift]] {
            XCTAssertEqual(DiscussionReturnAction.resolve(modifiers:modifiers,hasMarkedText:false),.native)
        }
        XCTAssertEqual(DiscussionReturnAction.resolve(modifiers:[],hasMarkedText:true),.native)
        XCTAssertEqual(DiscussionReturnAction.resolve(modifiers:.shift,hasMarkedText:true),.native)
    }

    func testDiscussionSubmissionGuardsKeepTheDraft() throws {
        let (model,root,prefs,suite) = fixture(); defer { cleanup(root,prefs,suite) }
        let record = MemoryRecord(title:"Клавіші",body:"Синтетичний запис.",kind:.note,sourcePath:"/fixture/enter",sourceID:"enter")
        _ = try model.store!.ingest(ImportBatch(records:[record])); model.reload(); model.processSelectedRecord()
        model.discussionInput = " \n\t"; model.sendDiscussion()
        XCTAssertTrue(model.discussionMessages.isEmpty)
        XCTAssertEqual(model.discussionInput," \n\t")
        model.discussionInput = "Не загуби питання"; model.sendDiscussion()
        XCTAssertTrue(model.discussionMessages.isEmpty)
        XCTAssertEqual(model.discussionInput,"Не загуби питання")
        model.models = [model.selectedAnalysisModel]
        model.isDiscussing = true; model.sendDiscussion(); model.isDiscussing = false
        model.isAnalyzing = true; model.sendDiscussion(); model.isAnalyzing = false
        XCTAssertTrue(model.discussionMessages.isEmpty)
        XCTAssertEqual(model.discussionInput,"Не загуби питання")
        model.discussionInput = String(repeating:"x",count:5001); model.sendDiscussion()
        XCTAssertTrue(model.discussionMessages.isEmpty)
        XCTAssertEqual(model.discussionInput.count,5001)
    }

    func testOneClickLibrarySectionRouting() async throws {
        let (model,root,prefs,suite) = fixture(); defer { cleanup(root,prefs,suite) }
        let meeting = MemoryRecord(title:"Мітинг 1",body:"Зустріч з командою",kind:.meeting,sourcePath:"/fixture/m1",sourceID:"m1")
        let dictation = MemoryRecord(title:"Диктовка 1",body:"Аудіо запис",kind:.dictation,sourcePath:"/fixture/d1",sourceID:"d1")
        let note = MemoryRecord(title:"Нотатка 1",body:"Текст нотатки",kind:.note,sourcePath:"/fixture/n1",sourceID:"n1")
        _ = try model.store!.ingest(ImportBatch(records:[meeting,dictation,note]))
        model.reload()

        XCTAssertEqual(model.totalCount, 3)
        XCTAssertEqual(model.counts[.meeting], 1)
        XCTAssertEqual(model.counts[.dictation], 1)
        XCTAssertEqual(model.counts[.note], 1)

        // Route to meetings
        model.navigate(to: .meetings)
        XCTAssertEqual(model.selectedSection, .meetings)
        XCTAssertEqual(model.query, "")

        // Route to dictations
        model.navigate(to: .dictations)
        XCTAssertEqual(model.selectedSection, .dictations)
        XCTAssertEqual(model.query, "")

        // Route to library with note search
        model.navigate(to: .library, search: MemoryKind.note.title)
        XCTAssertEqual(model.selectedSection, .library)
        XCTAssertEqual(model.query, "Нотатка")

        // Route to assistant
        model.navigate(to: .assistant)
        XCTAssertEqual(model.selectedSection, .assistant)

        // Route to writing
        model.navigate(to: .writing)
        XCTAssertEqual(model.selectedSection, .writing)
    }
}
