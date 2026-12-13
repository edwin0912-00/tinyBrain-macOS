import AppKit
import ApplicationServices
import CoreGraphics
import SwiftUI
import TinyBrainCore

struct BrainView: View {
    @EnvironmentObject var model: BrainModel
    @EnvironmentObject private var panel:MenuPanelController
    @State private var dictionaryQuery = ""
    @State private var selectedDictionaryID: String?
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationSplitView {
            BrainSidebar()
                .navigationSplitViewColumnWidth(min: 225, ideal: 235, max: 270)
        } content: {
            middleColumn
                .navigationSplitViewColumnWidth(min: 270, ideal: 300, max: 380)
        } detail: {
            detailColumn
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 1_000, idealWidth: 1_200, minHeight: 650, idealHeight: 820)
        .background(BrainStyle.canvas)
        .tint(BrainStyle.accent)
        .toolbar { toolbar }
        .onChange(of: model.query) { _, _ in
            model.dismissAnswer()
            model.refreshSearch()
        }
        .onChange(of: model.selectedSection) { _, _ in
            model.answer = ""
            model.answerSources = []
            model.refreshSearch()
        }
        .onChange(of: model.dictionaryEntries) { _, entries in
            if !entries.contains(where: { $0.id == selectedDictionaryID }) {
                selectedDictionaryID = entries.first?.id
            }
        }
        .sheet(item: $model.dictionaryDraft) { draft in
            DictionaryEditor(draft: draft) { entry, original in
                model.saveEntry(entry, original: original)
            }
        }
        .alert(
            "Не вдалося виконати дію",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button("Гаразд") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    @ViewBuilder private var middleColumn: some View {
        switch model.selectedSection {
        case .library, .meetings, .dictations:
            MemoryList()
        case .knowledge:
            ExternalKnowledgeList()
        case .dictionary:
            DictionaryList(
                query: $dictionaryQuery,
                selectedID: $selectedDictionaryID,
                onNew: { model.dictionaryDraft = DictionaryDraft(draftStore: model.draftStore) }
            )
        case .writing:
            WritingOverview()
        case .assistant:
            VStack(alignment:.leading,spacing:16) {
                Text("Ваші маршрути").font(.title2.bold())
                Text("Швидке письмо · Fn\n\(routeName(model.assistant.shortRoute))")
                Text("Розумний мозок · Fn×2\n\(routeName(model.assistant.replyRoute))")
                    .foregroundStyle(.secondary)
                Divider()
                Text(model.automaticOnlinePreviewEnabled
                     ? "Фонові онлайн-підказки увімкнені: текст дозволеного поля надсилається швидкій моделі. Уривки знань потребують окремого дозволу."
                     : "Фонові підказки локальні. Онлайн-покращення вимкнене; передавання уривків знань потребує окремого дозволу.")
                    .font(.callout).foregroundStyle(.secondary)
                Text("Tab — слово · Shift-Tab — усе · Esc — скасувати")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }.padding(20)
        case .connections:
            ConnectionsOverview()
        }
    }

    private func routeName(_ id:String) -> String {
        model.channelInventory.choices.first(where: { $0.id == id })?.title ??
            (id.isEmpty ? "не вибрано" : "недоступна")
    }

    @ViewBuilder private var detailColumn: some View {
        switch model.selectedSection {
        case .library, .meetings, .dictations:
            ProcessedDetailView()
        case .knowledge:
            ExternalKnowledgeDetail()
        case .dictionary:
            DictionaryDetail(
                selectedID: $selectedDictionaryID,
                onEdit: { model.dictionaryDraft = DictionaryDraft(entry: $0, originalTerm: $0.term, draftStore: model.draftStore) },
                onNew: { model.dictionaryDraft = DictionaryDraft(draftStore: model.draftStore) }
            )
        case .writing:
            WritingLab()
        case .assistant:
            AssistantLab(session:model.assistant,controller:model.autocomplete)
        case .connections:
            ConnectionsDetail()
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if model.selectedSection == .library || model.selectedSection == .meetings || model.selectedSection == .dictations {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Пошук або запитання до збережених джерел", text: $model.query)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onSubmit { model.ask() }
                    if model.isAsking {
                        ProgressView().controlSize(.small)
                    } else if !model.query.isEmpty {
                        Button("Очистити", systemImage: "xmark.circle.fill") {
                            model.query = ""
                            model.dismissAnswer()
                        }
                        .buttonStyle(.plain)
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.tertiary)
                    }
                    Button("Знайти точні цитати", systemImage: "arrow.up.circle.fill") {
                        model.ask()
                    }
                    .buttonStyle(.plain)
                    .labelStyle(.iconOnly)
                    .disabled(model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isAsking)
                }
                .padding(.horizontal, 10)
                .frame(width: 410, height: 30)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            ToolbarItem(placement: .primaryAction) {
                Button("Фокус на пошуку", systemImage: "magnifyingglass") {
                    searchFocused = true
                }
                .labelStyle(.iconOnly)
                .keyboardShortcut("f", modifiers: .command)
                .help("Пошук (⌘F)")
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button("Панель керування",systemImage:"slider.horizontal.3") { panel.toggle() }
                .help("Панель керування (⌘⇧P)")
            Button("Імпортувати", systemImage: "square.and.arrow.down") {
                model.importFiles()
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(model.isImporting)
            .help("Імпортувати файли або папку (⌘I)")

            Button("Синхронізувати", systemImage: "arrow.triangle.2.circlepath") {
                model.syncTinyVoice()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.isImporting || !model.tinyVoiceAvailable)
            .help("Синхронізувати tinyVoice (⌘R)")
        }
    }
}

private struct BrainSidebar: View {
    @EnvironmentObject private var model: BrainModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 11) {
                BrainMark()
                VStack(alignment: .leading, spacing: 1) {
                    Text("tinyBrain")
                        .font(.system(size: 17, weight: .semibold))
                    Text("Локальний нотатник знань")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 12)

            List(BrainSection.allCases, selection: $model.selectedSection) { section in
                HStack(spacing: 9) {
                    Image(systemName: section.symbol)
                        .frame(width: 18)
                    Text(section.title)
                    Spacer(minLength: 4)
                    if let count = count(for: section) {
                        Text(count, format: .number)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .tag(section)
            }
            .listStyle(.sidebar)

            Divider()
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(model.tinyVoiceAvailable ? BrainStyle.mint : Color.secondary.opacity(0.35))
                        .frame(width: 7, height: 7)
                    Text(model.tinyVoiceAvailable ? "tinyVoice підключено" : "tinyVoice не знайдено")
                        .font(.caption.weight(.medium))
                }
                Text(model.status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
        .background(BrainStyle.sidebar)
    }

    private func count(for section: BrainSection) -> Int? {
        switch section {
        case .library: return model.totalCount
        case .meetings: return model.counts[.meeting, default: 0]
        case .dictations: return model.counts[.dictation, default: 0]
        case .knowledge: return model.externalKnowledge?.entries.count
        case .dictionary: return model.dictionaryEntries.count
        case .writing, .assistant, .connections: return nil
        }
    }
}

private struct BrainMark: View {
    var body: some View {
        ZStack {
            Image(systemName: "book.closed")
                .font(.system(size: 27, weight: .regular))
            Image(systemName: "brain.head.profile")
                .font(.system(size: 9, weight: .semibold))
                .offset(y: -1)
        }
        .foregroundStyle(BrainStyle.accent)
        .frame(width: 34, height: 34)
        .accessibilityLabel("tinyBrain")
    }
}

private struct MemoryList: View {
    @EnvironmentObject private var model: BrainModel

    var body: some View {
        VStack(spacing: 0) {
            ColumnHeader(
                title: model.selectedSection.title,
                subtitle: resultLabel
            )

            if model.hits.isEmpty {
                EmptyMemoryView()
            } else {
                List(model.hits, selection: $model.selectedID) { hit in
                    MemoryRow(hit: hit)
                        .tag(hit.id)
                }
                .listStyle(.inset)
            }
        }
        .background(BrainStyle.canvas)
    }

    private var resultLabel: String {
        model.query.isEmpty ? "\(model.hits.count) збережених джерел" : "\(model.hits.count) збігів"
    }
}

private struct MemoryRow: View {
    let hit: SearchHit

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(hit.record.title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)

            Text(hit.excerpt.replacingOccurrences(of: "\n", with: " "))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(3)

            HStack(spacing: 6) {
                Label(hit.record.kind.title, systemImage: hit.record.kind.symbol)
                Text("·")
                Text(hit.record.createdAt, format: .dateTime.day().month(.abbreviated).year())
                Text("·")
                Text(sourceName(hit.record.sourcePath))
                    .lineLimit(1)
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

private struct EmptyMemoryView: View {
    @EnvironmentObject private var model: BrainModel

    var body: some View {
        ContentUnavailableView {
            Label(
                model.query.isEmpty ? "Пам’ять поки порожня" : "Збігів немає",
                systemImage: model.query.isEmpty ? "books.vertical" : "text.magnifyingglass"
            )
        } description: {
            Text(model.query.isEmpty
                 ? "Імпортуйте транскрипти або синхронізуйте з tinyVoice. Оригінальні файли залишаться на місці."
                 : "Спробуйте назву проєкту, ім’я людини або слово зі зустрічі.")
        } actions: {
            Button("Імпортувати…") { model.importFiles() }
                .disabled(model.isImporting)
            Button("Синхронізувати tinyVoice") { model.syncTinyVoice() }
                .disabled(model.isImporting || !model.tinyVoiceAvailable)
        }
        .padding(24)
    }
}

private struct MemoryDetail: View {
    @EnvironmentObject private var model: BrainModel
    @State private var showingForgetConfirmation = false

    var body: some View {
        Group {
            if let record = model.selectedRecord {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if !model.answer.isEmpty {
                            AnswerPanel()
                                .padding(.bottom, 22)
                        }

                        Text(record.kind.title)
                            .font(.caption.weight(.semibold))
                            .tracking(0.7)
                            .foregroundStyle(BrainStyle.accent)
                        Text(record.title)
                            .font(.system(size: 28, weight: .bold, design: .default))
                            .foregroundStyle(.primary)
                            .padding(.top, 5)

                        HStack(spacing: 7) {
                            Text(record.createdAt, format: .dateTime.day().month(.wide).year().hour().minute())
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 7)

                        Divider().padding(.vertical, 18)

                        Text(record.body)
                            .font(.system(size: 15))
                            .lineSpacing(5)
                            .textSelection(.enabled)
                            .frame(maxWidth: 760, alignment: .leading)

                        Divider().padding(.vertical, 20)

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Оригінал")
                                .font(.caption2.weight(.semibold))
                                .tracking(0.6)
                                .foregroundStyle(.secondary)
                            Text(record.sourcePath.isEmpty ? "Шлях до оригіналу не вказано" : record.sourcePath)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            DisclosureGroup("Ідентифікатор джерела") {
                                Text(record.sourceID).font(.caption.monospaced()).textSelection(.enabled)
                            }.font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("Показати оригінал", systemImage: "arrow.up.forward.app") {
                                    model.openSource(record)
                                }
                                .disabled(record.sourcePath.isEmpty || record.sourcePath.hasPrefix("tinybrain://"))

                                Button("Забути в tinyBrain", systemImage: "eye.slash", role: .destructive) {
                                    showingForgetConfirmation = true
                                }
                            }
                            Text("«Забути» видаляє лише локальний індекс tinyBrain. Оригінальний файл залишається без змін.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(32)
                }
                .background(BrainStyle.document)
                .alert("Забути цей запис?", isPresented: $showingForgetConfirmation) {
                    Button("Скасувати", role: .cancel) {}
                    Button("Забути", role: .destructive) { model.forget(record) }
                } message: {
                    Text("Запис зникне з локального індексу tinyBrain. Оригінал за адресою «\(record.sourcePath)» не буде видалено.")
                }
            } else if !model.answer.isEmpty {
                ScrollView { AnswerPanel().padding(32) }.background(BrainStyle.document)
            } else {
                ContentUnavailableView(
                    "Оберіть джерело",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("Тут буде повний текст, шлях до оригіналу та підтверджені цитати.")
                )
            }
        }
    }
}

private struct AnswerPanel: View {
    @EnvironmentObject private var model: BrainModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(model.answerSources.isEmpty ? "Немає підтвердженого джерела" : "Цитати з пам’яті", systemImage: "text.quote")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BrainStyle.accent)
                Spacer()
                Button("Закрити", systemImage: "xmark") {
                    model.dismissAnswer()
                }
                .buttonStyle(.plain)
                .labelStyle(.iconOnly)
            }

            Text(model.answer)
                .font(.system(size: 14, weight: .medium))
                .lineSpacing(4)
                .textSelection(.enabled)

            if !model.answerSources.isEmpty {
                HStack(spacing: 7) {
                    Text("Джерела")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(Array(model.answerSources.enumerated()), id: \.element.id) { index, hit in
                        Button("[\(index + 1)] \(hit.record.title)") {
                            model.selectedID = hit.id
                        }
                        .buttonStyle(.borderless)
                        .lineLimit(1)
                    }
                }
            }
        }
        .padding(16)
        .background(BrainStyle.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(BrainStyle.accent.opacity(0.18))
        }
    }
}

