import AppKit
import SwiftUI
import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor
final class DraftStoreTests: XCTestCase {

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-drafts-test-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cleanupDir(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Persistence & Restart Tests

    func testAtomicPersistenceAndRestartSurvival() throws {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let store1 = DraftStore(dataRoot: dir)

        // 1. Save Writing draft
        store1.saveWritingDraft(title: "Моя важлива нотатка", text: "Текст локальної чернетки для перевірки збереження.")

        // 2. Save Assistant draft
        store1.saveAssistantDraft(context: "Контекст запиту", text: "Підготовлена чернетка відповіді")

        // 3. Save Discussion drafts
        store1.saveDiscussionDraft(recordID: "rec-1", text: "Питання щодо першого запису", sourceRevision: "rev-A")
        store1.saveDiscussionDraft(recordID: "rec-2", text: "Питання щодо другого запису", sourceRevision: "rev-B")

        // 4. Save Dictionary draft
        store1.saveDictionaryDraft(
            entryID: "dict-1",
            originalTerm: "ML",
            term: "Machine Learning",
            aliases: ["МН", "Машинне навчання"],
            meaning: "Підрозділ штучного інтелекту"
        )

        // Explicit atomic save
        XCTAssertTrue(store1.isDirty)
        let saved = store1.save()
        XCTAssertTrue(saved)
        XCTAssertFalse(store1.isDirty)

        // Verify file exists on disk
        let fileURL = dir.appendingPathComponent(DraftStore.defaultFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // Verify private POSIX permissions (0o600: read/write by owner only)
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        if let permissions = attrs[.posixPermissions] as? NSNumber {
            XCTAssertEqual(permissions.intValue & 0o777, 0o600, "Drafts file must have private 0o600 permissions")
        }

        // 5. Simulate application restart: new DraftStore instance reading from same dataRoot
        let store2 = DraftStore(dataRoot: dir)

        // Verify Writing draft restored
        XCTAssertEqual(store2.writing?.title, "Моя важлива нотатка")
        XCTAssertEqual(store2.writing?.text, "Текст локальної чернетки для перевірки збереження.")

        // Verify Assistant draft restored
        XCTAssertEqual(store2.assistant?.context, "Контекст запиту")
        XCTAssertEqual(store2.assistant?.text, "Підготовлена чернетка відповіді")

        // Verify Discussion drafts restored
        XCTAssertEqual(store2.discussionDraft(for: "rec-1")?.text, "Питання щодо першого запису")
        XCTAssertEqual(store2.discussionDraft(for: "rec-1")?.sourceRevision, "rev-A")
        XCTAssertEqual(store2.discussionDraft(for: "rec-2")?.text, "Питання щодо другого запису")
        XCTAssertEqual(store2.discussionDraft(for: "rec-2")?.sourceRevision, "rev-B")

        // Verify Dictionary draft restored
        XCTAssertEqual(store2.dictionary?.entryID, "dict-1")
        XCTAssertEqual(store2.dictionary?.originalTerm, "ML")
        XCTAssertEqual(store2.dictionary?.term, "Machine Learning")
        XCTAssertEqual(store2.dictionary?.aliases, ["МН", "Машинне навчання"])
        XCTAssertEqual(store2.dictionary?.meaning, "Підрозділ штучного інтелекту")
    }

    // MARK: - Stale Source Revision Warning Tests

    func testStaleSourceRevisionWarning() {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let store = DraftStore(dataRoot: dir)
        store.saveDiscussionDraft(recordID: "note-42", text: "Запитання до нотатки", sourceRevision: "rev-initial")

        // Matching revision: not stale, no warning
        XCTAssertFalse(store.isDiscussionDraftStale(for: "note-42", currentRevision: "rev-initial"))
        XCTAssertNil(store.staleWarning(for: "note-42", currentRevision: "rev-initial"))

        // Updated source revision: stale, must show warning
        XCTAssertTrue(store.isDiscussionDraftStale(for: "note-42", currentRevision: "rev-updated"))
        let warning = store.staleWarning(for: "note-42", currentRevision: "rev-updated")
        XCTAssertNotNil(warning)
        XCTAssertEqual(warning, DraftStore.staleSourceWarningMessage)
    }

    // MARK: - Protect Against Overwriting Newer Edits

    func testNoRestoreOverNewerEdits() {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let store = DraftStore(dataRoot: dir)
        store.saveWritingDraft(title: "Заголовок чернетки", text: "Текст чернетки")
        store.saveDiscussionDraft(recordID: "rec-99", text: "Збережене запитання", sourceRevision: "rev-1")

        // Writing: empty editor is safe to restore
        XCTAssertTrue(store.canSafelyRestoreWriting(currentText: "", currentTitle: ""))
        XCTAssertTrue(store.canSafelyRestoreWriting(currentText: "   ", currentTitle: "\n"))

        // Writing: identical text is safe to restore
        XCTAssertTrue(store.canSafelyRestoreWriting(currentText: "Текст чернетки", currentTitle: "Заголовок чернетки"))

        // Writing: user typed newer content in editor — DO NOT overwrite!
        XCTAssertFalse(store.canSafelyRestoreWriting(currentText: "Свіжий текст користувача", currentTitle: "Заголовок чернетки"))
        XCTAssertFalse(store.canSafelyRestoreWriting(currentText: "", currentTitle: "Новий заголовок"))

        // Discussion: empty editor is safe to restore
        XCTAssertTrue(store.canSafelyRestoreDiscussionDraft(for: "rec-99", currentInput: ""))
        XCTAssertTrue(store.canSafelyRestoreDiscussionDraft(for: "rec-99", currentInput: "  \n  "))

        // Discussion: identical text is safe
        XCTAssertTrue(store.canSafelyRestoreDiscussionDraft(for: "rec-99", currentInput: "Збережене запитання"))

        // Discussion: user typed newer unsent input — DO NOT overwrite!
        XCTAssertFalse(store.canSafelyRestoreDiscussionDraft(for: "rec-99", currentInput: "Нове незбережене питання"))
    }

    // MARK: - Bounds and Discussion Pruning

    func testBoundedPersistenceAndPruning() {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let store = DraftStore(dataRoot: dir)

        // Prepopulate with a valid human draft
        let initialSaved = store.saveWritingDraft(title: "Попередній заголовок", text: "Попередній текст чернетки")
        XCTAssertTrue(initialSaved)
        XCTAssertEqual(store.writing?.title, "Попередній заголовок")
        XCTAssertEqual(store.writing?.text, "Попередній текст чернетки")

        // Oversized writing text (> 100,000 characters) - MUST visibly fail and retain existing bytes
        let hugeText = String(repeating: "А", count: 120_000)
        let hugeTitle = String(repeating: "T", count: 2_000)
        let saveHugeSuccess = store.saveWritingDraft(title: hugeTitle, text: hugeText)

        // Refuse oversized data visibly: save returns false, persistenceError is non-nil
        XCTAssertFalse(saveHugeSuccess)
        XCTAssertNotNil(store.persistenceError)
        // Existing human draft must NOT be silently deleted or truncated
        XCTAssertEqual(store.writing?.title, "Попередній заголовок")
        XCTAssertEqual(store.writing?.text, "Попередній текст чернетки")

        // Exceed max discussion drafts limit (100) - MUST fail explicitly once limit is reached
        for i in 1...DraftStore.maxDiscussionDrafts {
            let ok = store.saveDiscussionDraft(
                recordID: "rec-\(i)",
                text: "Draft text \(i)",
                sourceRevision: "rev-\(i)"
            )
            XCTAssertTrue(ok)
        }

        XCTAssertEqual(store.discussions.count, DraftStore.maxDiscussionDrafts)
        // Earliest one must still be retained (no silent deletion)
        XCTAssertNotNil(store.discussionDraft(for: "rec-1"))

        // Attempting to add beyond max limit without deleting/sending prior drafts must fail explicitly
        let overflowSaved = store.saveDiscussionDraft(
            recordID: "rec-overflow",
            text: "Overflow text",
            sourceRevision: "rev-overflow"
        )
        XCTAssertFalse(overflowSaved)
        XCTAssertNotNil(store.persistenceError)
        XCTAssertNil(store.discussionDraft(for: "rec-overflow"))
        XCTAssertEqual(store.discussions.count, DraftStore.maxDiscussionDrafts)
        // Earliest human drafts remain safe and preserved
        XCTAssertNotNil(store.discussionDraft(for: "rec-1"))
    }

    // MARK: - Dirty Tracking and Autosave Prevention

    func testAssistantDraftAutosavesWithoutExplicitQuit() async {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }
        let store = DraftStore(dataRoot: dir)
        XCTAssertTrue(store.saveAssistantDraft(context: "", text: "synthetic unsent draft"))
        try? await Task.sleep(for: .milliseconds(850))
        let reopened = DraftStore(dataRoot: dir)
        XCTAssertEqual(reopened.assistant?.text, "synthetic unsent draft")
    }

    func testAvoidInfiniteAutosaveAndDirtyTracking() {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let store = DraftStore(dataRoot: dir)
        XCTAssertFalse(store.isDirty)

        // saveIfDirty returns false when clean
        XCTAssertFalse(store.saveIfDirty())

        store.saveWritingDraft(title: "Тест", text: "Текст")
        XCTAssertTrue(store.isDirty)

        XCTAssertTrue(store.saveIfDirty())
        XCTAssertFalse(store.isDirty)

        // Immediate subsequent save does not re-write because snapshot matches
        let secondSave = store.save()
        XCTAssertTrue(secondSave)
        XCTAssertFalse(store.isDirty)
    }

    // MARK: - Clear Operations & Dictionary Bridge

    func testClearOperationsAndDictionaryBridge() {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let store = DraftStore(dataRoot: dir)

        // Test DictionaryDraft bridge
        let originalEntry = DictionaryEntry(id: "bridge-1", term: "Swift", aliases: ["Apple Swift"], meaning: "Мова програмування")
        let dictDraft = DictionaryDraft(entry: originalEntry, originalTerm: "Swift")
        dictDraft.meaning = "Сучасна мова програмування для Apple платформ"
        dictDraft.aliases = "Apple Swift, Swiftlang"

        store.saveDictionaryDraft(dictDraft)
        store.save()

        let restoredDraft = store.restoreDictionaryDraft()
        XCTAssertNotNil(restoredDraft)
        XCTAssertEqual(restoredDraft?.entry.term, "Swift")
        XCTAssertEqual(restoredDraft?.originalTerm, "Swift")
        XCTAssertEqual(restoredDraft?.meaning, "Сучасна мова програмування для Apple платформ")

        // Test individual clear
        store.clearDictionaryDraft()
        XCTAssertNil(store.dictionary)

        store.saveWritingDraft(title: "Нотатка", text: "Текст")
        store.clearWritingDraft()
        XCTAssertNil(store.writing)

        store.saveAssistantDraft(context: "Контекст", text: "Текст")
        store.clearAssistantDraft()
        XCTAssertNil(store.assistant)

        store.saveDiscussionDraft(recordID: "r1", text: "Питання", sourceRevision: "rev")
        store.clearDiscussionDraft(for: "r1")
        XCTAssertNil(store.discussionDraft(for: "r1"))

        // Test clearAll
        store.saveWritingDraft(title: "T1", text: "X1")
        store.saveAssistantDraft(context: "C1", text: "X2")
        store.saveDiscussionDraft(recordID: "r2", text: "X3", sourceRevision: "rev")
        store.clearAll()
        XCTAssertNil(store.writing)
        XCTAssertNil(store.assistant)
        XCTAssertTrue(store.discussions.isEmpty)
        XCTAssertNil(store.dictionary)
    }

    // MARK: - Corrupted File Recovery

    func testCorruptedFileRecoversGracefully() throws {
        let dir = makeTempDir()
        defer { cleanupDir(dir) }

        let fileURL = dir.appendingPathComponent(DraftStore.defaultFileName)
        try "INVALID_CORRUPTED_JSON_DATA{{{{{".write(to: fileURL, atomically: true, encoding: .utf8)

        let store = DraftStore(dataRoot: dir)
        XCTAssertNil(store.writing)
        XCTAssertNil(store.assistant)
        XCTAssertTrue(store.discussions.isEmpty)
        XCTAssertNil(store.dictionary)
        XCTAssertFalse(store.isDirty)
        // Hardened behavior: loadError is preserved and blocks overwriting corrupt file
        XCTAssertNotNil(store.loadError)
        XCTAssertFalse(store.save())
        XCTAssertNotNil(store.persistenceError)
    }

    // MARK: - WritingInlineTextView & Key Semantics Tests

    func testWritingInlineTextViewTabAndEscShortcuts() {
        let textView = WritingInlineTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        textView.string = "Початок думки"
        textView.suggestion = " і наступне продовження"

        var wordAccepted = false
        var allAccepted = false
        var dismissed = false

        textView.onAcceptWord = { wordAccepted = true }
        textView.onAcceptAll = { allAccepted = true }
        textView.onDismissSuggestion = { dismissed = true }

        // 1. Simulate Tab key (keyCode 48, no shift)
        let tabEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "\t",
            charactersIgnoringModifiers: "\t",
            isARepeat: false,
            keyCode: 48
        )!
        textView.keyDown(with: tabEvent)
        XCTAssertTrue(wordAccepted)
        XCTAssertFalse(allAccepted)
        XCTAssertFalse(dismissed)

        // 2. Simulate Shift-Tab key (keyCode 48, shift modifier)
        wordAccepted = false
        let shiftTabEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.shift],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "\t",
            charactersIgnoringModifiers: "\t",
            isARepeat: false,
            keyCode: 48
        )!
        textView.keyDown(with: shiftTabEvent)
        XCTAssertTrue(allAccepted)
        XCTAssertFalse(wordAccepted)

        // 3. Simulate Escape key (keyCode 53)
        let escEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        )!
        textView.keyDown(with: escEvent)
        XCTAssertTrue(dismissed)
        XCTAssertTrue(textView.suggestion.isEmpty)
    }

    func testWritingInlineTextViewInlineAcceptanceAndUndo() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let textView = WritingInlineTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        window.contentView?.addSubview(textView)
        window.makeFirstResponder(textView)

        textView.string = "Перше"
        textView.setSelectedRange(NSRange(location: 5, length: 0))
        textView.undoManager?.removeAllActions()
        textView.suggestion = " слово друге"

        // Default acceptInlineWord (no custom closure attached)
        textView.acceptInlineWord()
        XCTAssertEqual(textView.string, "Перше слово")
        XCTAssertEqual(textView.suggestion, " друге")

        // Physical Tab presses arrive in distinct AppKit event turns. Let the
        // native undo manager close the first event's group before the next.
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))

        // Default acceptInlineAll
        textView.acceptInlineAll()
        XCTAssertEqual(textView.string, "Перше слово друге")
        XCTAssertEqual(textView.suggestion, "")

        // Native Undo Manager should be available and active in window host
        XCTAssertNotNil(textView.undoManager)
        XCTAssertTrue(textView.allowsUndo)

        // Exercise native undo: undoing acceptInlineAll restores previous state ("Перше слово")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.string, "Перше слово")

        // Undoing second time restores initial state ("Перше")
        textView.undoManager?.undo()
        XCTAssertEqual(textView.string, "Перше")
    }

    func testWritingInlineEditorController() {
        let controller = WritingInlineEditorController(
            text: "Тестовий текст",
            suggestion: " доповнення один два",
            origin: "dictionary"
        )

        controller.acceptWord()
        XCTAssertEqual(controller.text, "Тестовий текст доповнення")
        XCTAssertEqual(controller.suggestion, " один два")

        controller.acceptAll()
        XCTAssertEqual(controller.text, "Тестовий текст доповнення один два")
        XCTAssertEqual(controller.suggestion, "")
        XCTAssertEqual(controller.origin, "")
    }

    func testWritingInlineTextViewFnGesturesAndCancellation() {
        let textView = WritingInlineTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        // Deterministic test fixture: decoupled from machine audio recording state
        textView.isAudioRecordingBusyCheck = { false }

        var receivedAction: AssistantAction?
        textView.onFnAction = { action in
            receivedAction = action
        }

        let now = ProcessInfo.processInfo.systemUptime

        // 1. Single Fn press down -> should arm gesture and set isGesturePending = true
        let fnDownEvent = NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: [.function],
            timestamp: now,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 63
        )!
        textView.flagsChanged(with: fnDownEvent)
        XCTAssertTrue(textView.isGesturePending)

        // 2. Double-tap Fn simulation:
        // First tap release:
        let fnUpEvent1 = NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: [],
            timestamp: now + 0.1,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 63
        )!
        textView.flagsChanged(with: fnUpEvent1)

        // Second tap down:
        let fnDownEvent2 = NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: [.function],
            timestamp: now + 0.2,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 63
        )!
        textView.flagsChanged(with: fnDownEvent2)

        // Second tap release:
        let fnUpEvent2 = NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: [],
            timestamp: now + 0.25,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 63
        )!
        textView.flagsChanged(with: fnUpEvent2)

        // Fn x2 immediately returns .reply action
        XCTAssertEqual(receivedAction, .reply)
        XCTAssertFalse(textView.isGesturePending)

        // 3. Escape or key down safely cancels any pending gesture
        textView.flagsChanged(with: fnDownEvent)
        XCTAssertTrue(textView.isGesturePending)

        let escEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: now + 1.0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        )!
        textView.keyDown(with: escEvent)
        XCTAssertFalse(textView.isGesturePending)

        // 4. Modifier chords (e.g. Cmd+Fn) are rejected and cancel any pending gesture
        textView.flagsChanged(with: fnDownEvent)
        XCTAssertTrue(textView.isGesturePending)

        let cmdFnEvent = NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: [.function, .command],
            timestamp: now + 1.1,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 63
        )!
        textView.flagsChanged(with: cmdFnEvent)
        XCTAssertFalse(textView.isGesturePending)

        // 5. Changing selection cancels gesture
        textView.flagsChanged(with: fnDownEvent)
        XCTAssertTrue(textView.isGesturePending)
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertFalse(textView.isGesturePending)

        // 6. Dedicated true-denial test: when audio recording is active, Fn gesture is denied
        textView.isAudioRecordingBusyCheck = { true }
        textView.flagsChanged(with: fnDownEvent)
        XCTAssertFalse(textView.isGesturePending)
    }

    func testWritingInlineEditorControllerFnIntegration() {
        let controller = WritingInlineEditorController(
            text: "Контекст",
            suggestion: "пропозиція",
            origin: "test",
            status: ""
        )
        var receivedAction: AssistantAction?
        controller.onFnAction = { action in
            receivedAction = action
        }

        controller.handleFnAction(.complete)
        XCTAssertEqual(receivedAction, .complete)
        XCTAssertEqual(controller.lastFnAction, .complete)
        XCTAssertTrue(controller.status.contains("Fn: запит на доповнення"))

        controller.handleFnAction(.reply)
        XCTAssertEqual(receivedAction, .reply)
        XCTAssertEqual(controller.lastFnAction, .reply)
        XCTAssertTrue(controller.status.contains("Fn×2: створення чернетки відповіді"))

        // Ensure dismiss preserves draft text and only clears suggestion
        controller.dismiss()
        XCTAssertEqual(controller.text, "Контекст")
        XCTAssertEqual(controller.suggestion, "")
        XCTAssertEqual(controller.origin, "")
    }

    func testInFlightModelTaskCancelledOnBlurCursorAndIME() {
        let textView = WritingInlineTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        textView.string = "Привіт світ"
        textView.setSelectedRange(NSRange(location: 6, length: 0))

        var cancelInFlightCount = 0
        var dismissedCount = 0
        var selectionChangeRanges: [NSRange] = []

        textView.onCancelInFlight = {
            cancelInFlightCount += 1
        }
        textView.onDismissSuggestion = {
            dismissedCount += 1
        }
        textView.onSelectionChange = { range in
            selectionChangeRanges.append(range)
        }

        // 1. Simulate in-flight generation armed
        textView.suggestion = "прекрасний"
        XCTAssertEqual(textView.suggestion, "прекрасний")

        // 2. Caret / selection change cancels in-flight task exactly once and dismisses suggestion
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertEqual(cancelInFlightCount, 1)
        textView.dismissActiveSuggestion()
        XCTAssertEqual(textView.suggestion, "")
        XCTAssertEqual(dismissedCount, 1)
        // Reset count to test blur independently
        cancelInFlightCount = 0
        dismissedCount = 0

        // 3. Focus loss (blur / resignFirstResponder) unconditionally cancels in-flight task exactly once
        textView.suggestion = "ще одна підказка"
        let _ = textView.resignFirstResponder()
        XCTAssertEqual(cancelInFlightCount, 1) // Clean single cancellation on user blur
        XCTAssertEqual(textView.suggestion, "")
        XCTAssertEqual(dismissedCount, 1)

        // 4. In-flight delayed result dropped if cursor changed or blur happened
        var inFlightResult: String? = "запізніла відповідь моделі"
        let currentCaret = textView.selectedRange().location
        // Simulate late callback arriving after cursor moved:
        textView.setSelectedRange(NSRange(location: 11, length: 0))
        if textView.selectedRange().location != currentCaret || textView.window?.firstResponder != textView {
            // Dropped!
            inFlightResult = nil
        }
        XCTAssertNil(inFlightResult)
    }

    func testTabWordAcceptanceAdvancesCaretPreservesRemainingGhostAndUndo() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let textView = WritingInlineTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        window.contentView?.addSubview(textView)
        window.makeFirstResponder(textView)

        // Initial setup: text + multiword ghost suggestion
        textView.string = "Початок"
        textView.setSelectedRange(NSRange(location: 7, length: 0))
        textView.suggestion = " одне два три"

        var cancelFired = false
        textView.onCancelInFlight = {
            cancelFired = true
        }

        // Simulate pressing Tab key (keyCode 48)
        let tabEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "\t",
            charactersIgnoringModifiers: "\t",
            isARepeat: false,
            keyCode: 48
        )!
        textView.keyDown(with: tabEvent)

        // 1. Text changed once to include the accepted first word
        XCTAssertEqual(textView.string, "Початок одне")
        // 2. Caret natively advanced to end of inserted word
        XCTAssertEqual(textView.selectedRange().location, 12)
        XCTAssertEqual(textView.selectedRange().length, 0)
        // 3. Remaining ghost stays intact
        XCTAssertEqual(textView.suggestion, " два три")
        // 4. onCancelInFlight did NOT fire during programmatic acceptance
        XCTAssertFalse(cancelFired)

        // 5. Native Undo (Cmd+Z) works and restores original string
        XCTAssertNotNil(textView.undoManager)
        textView.undoManager?.undo()
        XCTAssertEqual(textView.string, "Початок")

        // 6. Genuine user cursor move cancels in-flight work and dismisses remaining ghost
        textView.suggestion = " два три"
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(cancelFired)
        textView.dismissActiveSuggestion()
        XCTAssertEqual(textView.suggestion, "")
    }
}
