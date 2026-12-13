import AppKit
import Foundation
import SwiftUI
import TinyBrainCore

struct ExternalKnowledgeList: View {
    @EnvironmentObject private var model: BrainModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .background(BrainStyle.canvas)
        .task {
            if model.externalKnowledge == nil, model.knowledgeError == nil {
                await model.refreshKnowledge()
            }
        }
        .onChange(of: model.knowledgeKind) { _, _ in model.refreshSearch() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Знання tinyVoice")
                        .font(.system(size: 17, weight: .semibold))
                    Text("\(model.filteredKnowledge.count) із \(allEntries.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let updatedAt = model.knowledgeUpdatedAt {
                        Text("Оновлено \(updatedAt, format: .dateTime.hour().minute())")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
                if model.isReadingKnowledge { ProgressView().controlSize(.small) }
                Button("Оновити", systemImage: "arrow.clockwise") {
                    Task { await model.refreshKnowledge() }
                }
                .labelStyle(.iconOnly)
                .disabled(model.isReadingKnowledge)
                .help("Повторно прочитати базу знань tinyVoice")
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Пошук у знаннях", text: $model.query)
                    .textFieldStyle(.plain)
                if !model.query.isEmpty {
                    Button("Очистити", systemImage: "xmark.circle.fill") { model.query = "" }
                        .buttonStyle(.plain)
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Picker("Тип знання", selection: $model.knowledgeKind) {
                Text("Усі (\(allEntries.count))").tag(nil as ExternalKnowledgeKind?)
                filter("Люди", kind: .person)
                filter("Проєкти", kind: .project)
                filter("Твердження", kind: .claim)
                filter("Завдання", kind: .task)
            }
            .pickerStyle(.menu)
            .labelsHidden()
        }
        .padding(16)
    }

    @ViewBuilder private var content: some View {
        if model.isReadingKnowledge, model.externalKnowledge == nil {
            stateView("Читаю знання tinyVoice", symbol: "arrow.triangle.2.circlepath", detail: "База відкривається лише для читання.")
        } else if let error = model.knowledgeError {
            stateView("Знання недоступні", symbol: "exclamationmark.triangle", detail: error, retry: true)
        } else if model.filteredKnowledge.isEmpty {
            stateView(
                allEntries.isEmpty ? "У базі ще немає знань" : "Для цього фільтра нічого немає",
                symbol: "point.3.filled.connected.trianglepath.dotted",
                detail: allEntries.isEmpty ? "Дані створює та змінює tinyVoice." : "Оберіть інший тип або змініть пошук."
            )
        } else {
            List(model.filteredKnowledge, selection: $model.selectedKnowledgeID) { entry in
                ExternalKnowledgeRow(entry: entry)
                    .tag(entry.id)
            }
            .listStyle(.inset)
        }
    }

    private var allEntries: [ExternalKnowledgeEntry] { model.externalKnowledge?.entries ?? [] }

    private func filter(_ title: String, kind: ExternalKnowledgeKind) -> some View {
        Text("\(title) (\(allEntries.filter { $0.kind == kind }.count))").tag(Optional(kind))
    }

    private func stateView(_ title: String, symbol: String, detail: String, retry: Bool = false) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(detail).textSelection(.enabled)
        } actions: {
            if retry {
                Button("Спробувати ще раз") { Task { await model.refreshKnowledge() } }
                    .disabled(model.isReadingKnowledge)
            }
        }
    }
}