private struct DictionaryList: View {
    @EnvironmentObject private var model: BrainModel
    @Binding var query: String
    @Binding var selectedID: String?
    let onNew: () -> Void

    private var entries: [DictionaryEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return model.dictionaryEntries }
        return model.dictionaryEntries.filter {
            $0.term.localizedCaseInsensitiveContains(needle)
                || $0.aliases.contains(where: { $0.localizedCaseInsensitiveContains(needle) })
                || $0.meaning.localizedCaseInsensitiveContains(needle)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ColumnHeader(title: "Спільний словник", subtitle: "\(entries.count) записів") {
                Button("Новий запис", systemImage: "plus", action: onNew)
                    .labelStyle(.iconOnly)
                    .help("Новий запис")
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Слово, псевдонім або значення", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button("Очистити", systemImage: "xmark.circle.fill") { query = "" }
                        .buttonStyle(.plain)
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            if entries.isEmpty {
                ContentUnavailableView {
                    Label(query.isEmpty ? "Словник порожній" : "Нічого не знайдено", systemImage: "character.book.closed")
                } description: {
                    Text(query.isEmpty ? "Додайте терміни, імена та варіанти написання." : "Спробуйте інший запит.")
                } actions: {
                    Button("Додати запис", action: onNew)
                }
            } else {
                List(entries, selection: $selectedID) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.term).font(.system(size: 14, weight: .semibold))
                        if !entry.aliases.isEmpty {
                            Text(entry.aliases.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        if !entry.meaning.isEmpty {
                            Text(entry.meaning)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 5)
                    .tag(entry.id)
                }
                .listStyle(.inset)
            }
        }
        .background(BrainStyle.canvas)
    }
}

