import AppKit
import SwiftUI
import TinyBrainCore

enum DiscussionReturnAction: Equatable {
    case send, newline, native

    static func resolve(modifiers:EventModifiers,hasMarkedText:Bool) -> Self {
        guard !hasMarkedText, modifiers.intersection([.command,.control,.option]).isEmpty else { return .native }
        return modifiers.contains(.shift) ? .newline : .send
    }
}

private func formattedBriefText(_ text:String) -> AttributedString {
    let readable = text
        .replacingOccurrences(of:#"(?m)^#{1,6}[\t ]+(.+)$"#,with:"**$1**",options:.regularExpression)
        .replacingOccurrences(of:#"(?m)^[\t ]*[-*][\t ]+"#,with:"• ",options:.regularExpression)
    return (try? AttributedString(markdown:readable,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace))) ?? AttributedString(readable)
}

struct ProcessedDetailView: View {
    @EnvironmentObject private var model: BrainModel
    @State private var showingForgetConfirmation = false
    @State private var forgettingRecord:MemoryRecord?

    var body: some View {
        Group {
            if let record = model.selectedRecord {
                VStack(spacing: 0) {
                    recordHeader(record)
                    Divider()

                    switch model.detailTab {
                    case .overview:
                        overview(record)
                    case .discussion:
                        discussion
                    case .transcript:
                        transcript(record)
                    }
                }
            } else if !model.answer.isEmpty {
                ScrollView { searchAnswer.padding(32) }
            } else {
                ContentUnavailableView(
                    "Оберіть джерело",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("Тут з’являться суть матеріалу, рішення, пропозиції та первинний текст.")
                )
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: model.currentRecordKey + model.assistant.replyRoute) {
            model.processSelectedRecord()
        }
        .onChange(of: model.currentRecordKey) { _, _ in
            model.detailTab = .overview
        }
        .toolbar {
            if let record = model.selectedRecord {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Опрацювати", systemImage: "arrow.clockwise") {
                        model.processSelectedRecord(force: true)
                    }
                    .disabled(model.isAnalyzing)
                    .help(model.smartChoice?.channel == .ollama
                          ? "Опрацювати локально"
                          : "Переглянути джерело перед онлайн-аналізом")

                    Button("Показати оригінал", systemImage: "arrow.up.forward.app") {
                        model.openSource(record)
                    }
                    .disabled(!hasReachableSource(record))
                    .help("Показати незмінений файл-джерело")
                }
            }
        }
        .alert("Забути цей запис?", isPresented: $showingForgetConfirmation) {
            Button("Скасувати", role: .cancel) {}
            Button("Забути", role: .destructive) {
                if let record = forgettingRecord { model.forget(record) }
                forgettingRecord = nil
            }
        } message: {
            Text("Запис зникне лише з локального індексу tinyBrain. Оригінальний файл залишиться без змін.")
        }
    }

    private func recordHeader(_ record: MemoryRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(record.kind.title)
                        .font(.caption2.weight(.semibold))
                        .tracking(0.8)
                        .foregroundStyle(.tint)
                    Text(record.title)
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(1)
                }
                Spacer(minLength: 12)
                Text(record.createdAt, format: .dateTime.day().month(.wide).year().hour().minute())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker("Режим перегляду", selection: $model.detailTab) {
                ForEach(RecordDetailTab.allCases) { tab in
                    Text(tabTitle(tab, record: record)).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 30)
        .padding(.top, 24)
        .padding(.bottom, 18)
    }

    private func overview(_ record: MemoryRecord) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !model.answer.isEmpty { searchAnswer }
                if let review = model.pendingAnalysisReview { remoteAnalysisReview(review, record: record) }
                if let error = model.analysisReviewError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                }

                if let brief = model.brief {
                    briefSummary(brief)

                    if brief.isComplete { processedSections(brief) }
                    else if !brief.points.isEmpty {
                        DisclosureGroup("Пункти попереднього підсумку") { processedSections(brief).padding(.top,12) }
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    ContentUnavailableView(
                        "Готую опрацьований матеріал",
                        systemImage: "brain.head.profile",
                        description: Text("Попередній підсумок з’явиться тут без зміни оригіналу.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 220)
                }

                sourceFooter(record)
            }
            .frame(maxWidth: 780, alignment: .leading)
            .padding(30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func briefSummary(_ brief: ProcessedBrief) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label(brief.isComplete ? "AI-огляд" : "Попередній огляд", systemImage: "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                Text("Твої позначки перевірки зберігаються окремо.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(brief.title.isEmpty ? "Суть матеріалу" : brief.title)
                .font(.system(size: 22, weight: .semibold))
            Text(brief.summary.isEmpty ? "Стислий підсумок ще не сформовано." : displaySummary(brief.summary))
                .font(.system(size: 15))
                .lineSpacing(4)
                .textSelection(.enabled)

            HStack(spacing: 7) {
                Label(brief.model.isEmpty ? model.smartChoice?.title ?? "Модель не вибрано" : brief.model, systemImage: "cpu")
                Text("·")
                Text(brief.createdAt, format: .dateTime.day().month(.abbreviated).year().hour().minute())
                if brief.totalChunks > 0 {
                    Text("·")
                    Text("\(brief.processedChunks)/\(brief.totalChunks) частин")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            if model.isAnalyzing {
                HStack(spacing: 9) {
                    ProgressView().controlSize(.small)
                    Text(model.briefProgress.isEmpty ? "Опрацьовую матеріал…" : model.briefProgress)
                }
                .font(.caption)
            } else if !model.briefProgress.isEmpty {
                Text(model.briefProgress)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !brief.isComplete {
                Label("Показано доступний попередній підсумок.", systemImage: "doc.text.magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !brief.note.isEmpty {
                DisclosureGroup("Походження та перевірка") { Text(brief.note).padding(.top,5) }
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.briefError, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
    }

    private func remoteAnalysisReview(_ review: AnalysisReview, record: MemoryRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Підтвердити онлайн-аналіз", systemImage: "lock.shield")
                .font(.headline)
            Text("До \(review.choice.title) буде передано первинний текст «\(review.title)» (\(review.sourceBytes.formatted()) байтів; максимум \(review.estimatedRequests) звернень до моделі). Відкрий повний текст перед підтвердженням; AI-пункти залишаться непідтвердженими, доки ти їх не перевіриш.")
                .font(.callout)
            Text(String(record.evidenceText.prefix(420)))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(5)
                .textSelection(.enabled)
            HStack {
                Button("Повний текст") { model.detailTab = .transcript }
                Button("Не надсилати") { model.cancelRemoteAnalysisReview() }
                Button("Надіслати до \(review.choice.title)") { _ = model.confirmRemoteAnalysis() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }
    private func processedSections(_ brief:ProcessedBrief) -> some View {
        VStack(alignment:.leading,spacing:24) {
            pointSection("Погоджено · перевірено тобою",symbol:"checkmark.seal",color:.green,points:points(in:brief,category:.decision,status:.agreed).filter { $0.review == .confirmed })
            pointSection("Ознаки погодження · перевірити",symbol:"checkmark.seal",color:.secondary,points:points(in:brief,category:.decision,status:.agreed).filter { $0.review == .pending })
            pointSection("Відхилено в розмові",symbol:"xmark.seal",color:.red,points:points(in:brief,category:.decision,status:.rejected))
            pointSection("Відкладено",symbol:"clock",color:.orange,points:points(in:brief,category:.decision,status:.deferred))
            pointSection("Статус рішення не встановлено",symbol:"questionmark.diamond",color:.secondary,points:points(in:brief,category:.decision,status:.unclear))
            pointSection("Пропозиції — не погоджено",symbol:"lightbulb",color:.purple,points:brief.points.filter { $0.review != .dismissed && ($0.category == .proposal || ($0.category == .decision && $0.status == .proposed)) })
            pointSection("Наступні дії",symbol:"checklist",color:.blue,points:points(in:brief,category:.action))
            pointSection("Відкриті питання",symbol:"questionmark.bubble",color:.teal,points:points(in:brief,category:.question))
            if brief.points.contains(where:{ $0.review == .dismissed }) {
                DisclosureGroup("Позначено як неточне") {
                    pointSection("Відхилені інтерпретації",symbol:"person.crop.circle.badge.xmark",color:.secondary,points:brief.points.filter { $0.review == .dismissed }).padding(.top,12)
                }.font(.callout).foregroundStyle(.secondary)
            }
            if brief.points.isEmpty { Text("Окремих рішень, пропозицій, дій або питань не виділено.").font(.callout).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder
    private func pointSection(_ title: String, symbol: String, color: Color, points: [BriefPoint]) -> some View {
        if !points.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Label(title, systemImage: symbol)
                    .font(.headline)
                    .foregroundStyle(color)
                    .padding(.bottom, 9)

                Divider()
                ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                    BriefPointRow(point: point, isAnalyzing: model.isAnalyzing) {
                        model.reviewBriefPoint(point.id, as: $0)
                    } showEvidence: {
                        model.showEvidence(point)
                    } discuss: {
                        model.discussBriefPoint(point)
                    }
                    .padding(.vertical, 14)

                    if index < points.count - 1 { Divider() }
                }
            }
        }
    }

    private var discussion: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 5) {
                            Label("Локальна чернетка", systemImage: "bubble.left.and.bubble.right")
                                .font(.headline)
                                .foregroundStyle(.indigo)
                            Text("Обговорення не змінює первинний текст. Спостереження з джерела й нові ідеї мають залишатися розділеними; жодна пропозиція тут не є автоматично погодженою.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        starterPrompts

                        if model.discussionMessages.isEmpty {
                            Text("Повідомлень ще немає. Оберіть підказку або сформулюйте власне запитання.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 20)
                        } else {
                            ForEach(model.discussionMessages) { message in
                                DiscussionMessageRow(
                                    message: message,
                                    proposalSaved: isSavedProposal(message)
                                ) {
                                    model.saveDiscussionProposal(message)
                                }
                            }
                        }

                        if model.isDiscussing {
                            HStack(spacing: 9) {
                                ProgressView().controlSize(.small)
                                Text("\(model.smartChoice?.title ?? "Модель") формує відповідь…")
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }

                        if let error = model.discussionError, !error.isEmpty {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                        }

                        Color.clear.frame(height: 1).id("discussion-end")
                    }
                    .frame(maxWidth: 760, alignment: .leading)
                    .padding(30)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.discussionMessages.count) { _, _ in
                    withAnimation { proxy.scrollTo("discussion-end", anchor: .bottom) }
                }
                .onAppear {
                    if !model.discussionMessages.isEmpty {
                        proxy.scrollTo("discussion-end", anchor: .bottom)
                    }
                }
            }

            Divider()
            discussionComposer
        }
    }

    private var starterPrompts: some View {
        HStack(spacing: 8) {
            starterButton("Що погодили?", prompt: "Що в цьому матеріалі справді погодили? Відокрем це від пропозицій, відкладених і відхилених варіантів.")
            starterButton("Розвинь пропозиції", prompt: "Розвинь непогоджені пропозиції: дай короткі варіанти, компроміси та ризики. Не подавай їх як рішення.")
            starterButton("Склади наступні кроки", prompt: "Склади практичні наступні кроки лише з доступних фактів. Невідомих власників і дати познач як не визначені.")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func starterButton(_ title: String, prompt: String) -> some View {
        Button(title) { model.discussionInput = prompt }
    }

    private var discussionComposer: some View {
        let unavailable = model.smartChoice == nil
        let busy = model.isAnalyzing || model.isDiscussing
        let empty = model.discussionInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 7) {
            if let error = model.draftStore.persistenceError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if unavailable {
                Text("Розумна модель недоступна. Оновіть канали або змініть вибір у Помічнику.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let choice = model.smartChoice, choice.channel != .ollama {
                Toggle("Передати запит і короткі уривки матеріалу до \(choice.title)", isOn: Binding(
                    get: { model.assistant.externalKnowledgeAllowed },
                    set: { model.assistant.externalKnowledgeAllowed = $0 }
                ))
                .font(.caption)
                Text("Лише ця сесія. Повний транскрипт не входить до обговорення.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 10) {
                TextField("Запитайте про матеріал або розвиньте пропозицію", text: $model.discussionInput, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...5)
                    .onKeyPress(keys:[.return,KeyEquivalent("\u{3}")],phases:[.down,.repeat]) { press in
                        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return .ignored }
                        switch DiscussionReturnAction.resolve(modifiers:press.modifiers,hasMarkedText:editor.hasMarkedText()) {
                        case .native: return .ignored
                        case .newline:
                            editor.insertNewlineIgnoringFieldEditor(nil)
                            return .handled
                        case .send:
                            if press.phase == .down { model.sendDiscussion() }
                            return .handled
                        }
                    }
                    .help("Enter — надіслати; Shift+Enter — новий рядок")
                    .disabled(unavailable || busy)
                Button(model.smartChoice?.channel == .ollama ? "Надіслати" : "Надіслати онлайн", systemImage: "arrow.up.circle.fill") {
                    model.sendDiscussion()
                }
                .buttonStyle(.borderedProminent)
                .disabled(unavailable || busy || empty)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(.bar)
    }

    private func transcript(_ record: MemoryRecord) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !model.highlightedQuote.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label("Вибрана точна цитата", systemImage: "text.quote")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.indigo)
                                Spacer()
                                Button("Закрити", systemImage: "xmark") {
                                    model.highlightedQuote = ""
                                }
                                .buttonStyle(.plain)
                                .labelStyle(.iconOnly)
                            }
                            Text(model.highlightedQuote)
                                .font(.system(size: 14, design: .monospaced))
                                .lineSpacing(4)
                                .textSelection(.enabled)
                        }
                        .padding(14)
                        .background(Color.yellow.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .id("selected-quote")
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text(!BriefEngine.hasPrimaryDialogue(record) ? "Підсумок tinyVoice · первинний діалог відсутній" : record.kind == .meeting ? "Первинний діалог" : "Первинний текст")
                            .font(.headline)
                        Text(record.evidenceText)
                            .font(.system(size: 15))
                            .lineSpacing(5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if let derived = derivedText(record), !derived.isEmpty {
                        Divider()
                        DisclosureGroup("Похідний підсумок (не первинний текст)") {
                            Text(derived)
                                .font(.system(size: 14))
                                .lineSpacing(4)
                                .textSelection(.enabled)
                                .padding(.top, 10)
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }

                    sourceFooter(record)
                }
                .frame(maxWidth: 780, alignment: .leading)
                .padding(30)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { scrollToQuote(proxy) }
            .onChange(of: model.highlightedQuote) { _, _ in scrollToQuote(proxy) }
        }
    }

    private var searchAnswer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(model.pendingMemoryRequest == nil ? "Результат пошуку в пам’яті" : "Перегляд перед відправленням", systemImage: "text.quote")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.indigo)
                Spacer()
                Button("Закрити", systemImage: "xmark") { model.dismissAnswer() }
                    .buttonStyle(.plain)
                    .labelStyle(.iconOnly)
            }
            if let review = model.pendingMemoryRequest {
                Text("Модель: \(review.choice.title) · \(review.choice.channel.rawValue.capitalized)")
                    .font(.headline)
                Text("Питання: \(review.question)").font(.callout).textSelection(.enabled)
                Text("Нічого не передається, доки ви не оберете уривки й не натиснете кнопку нижче. У провайдера підуть лише показані заголовки, уривки та питання, не повні записи.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Перевірка виявляє відомі маркери секретів, але не всі приватні відомості. Перегляньте обрані уривки самі.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(Array(review.hits.enumerated()), id: \.element.id) { index, hit in
                    Toggle(isOn: Binding(
                        get: { review.selectedIDs.contains(hit.id) },
                        set: { model.setMemorySourceSelected(hit.id, selected: $0) }
                    )) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(review.preview.sources[index].title).font(.callout.bold())
                            Text(review.preview.sources[index].excerpt)
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
                Text("Обрано \(review.selectedIDs.count) із \(review.hits.count) · \(review.selectedByteCount) байтів запиту")
                    .font(.caption).foregroundStyle(.secondary)
                if let error = model.memoryReviewError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                Button("Передати вибрані уривки до \(review.choice.title)") {
                    model.confirmMemoryRequest()
                }
                .buttonStyle(.borderedProminent)
                .disabled(review.selectedIDs.isEmpty)
            } else {
                if let draft = model.memoryAnswerDraft {
                    Text("Чернетка відповіді · \(model.memoryAnswerModelTitle ?? model.selectedMemoryRoute)")
                        .font(.caption.bold()).foregroundStyle(.secondary)
                    Text(draft).font(.callout).textSelection(.enabled)
                    Text("Підтверджені дослівні цитати").font(.caption.bold())
                }
                Text(model.answer)
                    .font(.callout)
                    .lineSpacing(3)
                    .textSelection(.enabled)
            }
            if model.pendingMemoryRequest == nil, !model.answerSources.isEmpty {
                HStack(spacing: 8) {
                    ForEach(model.answerSources.prefix(3)) { hit in
                        Button(hit.record.title) { model.selectedID = hit.id }
                            .buttonStyle(.link)
                            .lineLimit(1)
                    }
                }
                .font(.caption)
            }
        }
        .padding(.bottom, 18)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func sourceFooter(_ record: MemoryRecord) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Divider()
            Text("ОРИГІНАЛ")
                .font(.caption2.weight(.semibold))
                .tracking(0.7)
                .foregroundStyle(.secondary)
            Text(record.sourcePath.isEmpty ? "Шлях до оригіналу не вказано" : record.sourcePath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack(spacing: 12) {
                Button("Показати оригінал", systemImage: "arrow.up.forward.app") {
                    model.openSource(record)
                }
                .disabled(!hasReachableSource(record))
                Button("Забути в tinyBrain", systemImage: "eye.slash", role: .destructive) {
                    forgettingRecord = record
                    showingForgetConfirmation = true
                }
            }
            Text("«Забути» видаляє лише локальний індекс; джерело не змінюється.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 4)
    }

    private func points(in brief: ProcessedBrief, category: BriefCategory, status: BriefDecision? = nil) -> [BriefPoint] {
        brief.points.filter { $0.review != .dismissed && $0.category == category && (status == nil || $0.status == status) }
    }

    private func tabTitle(_ tab: RecordDetailTab, record: MemoryRecord) -> String {
        switch tab {
        case .overview: return "Огляд"
        case .discussion: return "Обговорити"
        case .transcript: return !BriefEngine.hasPrimaryDialogue(record) ? "Підсумок-джерело" : record.kind == .meeting ? "Діалог" : "Повний текст"
        }
    }
    private func displaySummary(_ text:String) -> String {
        text.hasPrefix("Чернетка ШІ:") ? String(text.dropFirst("Чернетка ШІ:".count)).trimmingCharacters(in:.whitespacesAndNewlines) : text
    }

    private func hasReachableSource(_ record: MemoryRecord) -> Bool {
        !record.sourcePath.isEmpty && !record.sourcePath.hasPrefix("tinybrain://")
    }

    private func derivedText(_ record: MemoryRecord) -> String? {
        guard record.body != record.evidenceText, record.body.hasPrefix(record.evidenceText) else { return nil }
        return String(record.body.dropFirst(record.evidenceText.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isSavedProposal(_ message: DiscussionMessage) -> Bool {
        guard message.role == "assistant" else { return false }
        let id = MemoryRecord.digest("discussion:" + message.id)
        return model.brief?.points.contains(where: { $0.id == id }) == true
    }

    private func scrollToQuote(_ proxy: ScrollViewProxy) {
        guard !model.highlightedQuote.isEmpty else { return }
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo("selected-quote", anchor: .top) }
        }
    }
}

private struct BriefPointRow: View {
    let point: BriefPoint
    let isAnalyzing: Bool
    let review: (BriefReview) -> Void
    let showEvidence: () -> Void
    let discuss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if point.origin == "discussion" {
                Label("Нова ідея з обговорення", systemImage: "sparkle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.purple)
            }

            Text(formattedBriefText(point.text))
                .font(.system(size: 15, weight: .medium))
                .lineSpacing(3)
                .textSelection(.enabled)

            HStack(spacing: 7) {
                if point.review != .dismissed { StatusChip(status: point.status,review:point.review) }
                ReviewChip(review: point.review)
            }

            if point.category == .action {
                HStack(spacing: 20) {
                    actionMetadata("Відповідальний", value: point.owner)
                    actionMetadata("Термін", value: point.due)
                }
            }

            if point.origin != "discussion" {
                if point.quote.isEmpty {
                    Text("Підтверджену точну цитату не знайдено.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    DisclosureGroup("Точна цитата з джерела") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(point.quote)
                                .font(.system(size: 13, design: .monospaced))
                                .lineSpacing(3)
                                .textSelection(.enabled)
                            HStack {
                                if let timecode = nonempty(point.timecode) {
                                    Label(timecode, systemImage: "clock")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Показати в діалозі", systemImage: "text.quote", action: showEvidence)
                                    .controlSize(.small)
                            }
                        }
                        .padding(.top, 8)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                Group {
                    switch point.review {
                    case .pending:
                        Button("Вірно", systemImage: "checkmark") { review(.confirmed) }
                        Button("Неточно", systemImage: "xmark") { review(.dismissed) }
                    case .confirmed, .dismissed:
                        Button("Скасувати перевірку", systemImage: "arrow.uturn.backward") { review(.pending) }
                    }
                }
                .disabled(isAnalyzing)

                if point.category == .proposal || point.status == .proposed {
                    Button("Розвинути", systemImage: "bubble.left.and.text.bubble.right", action: discuss)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .opacity(point.review == .dismissed ? 0.68 : 1)
    }

    private func actionMetadata(_ label: String, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
            Text(nonempty(value) ?? "Не визначено")
                .font(.caption)
                .foregroundStyle(nonempty(value) == nil ? .tertiary : .secondary)
        }
    }

    private func nonempty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

private struct StatusChip: View {
    let status: BriefDecision
    let review: BriefReview

    var body: some View {
        Text(status == .agreed && review == .pending ? "Можлива домовленість" : status.title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.1), in: Capsule())
    }

    private var color: Color {
        switch status {
        case .agreed: return review == .confirmed ? .green : .secondary
        case .proposed: return .purple
        case .rejected: return .red
        case .deferred: return .orange
        case .unclear: return .secondary
        }
    }
}

private struct ReviewChip: View {
    let review: BriefReview

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.1), in: Capsule())
    }

    private var title: String {
        switch review {
        case .pending: return "Перевірити"
        case .confirmed: return "Підтверджено вручну"
        case .dismissed: return "Позначено неточним"
        }
    }

    private var symbol: String {
        switch review {
        case .pending: return "person.crop.circle.badge.questionmark"
        case .confirmed: return "person.crop.circle.badge.checkmark"
        case .dismissed: return "person.crop.circle.badge.xmark"
        }
    }

    private var color: Color {
        switch review {
        case .pending: return .secondary
        case .confirmed: return .blue
        case .dismissed: return .red
        }
    }
}

private struct DiscussionMessageRow: View {
    let message: DiscussionMessage
    let proposalSaved: Bool
    let saveProposal: () -> Void

    var body: some View {
        HStack {
            if message.role == "user" { Spacer(minLength: 70) }
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(message.role == "user" ? "Ви" : "Помічник · чернетка")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(message.role == "user" ? .blue : .purple)
                    Spacer()
                    Text(message.createdAt, format: .dateTime.hour().minute())
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Text(formattedBriefText(message.text))
                    .font(.callout)
                    .lineSpacing(3)
                    .textSelection(.enabled)

                if message.role == "assistant" {
                    if proposalSaved {
                        Label("Збережено як нову пропозицію", systemImage: "checkmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Зберегти як пропозицію", systemImage: "lightbulb", action: saveProposal)
                            .buttonStyle(.borderless)
                            .font(.caption)
                    }
                }
            }
            .padding(12)
            .background(message.role == "user" ? Color.blue.opacity(0.1) : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            if message.role != "user" { Spacer(minLength: 40) }
        }
    }
}