private struct ExternalKnowledgeRow: View {
    let entry: ExternalKnowledgeEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(entry.title.isEmpty ? entry.body : entry.title)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(2)
            if !entry.body.isEmpty, entry.body != entry.title {
                Text(entry.body.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack(spacing: 6) {
                Label(entry.kind.ukrainianTitle, systemImage: entry.kind.symbol)
                if let status = entry.translatedStatus {
                    Text("·")
                    Text(status)
                }
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

struct ExternalKnowledgeDetail: View {
    @EnvironmentObject private var model: BrainModel

    var body: some View {
        Group {
            if let entry = model.selectedKnowledge {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        summary(entry)
                        timestamps(entry)
                        citations(entry)
                        relations(entry.relatedIDs)
                        advanced(entry)
                        sourceActions
                    }
                    .frame(maxWidth: 780, alignment: .leading)
                    .padding(30)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ContentUnavailableView(
                    "Оберіть знання",
                    systemImage: "point.3.filled.connected.trianglepath.dotted",
                    description: Text("Тут з’являться канонічні дані, зв’язки та джерела з tinyVoice.")
                )
            }
        }
        .background(BrainStyle.document)
    }

    private func summary(_ entry: ExternalKnowledgeEntry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label(entry.kind.ukrainianTitle, systemImage: entry.kind.symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BrainStyle.accent)
                Spacer()
                if let status = entry.translatedStatus {
                    Text(status)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(BrainStyle.accent.opacity(0.09), in: Capsule())
                }
            }
            Text(entry.title.isEmpty ? entry.body : entry.title)
                .font(.system(size: 27, weight: .bold))
                .textSelection(.enabled)
            if !entry.body.isEmpty, entry.body != entry.title {
                Text(entry.body)
                    .font(.system(size: 15))
                    .lineSpacing(4)
                    .textSelection(.enabled)
            }
            Label("Власник даних: tinyVoice · лише читання", systemImage: "lock.open.display")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func timestamps(_ entry: ExternalKnowledgeEntry) -> some View {
        let values = entry.timestampValues
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Label("Час", systemImage: "clock")
                    .font(.headline)
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                    LabeledContent(value.label) {
                        Text(value.date, format: .dateTime.day().month(.wide).year().hour().minute().second())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private func citations(_ entry: ExternalKnowledgeEntry) -> some View {
        if !entry.sourceIDs.isEmpty {
            let availableIDs = Set(entry.citations.map(\.id))
            let missingIDs = entry.sourceIDs.filter { !availableIDs.contains($0) }
            VStack(alignment: .leading, spacing: 10) {
                Label("Точні джерела", systemImage: "quote.bubble").font(.headline)
                ForEach(Array(entry.citations.enumerated()), id: \.offset) { _, citation in
                    DisclosureGroup {
                        Text(citation.text)
                            .font(.system(size: 14))
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .padding(.top, 7)
                    } label: {
                        Label(citationSummary(citation), systemImage: citation.kind.symbol)
                            .font(.callout.weight(.medium))
                    }
                    .help(citation.id)
                }
                ForEach(Array(missingIDs.enumerated()), id: \.offset) { _, sourceID in
                    Label("Джерело недоступне", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .help(sourceID)
                }
            }
        }
    }

    @ViewBuilder private func relations(_ values: [String]) -> some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Label("Пов’язані записи", systemImage: "link").font(.headline)
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                    if model.canOpenKnowledgeRelation(value), let title = relationTitle(value) {
                        Button(title) { model.openKnowledgeRelation(value) }
                            .buttonStyle(.link)
                            .help(value)
                    } else {
                        Label("Пов’язаний запис недоступний", systemImage: "link")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .help(value)
                    }
                }
            }
        }
    }

    private func relationTitle(_ id: String) -> String? {
        if let entry = model.externalKnowledge?.entries.first(where: { $0.id == id }) {
            let title = entry.title.isEmpty ? entry.body : entry.title
            return title.isEmpty ? entry.kind.ukrainianTitle : title
        }
        guard id.hasPrefix("meeting:") else { return nil }
        let sourceID = String(id.dropFirst("meeting:".count))
        return model.records.first { $0.kind == .meeting && $0.sourceID == sourceID }?.title
    }

    private func citationSummary(_ citation: ExternalKnowledgeCitation) -> String {
        var parts = [citation.kind.title]
        if let speaker = citation.speakerLabel, !speaker.isEmpty { parts.append("Спікер: \(speaker)") }
        if let startMs = citation.startMs { parts.append(timestamp(startMs)) }
        return parts.joined(separator: " · ")
    }

    private func timestamp(_ milliseconds: Int) -> String {
        let seconds = max(0, milliseconds) / 1_000
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private func advanced(_ entry: ExternalKnowledgeEntry) -> some View {
        DisclosureGroup("Технічні дані") {
            VStack(alignment: .leading, spacing: 10) {
                LabeledContent("ID запису") { technicalText(entry.id) }
                LabeledContent("ID у tinyVoice") { technicalText(entry.sourceID) }
                technicalIDs("ID джерел", entry.sourceIDs)
                technicalIDs("ID зв’язків", entry.relatedIDs)
            }
            .font(.caption)
            .padding(.top, 8)
        }
        .foregroundStyle(.secondary)
    }

    private func technicalIDs(_ title: String, _ values: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            if values.isEmpty {
                Text("Немає").foregroundStyle(.tertiary)
            } else {
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in technicalText(value) }
            }
        }
    }

    private func technicalText(_ value: String) -> some View {
        Text(value)
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
    }

    private var sourceActions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text("tinyBrain показує знімок. Підтвердження, редагування та видалення залишаються у tinyVoice.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if let url = model.externalKnowledge?.sourceURL, url.isFileURL {
                    Button("Показати базу у Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
                Button("Відкрити tinyVoice", systemImage: "waveform") { model.openTinyVoice() }
                    .disabled(!FileManager.default.fileExists(atPath: "/Applications/tinyVoice.app"))
            }
        }
    }
}

private extension ExternalKnowledgeKind {
    var ukrainianTitle: String {
        switch self {
        case .person: return "Людина"
        case .project: return "Проєкт"
        case .claim: return "Твердження"
        case .task: return "Завдання"
        }
    }

    var symbol: String {
        switch self {
        case .person: return "person"
        case .project: return "folder"
        case .claim: return "quote.bubble"
        case .task: return "checklist"
        }
    }
}

private extension ExternalKnowledgeEntry {
    var translatedStatus: String? {
        switch status {
        case "proposed": return "Запропоновано"
        case "confirmed": return "Підтверджено"
        case "rejected": return "Відхилено"
        case "superseded": return "Замінено"
        case "open": return "Відкрито"
        case "done": return "Виконано"
        case "dropped": return "Скасовано"
        case .none: return nil
        default: return status
        }
    }

    var timestampValues: [(label: String, date: Date)] {
        [
            createdAt.map { ("Створено", $0) },
            updatedAt.map { ("Оновлено", $0) },
            startedAt.map { ("Початок", $0) },
            dueAt.map { ("Термін", $0) },
            extractedAt.map { ("Видобуто", $0) }
        ].compactMap { $0 }
    }
}

private extension ExternalKnowledgeCitation.Kind {
    var title: String {
        switch self {
        case .segment: return "Цитата з розмови"
        case .chunk: return "Уривок документа"
        }
    }

    var symbol: String {
        switch self {
        case .segment: return "waveform"
        case .chunk: return "doc.text"
        }
    }
}