private struct DictionaryDetail: View {
    @EnvironmentObject private var model: BrainModel
    @Binding var selectedID: String?
    let onEdit: (DictionaryEntry) -> Void
    let onNew: () -> Void
    @State private var entryToDelete: DictionaryEntry?

    private var entry: DictionaryEntry? {
        model.dictionaryEntries.first { $0.id == selectedID }
    }

    var body: some View {
        Group {
            if let entry {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text("Термін")
                            .font(.caption.weight(.semibold))
                            .tracking(0.7)
                            .foregroundStyle(BrainStyle.accent)
                        Text(entry.term)
                            .font(.system(size: 30, weight: .bold))

                        DetailField(title: "Варіанти написання", value: entry.aliases.isEmpty ? "Не вказані" : entry.aliases.joined(separator: ", "))
                        DetailField(title: "Значення", value: entry.meaning.isEmpty ? "Не вказано" : entry.meaning)
                        DetailField(title: "Джерело", value: entry.source)

                        HStack {
                            Button("Редагувати", systemImage: "pencil") { onEdit(entry) }
                                .buttonStyle(.borderedProminent)
                            Button("Видалити", systemImage: "trash", role: .destructive) {
                                entryToDelete = entry
                            }
                        }

                        Divider().padding(.vertical, 4)

                        VStack(alignment: .leading, spacing: 9) {
                            Text("Словник tinyVoice")
                                .font(.headline)
                            Text("Перед передаванням повністю закрийте tinyVoice. Програма читає кешований глосарій лише після наступного запуску.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Button("Передати tinyVoice", systemImage: "arrow.up.doc") {
                                model.publishDictionary()
                            }
                        }
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(32)
                }
                .background(BrainStyle.document)
            } else {
                ContentUnavailableView {
                    Label("Оберіть запис", systemImage: "character.book.closed")
                } description: {
                    Text("Тут можна переглянути, відредагувати або передати словник tinyVoice.")
                } actions: {
                    Button("Новий запис", action: onNew)
                }
            }
        }
        .alert(item: $entryToDelete) { entry in
            Alert(
                title: Text("Видалити «\(entry.term)»?"),
                message: Text("Запис буде видалено з локального словника tinyBrain."),
                primaryButton: .destructive(Text("Видалити")) {
                    model.deleteEntry(entry)
                    selectedID = nil
                },
                secondaryButton: .cancel(Text("Скасувати"))
            )
        }
    }
}

private struct DictionaryEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var draft: DictionaryDraft
    let onSave: (DictionaryEntry, String?) -> Bool
    @State private var saveFailed = false
    @FocusState private var termFocused: Bool

    init(draft: DictionaryDraft, onSave: @escaping (DictionaryEntry, String?) -> Bool) {
        self.draft = draft
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(draft.originalTerm == nil ? "Новий запис" : "Редагувати запис")
                .font(.title2.bold())

            Form {
                TextField("Термін", text: $draft.term)
                    .focused($termFocused)
                TextField("Псевдоніми через кому", text: $draft.aliases)
                TextField("Значення", text: $draft.meaning, axis: .vertical)
                    .lineLimit(3...7)
            }
            .formStyle(.grouped)
            if saveFailed {
                Label("Не вдалося зберегти. Чернетка залишилась; повторіть спробу.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let error = draft.draftStore?.persistenceError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("Скасувати") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Зберегти") {
                    saveFailed = !draft.save(using: onSave)
                    if !saveFailed { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(draft.term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 500, height: 420)
        .onAppear { termFocused = true }
    }
}

private struct WritingOverview: View {
    @EnvironmentObject private var model: BrainModel

    var body: some View {
        VStack(spacing: 0) {
            ColumnHeader(title: "Письмо", subtitle: "Локальна чернетка")
            VStack(alignment: .leading, spacing: 16) {
                Label("Пишіть своїм голосом", systemImage: "text.cursor")
                    .font(.headline)
                Text("tinyBrain доповнює фразу або готує окрему виправлену версію. Ваш текст не змінюється без явного прийняття.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Divider()
                LabeledContent("Символів") {
                    Text(model.writingText.count, format: .number)
                        .monospacedDigit()
                }
                LabeledContent("Швидке письмо") {
                    Text(model.fastChoice?.title ?? "не підключене")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("Відкрити tinyVoice", systemImage: "waveform") {
                    model.openTinyVoice()
                }
                .disabled(!model.tinyVoiceAvailable)
            }
            .padding(18)
        }
        .background(BrainStyle.canvas)
    }
}

private struct WritingLab: View {
    @EnvironmentObject private var model: BrainModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Майстерня письма")
                        .font(.system(size: 28, weight: .bold))
                    Text("Чернетка зберігається на Mac. Ручні запити використовують вибрану модель; до пам’яті текст потрапляє лише після збереження нижче.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if let loadErr = model.draftStore.loadError {
                    Label(loadErr, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(8)
                        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                }

                if let persistErr = model.draftStore.persistenceError {
                    Label(persistErr, systemImage: "xmark.octagon")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(8)
                        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                }

                WritingInlineEditor(
                    text: $model.writingText,
                    suggestion: $model.writingSuggestion,
                    placeholder: "Почніть писати або натисніть «Продовжити думку»…",
                    onAcceptWord: { model.acceptWritingWord() },
                    onAcceptAll: { model.acceptWriting() },
                    onDismissSuggestion: { model.dismissWritingSuggestion() },
                    onTextChange: { _ in model.writingDidChange(scheduleAutomatic: true) },
                    onSelectionChange: { _ in model.writingDidChange() },
                    onFnAction: { action in model.handleWritingFnAction(action) },
                    onCancelInFlight: { model.dismissWritingSuggestion() }
                )
                .frame(minHeight: 230)
                .background(BrainStyle.editor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.primary.opacity(0.08))
                }

                DisclosureGroup("Підказки під час письма") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Показувати продовження автоматично", isOn: $model.automaticWritingSuggestionsEnabled)
                        HStack {
                            Text("Пауза перед підказкою")
                            Slider(value: $model.automaticWritingDelay, in: 0.2...1.0, step: 0.05)
                                .frame(maxWidth: 180)
                            Text("\(Int(model.automaticWritingDelay * 1000)) мс")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .disabled(!model.automaticWritingSuggestionsEnabled)
                        Picker("Тримати локальну модель готовою", selection: $model.localKeepAliveMinutes) {
                            Text("2 хв · менше RAM").tag(2)
                            Text("10 хв · швидше повторно").tag(10)
                            Text("30 хв · найбільше RAM").tag(30)
                        }
                        Text("Фонові підказки обробляються локально. Ручний Fn або «Продовжити» передає короткий фрагмент вибраній швидкій моделі. Tab приймає слово, Shift-Tab — усе, Esc ховає.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 8)
                }

                HStack {
                    Button("Продовжити · \(model.fastChoice?.title ?? "модель не вибрано")", systemImage: "text.append") {
                        model.suggestWriting()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.writingText.isEmpty || model.isWritingBusy)

                    Button("Виправити окремо", systemImage: "wand.and.stars") {
                        model.rewriteWriting()
                    }
                    .disabled(model.writingText.isEmpty || model.isWritingBusy)
                    .help("Для онлайн-моделі спершу показує, кому й скільки тексту буде передано")

                    if let fnStatus = model.writingFnStatus {
                        HStack(spacing: 4) {
                            Circle().fill(Color.blue).frame(width: 6, height: 6)
                            Text(fnStatus)
                                .font(.caption.monospaced())
                                .foregroundStyle(.blue)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                    }

                    if model.isWritingBusy {
                        ProgressView().controlSize(.small)
                    }
                }

                if let review = model.pendingWritingReview {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Перегляд перед онлайн-виправленням", systemImage: "lock.shield")
                            .font(.headline)
                        Text("До \(review.choice.title) буде передано весь поточний текст (\(review.textBytes.formatted()) байтів). Нічого не надіслано до підтвердження. Виправлена версія з’явиться окремо й не замінить чернетку сама.")
                            .font(.callout)
                        HStack {
                            Button("Не надсилати") { model.cancelWritingReview() }
                            Button("Надіслати до \(review.choice.title)") { _ = model.confirmWritingRewrite() }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                }
                if let reviewError = model.writingReviewError {
                    Label(reviewError, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                }

                if !model.writingSuggestion.isEmpty || !model.writingOrigin.isEmpty {
                    VStack(alignment: .leading, spacing: 9) {
                        Label("Пропозиція", systemImage: "sparkles")
                            .font(.caption2.weight(.semibold))
                            .tracking(0.6)
                            .foregroundStyle(BrainStyle.accent)
                        if !model.writingSuggestion.isEmpty {
                            Text(model.writingSuggestion)
                                .font(.system(size: 15, weight: .medium))
                                .textSelection(.enabled)
                            Button("Прийняти продовження", systemImage: "checkmark") {
                                model.acceptWriting()
                            }
                            Button("Прийняти слово",systemImage:"text.cursor") { model.acceptWritingWord() }
                        }
                        Text("Джерело: \(model.writingOrigin)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .background(BrainStyle.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .transition(.opacity.combined(with: reduceMotion ? .identity : .move(edge: .top)))
                }

                if !model.draftText.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Виправлена версія")
                            .font(.caption2.weight(.semibold))
                            .tracking(0.6)
                            .foregroundStyle(BrainStyle.accent)
                        Text(model.draftText)
                            .font(.system(size: 15))
                            .lineSpacing(4)
                            .textSelection(.enabled)
                        HStack {
                            Button("Застосувати до чернетки", systemImage: "checkmark.circle.fill") {
                                model.writingText = model.draftText
                                model.draftText = ""
                            }
                            .buttonStyle(.borderedProminent)
                            Button("Відхилити") { model.draftText = "" }
                        }
                        Text("Оригінал вище не зміниться, доки ви не натиснете «Застосувати».")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .background(BrainStyle.editor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                Divider()

                Toggle("Додавати знання з моїх джерел до контексту письма", isOn: $model.includeKnowledgeInWriting)
                    .font(.headline)
                Text("Додає релевантні уривки до контексту. Передавання знань онлайн потребує окремого дозволу в «Помічнику»; без нього уривки лишаються локальними.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                Text("Назва нотатки").font(.caption).foregroundStyle(.secondary)
                HStack {
                    TextField("Назва нотатки", text: $model.writingTitle)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 300)
                    Button("Зберегти в пам’ять", systemImage: "square.and.arrow.down") {
                        model.saveNote(title: model.writingTitle, body: model.writingText)
                    }
                    .disabled(model.writingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Відкрити tinyVoice", systemImage: "waveform") {
                        model.openTinyVoice()
                    }
                    .disabled(!model.tinyVoiceAvailable)
                }
            }
            .frame(maxWidth: 800, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(32)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: model.writingSuggestion.isEmpty)
        }
        .background(BrainStyle.document)
    }
}

private struct ConnectionsOverview: View {
    @EnvironmentObject private var model: BrainModel

    var body: some View {
        VStack(spacing: 0) {
            ColumnHeader(title: "Налаштування", subtitle: "Підказки, пам’ять і дані")
            VStack(alignment: .leading, spacing: 16) {
                ConnectionLine(
                    title: "tinyVoice",
                    detail: model.tinyVoiceAvailable ? "Доступний" : "Не знайдено",
                    connected: model.tinyVoiceAvailable
                )
                Text("Оберіть групу праворуч. Моделі для письма й контексту — у Помічнику.")
                    .font(.callout).foregroundStyle(.secondary)
                Divider()
                Text(model.status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(18)
        }
        .background(BrainStyle.canvas)
    }
}

private struct ConnectionLine: View {
    let title: String
    let detail: String
    let connected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Circle()
                .fill(connected ? BrainStyle.mint : Color.secondary.opacity(0.3))
                .frame(width: 7, height: 7)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

enum SettingsGroup: String, CaseIterable, Identifiable {
    case suggestions, memory, tinyVoice, data
    var id: Self { self }
    var title: String {
        switch self {
        case .suggestions: return "Підказки"
        case .memory: return "Пам’ять"
        case .tinyVoice: return "tinyVoice"
        case .data: return "Дані"
        }
    }
}

struct ConnectionsDetail: View {
    @EnvironmentObject private var model: BrainModel
    @State private var group = SettingsGroup.suggestions

    init(group: SettingsGroup = .suggestions) { _group = State(initialValue: group) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("Налаштування").font(.title.bold())
                Spacer()
                Button("Моделі…", systemImage: "sparkles") { model.selectedSection = .assistant }
                    .help("Вибрати швидку модель для письма й розумну для контексту")
            }
            Picker("Група налаштувань", selection: $group) {
                ForEach(SettingsGroup.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("settings.group")

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    switch group {
                    case .suggestions:
                        AutocompleteSettings(controller: model.autocomplete)
                        Divider()
                        DisclosureGroup("Тап по корпусу · скриншот") {
                            ChassisTapSettingsView(controller: model.chassisTap).padding(.top, 12)
                        }
                    case .memory:
                        ScreenMemorySettingsView(controller: model.screenMemory)
                    case .tinyVoice:
                        tinyVoiceSettings
                    case .data:
                        DataSafetySection()
                        Divider()
                        DisclosureGroup("Можливості та походження компонентів") {
                            FeatureCatalogView(controller: model.autocomplete, screenMemory: model.screenMemory)
                                .padding(.top, 12)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            .id(group)
        }
        .frame(maxWidth: 760, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(24)
        .background(BrainStyle.document)
        .tint(BrainStyle.accent)
        .onDisappear { model.autocomplete.finishShortcutCheck() }
        .onChange(of: group) { _, _ in model.autocomplete.finishShortcutCheck() }
    }

    private var tinyVoiceSettings: some View {
        ConnectionSection(title: "tinyVoice", symbol: "waveform") {
                    LabeledContent("Стан") {
                        Text(model.tinyVoiceAvailable ? "Доступний" : "Не знайдено")
                            .foregroundStyle(.secondary)
                    }
                    Toggle("Автоматична синхронізація", isOn: $model.syncEnabled)
                    Toggle("Живий локальний обмін", isOn: $model.tinyVoiceExchangeEnabled)
                    Text(model.tinyVoiceExchangeStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Передає лише живий контекст через локальний сокет; базу tinyVoice не відкриває.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    LabeledContent("Остання синхронізація") {
                        if let date = model.lastSync {
                            Text(date, format: .dateTime.day().month().year().hour().minute())
                        } else {
                            Text("Ще не виконувалась").foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Button("Синхронізувати зараз", systemImage: "arrow.triangle.2.circlepath") {
                            model.syncTinyVoice()
                        }
                        .disabled(model.isImporting || !model.tinyVoiceAvailable)
                        Button("Відкрити tinyVoice", systemImage: "arrow.up.forward.app") {
                            model.openTinyVoice()
                        }
                        .disabled(!model.tinyVoiceAvailable)
                    }
                    Text(model.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
        }
    }
}

struct ChassisTapSettingsView: View {
    @EnvironmentObject private var model: BrainModel
    @ObservedObject var controller: ChassisTapController
    var compact = false

    var body: some View {
        ConnectionSection(title: compact ? "Тап по корпусу" : "Скриншот тапом по корпусу", symbol: "hand.tap") {
            if compact {
                LabeledContent("Дія", value: "Скриншот активного вікна")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Тап по MacBook знімає лише активне дозволене вікно. PNG зберігається локально; OCR і моделі не запускаються.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !ActiveWindowScreenshot.permissionGranted() {
                Button(compact ? "Доступ до екрана…" : "Надати доступ до запису екрана…", systemImage: "lock.open") {
                    model.requestScreenshotPermission()
                }
                Text("Після дозволу в macOS може знадобитися перезапуск tinyBrain.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Розпізнавати тапи", isOn: Binding(
                get: { controller.requestedEnabled },
                set: { model.setChassisTapEnabled($0) }
            ))
            .disabled(!ActiveWindowScreenshot.permissionGranted())
            Picker("Спрацьовувати після", selection: $controller.requiredTaps) {
                Text("Один тап").tag(1)
                Text("Два тапи").tag(2)
            }
            .pickerStyle(.segmented)
            HStack {
                Text("Чутливість")
                Slider(value: $controller.sensitivity, in: 0...1, step: 0.05)
                    .accessibilityLabel("Чутливість тапу по корпусу")
                Text("\(Int(controller.sensitivity * 100)) %")
                    .monospacedDigit()
                    .frame(width: 46, alignment: .trailing)
            }
            if compact {
                Text("Більше значення — реакція на легший тап. Якщо реагує на друк — зменште чутливість.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Поріг: \(controller.thresholdG, specifier: "%.2f") g · збільшіть чутливість, якщо легкий тап не видно; зменште, якщо реагує на друк.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Text("Сигнал")
                    .font(.caption)
                ProgressView(value: controller.signal)
                    .accessibilityLabel("Сила останнього руху відносно порога")
                    .accessibilityValue("\(Int(controller.signal * 100)) відсотків")
            }
            Text(controller.status)
                .font(.caption)
                .foregroundStyle(controller.enabled ? .primary : .secondary)
            if !compact {
                Text("Датчик: \(controller.enabled ? "працює" : "зупинений") · \(controller.reportCount) отриманих вимірів. Увімкнення зберігається після перезапуску.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let lastTap=controller.lastTap {
                Text("Останній розпізнаний тап: \(lastTap.formatted(date:.omitted,time:.standard))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !compact {
            HStack {
                Button("Скриншот через 3 с", systemImage: "camera") { model.manualScreenshot() }
                    .disabled(model.isCapturingScreenshot)
                if model.lastScreenshotURL != nil {
                    Button("Показати у Finder", systemImage: "folder") { model.revealLastScreenshot() }
                }
            }
            Text(model.screenshotStatus)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.updatesFrequently)
            }
        }
    }
}

private struct AutocompleteSettings: View {
    @EnvironmentObject private var model: BrainModel
    @ObservedObject var controller: AutocompleteController

    private var addableApps: [String] {
        Array(Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)))
            .filter { id in
                !model.allowlistManager.config.allowedBundleIDs.contains(id) &&
                    !BrowserMetadataHelper.isUnverifiedBrowser(
                        bundleID: id,
                        bundleURL: NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == id })?.bundleURL
                    ) &&
                    !TargetAllowlistConfig.hardExcludedBundleFragments.contains {
                        id.localizedCaseInsensitiveContains($0)
                    }
            }
            .sorted()
    }

    var body: some View {
        ConnectionSection(title: "Системне автодоповнення", symbol: "text.badge.plus") {
            AssistantShortcutControls(controller:controller)
            Toggle("Усі звичайні програми — без додавання кожної окремо",isOn:Binding(
                get:{ model.allowlistManager.config.allowAllNonSensitiveApps },
                set:{ model.allowlistManager.setAllowAllNonSensitiveApps($0); controller.invalidateContext(); model.objectWillChange.send() }
            ))
            Text("Цей спільний дозвіл діє для ручної Fn, знімків і ввімкненого локального OCR. Паролі, термінали, віддалені робочі столи та приватні/неперевірені браузерні вікна виключені. Фонове надсилання онлайн має окремий перемикач нижче.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle(
                "Показувати підказки в інших програмах",
                isOn: Binding(
                    get: { controller.enabled },
                    set: { model.allowlistManager.setEnabled($0); controller.setEnabled($0) }
                )
            )
            Toggle("Підказувати автоматично після паузи в друкуванні", isOn: Binding(
                get: { model.automaticExternalPreviewEnabled },
                set: { model.setAutomaticExternalPreviewEnabled($0) }
            ))
            Toggle("Дозволити онлайн-покращення у фоні", isOn: Binding(
                get: { model.automaticOnlinePreviewEnabled },
                set: { model.setAutomaticOnlinePreviewEnabled($0) }
            ))
            .disabled(!model.automaticExternalPreviewEnabled)
            Text("Автоматичні підказки починаються локально. Онлайн-покращення регулярно надсилає швидкій моделі текст дозволеного поля й перевірений контекст того самого вікна. Знання потребують окремого дозволу в «Помічнику». Вставлення — лише після Tab.")
                .font(.caption).foregroundStyle(.secondary)
            LabeledContent("Автоматичний preview") {
                Text(controller.automaticPreviewState.accessibilityLabel)
                    .foregroundStyle(.secondary)
            }
            Text("\(controller.shortcut.label) — доповнити · ×2 — відповісти · Tab — слово або відповідь · Shift-Tab — усе · Esc — скасувати")
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent("Стан") {
                Text(controller.status).foregroundStyle(.secondary)
            }
            AssistantPermissionsView()
            if !controller.appName.isEmpty {
                LabeledContent("Програма") {
                    Text(controller.appName).foregroundStyle(.secondary)
                }
            }
            if !controller.lastSuggestion.isEmpty {
                LabeledContent("Остання підказка") {
                    Text(controller.lastSuggestion)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Divider()
            DisclosureGroup("Програми та винятки") {
            Toggle(
                "Дозволити перевірені браузери (лише звичайний режим, ніколи приватний)",
                isOn: Binding(
                    get: { model.allowlistManager.config.allowVerifiedBrowsers },
                    set: { model.allowlistManager.setAllowVerifiedBrowsers($0) }
                )
            )
            .font(.caption)
            Menu("Додати відкриту програму…") {
                ForEach(addableApps, id: \.self) { id in
                    Button(NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == id })?.localizedName ?? id) {
                        model.allowlistManager.add(id)
                    }
                }
            }
            .disabled(addableApps.isEmpty)
            Text("Неперевірені браузери не пропонуються: tinyBrain не може довести, що їхнє вікно не приватне.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Перевірка режиму браузера: Chrome та Arc потребують окремого дозволу macOS «Автоматизація». Підтримку інших браузерів не підтверджено; приватні й неперевірені вікна блокуються.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(["com.google.Chrome","company.thebrowser.Browser"],id:\.self) { id in
                if let browser=NSRunningApplication.runningApplications(withBundleIdentifier:id).first,
                   !BrowserMetadataHelper.browserAutomationPermissionGranted(id) {
                    Button("Дозволити перевірку режиму \(browser.localizedName ?? id)…") {
                        _ = BrowserMetadataHelper.requestBrowserAutomationPermission(id)
                        controller.invalidateContext(); model.objectWillChange.send()
                    }
                    .help("Читає лише режим normal/incognito й URL активної вкладки. Дозвіл macOS запитується тільки цим натисканням.")
                }
            }
            DisclosureGroup(model.allowlistManager.config.allowAllNonSensitiveApps ? "Дозволені відкриті програми та винятки" : "Дозволені програми · \(model.allowlistManager.config.allowedBundleIDs.count)") {
                ForEach((model.allowlistManager.config.allowAllNonSensitiveApps
                    ? Array(Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))).filter { model.allowlistManager.config.isAllowed(bundleID:$0) == .allowed }
                    : Array(model.allowlistManager.config.allowedBundleIDs)).sorted(), id: \.self) { id in
                    HStack {
                        Text(NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == id })?.localizedName ?? id)
                        Spacer()
                        Button("Прибрати", systemImage: "minus.circle") { model.allowlistManager.remove(id); controller.invalidateContext(); model.objectWillChange.send() }
                            .labelStyle(.iconOnly)
                            .help("Заборонити \(id)")
                    }
                }
                ForEach(model.allowlistManager.config.excludedBundleIDs.subtracting(Set(TargetAllowlistConfig.hardExcludedBundleFragments)).sorted(),id:\.self) { id in
                    HStack {
                        Text("Виключено: \(id)")
                        Spacer()
                        Button("Дозволити") { model.allowlistManager.add(id); model.objectWillChange.send() }
                    }
                }
            }
            }
            DisclosureGroup("Діагностика локального preview") {
                Text(model.localPreviewWarmupStatus).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct ColumnHeader<Accessory: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let accessory: Accessory

    init(title: String, subtitle: String, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory()
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            accessory
        }
        .padding(.horizontal, 14)
        .frame(height: 58)
    }
}

private extension ColumnHeader where Accessory == EmptyView {
    init(title: String, subtitle: String) {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

private struct DetailField: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body)
                .textSelection(.enabled)
        }
    }
}

struct ConnectionSection<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: Content

    init(title: String, symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Label(title, systemImage: symbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
            content
        }
    }
}

@MainActor final class DictionaryDraft: ObservableObject, Identifiable {
    let id = UUID()
    var entry: DictionaryEntry
    var originalTerm: String?
    weak var draftStore: DraftStore?
    @Published var term: String {
        didSet { persistDraft() }
    }
    @Published var aliases: String {
        didSet { persistDraft() }
    }
    @Published var meaning: String {
        didSet { persistDraft() }
    }

    init(entry: DictionaryEntry = DictionaryEntry(term: ""), originalTerm: String? = nil, draftStore: DraftStore? = nil) {
        self.entry = entry
        self.originalTerm = originalTerm
        self.draftStore = draftStore

        // If there is an unsaved dictionary draft in draftStore matching this entry or new entry, restore it
        if let saved = draftStore?.dictionary, !saved.isEmpty,
           (originalTerm == nil && saved.originalTerm == nil) || (originalTerm != nil && (saved.entryID == entry.id || saved.originalTerm == originalTerm)) {
            self.term = saved.term
            self.aliases = saved.aliases.joined(separator: ", ")
            self.meaning = saved.meaning
        } else {
            self.term = entry.term
            self.aliases = entry.aliases.joined(separator:", ")
            self.meaning = entry.meaning
        }
    }

    private func persistDraft() {
        guard let draftStore else { return }
        let trimmedAliases = aliases
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        draftStore.saveDictionaryDraft(
            entryID: entry.id,
            originalTerm: originalTerm,
            term: term,
            aliases: trimmedAliases,
            meaning: meaning
        )
    }

    func clearDraft() {
        guard let draftStore else { return }
        draftStore.clearDictionaryDraft()
    }

    /// Retain the persisted draft until the store explicitly confirms success.
    func save(using onSave: (DictionaryEntry, String?) -> Bool) -> Bool {
        var normalized = entry
        normalized.term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.term.isEmpty else { return false }
        normalized.aliases = aliases.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        normalized.meaning = meaning.trimmingCharacters(in: .whitespacesAndNewlines)
        guard onSave(normalized, originalTerm) else { return false }
        clearDraft()
        return true
    }
}

enum BrainStyle {
    static let accent = Color(nsColor:NSColor(name:nil) { appearance in
        appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
            ? NSColor(calibratedRed:0.67,green:0.71,blue:1,alpha:1)
            : NSColor(calibratedRed:0.29,green:0.31,blue:0.68,alpha:1)
    })
    static let mint = Color(red: 0.23, green: 0.72, blue: 0.58)
    static let canvas = Color(nsColor: .underPageBackgroundColor)
    static let sidebar = Color(nsColor: .windowBackgroundColor)
    static let document = Color(nsColor: .textBackgroundColor)
    static let editor = Color(nsColor: .controlBackgroundColor)
}

private func sourceName(_ path: String) -> String {
    guard !path.isEmpty else { return "Без файлу" }
    if path.hasPrefix("tinybrain://") { return "tinyBrain" }
    return URL(fileURLWithPath: path).lastPathComponent
}
