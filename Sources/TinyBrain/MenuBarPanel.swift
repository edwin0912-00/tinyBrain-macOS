import AppKit
import ApplicationServices
import SwiftUI
import TinyBrainCore

@MainActor
struct MenuBarPanel: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var model: BrainModel
    @ObservedObject private var autocomplete: AutocompleteController
    @ObservedObject private var screenMemory: ScreenMemoryController
    private let onOpenLibrary:(() -> Void)?
    private let onDismiss:(() -> Void)?
    var height:CGFloat = 650
    @FocusState private var searchFocused: Bool

    @State private var query = ""
    @State private var results: [SearchHit] = []
    @State private var searchError: String?
    @State private var resultsQuery = ""
    @State private var isSearching = false
    @State private var showingControls = false

    init(model: BrainModel,onOpenLibrary:(() -> Void)? = nil,onDismiss:(() -> Void)? = nil) {
        self.model = model
        autocomplete = model.autocomplete
        screenMemory = model.screenMemory
        self.onOpenLibrary = onOpenLibrary; self.onDismiss = onDismiss
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            header
            Picker("Розділ панелі", selection: $showingControls) {
                Text("Огляд").tag(false)
                Text("Керування").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("panel.section")
            if !showingControls { search }
            if model.isCapturingScreenshot || model.lastScreenshotURL != nil || model.screenshotFailed {
                HStack(spacing: 8) {
                    Image(systemName: model.isCapturingScreenshot ? "camera.aperture" : (model.screenshotFailed ? "exclamationmark.triangle" : "checkmark.circle"))
                        .foregroundStyle(model.screenshotFailed ? Color.orange : BrainStyle.accent)
                    Text(model.screenshotStatus)
                        .font(.caption)
                        .lineLimit(2)
                        .help(model.screenshotStatus)
                    Spacer(minLength: 0)
                    if model.lastScreenshotURL != nil && !model.screenshotFailed {
                        Button("У Finder") { model.revealLastScreenshot() }
                            .buttonStyle(.borderless)
                    }
                }
            }
            GeometryReader { area in
                ScrollView {
                    VStack(alignment:.leading,spacing:10) {
                        if showingControls {
                            card {
                                AssistantShortcutControls(controller: autocomplete, compact: true)
                            }
                            card {
                                ChassisTapSettingsView(controller: model.chassisTap, compact: true)
                                    .environmentObject(model)
                            }
                        } else {
                            if trimmedQuery.isEmpty {
                                memorySummary
                                shortcuts
                                card {
                                    syncControls
                                    Divider()
                                    autocompleteControls
                                    Divider()
                                    modelControls
                                }
                            }
                            recordsList
                        }
                    }
                }
                .scrollIndicators(showingControls ? .visible : .never)
                .frame(width:area.size.width,height:area.size.height)
            }
            Divider()
            footer
        }
        .padding(12)
        .background(.ultraThinMaterial)
        .frame(width:430,height:height)
        .tint(BrainStyle.accent)
        .environment(\.locale, Locale(identifier: "uk_UA"))
        .onAppear { searchFocused = !showingControls }
        .onChange(of: showingControls) { _, controls in
            searchFocused = !controls
            if !controls { autocomplete.finishShortcutCheck() }
        }
        .onDisappear { autocomplete.finishShortcutCheck() }
        .task { await model.refreshModels() }
        .onExitCommand {
            if showingControls { showingControls = false }
            else if !query.isEmpty { query = "" }
            else { onDismiss?() }
        }
        .task(id: query) { await updateResults() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("tinyBrain")
                    .font(.system(size: 20, weight: .bold))
                HStack(spacing: 5) {
                    Circle()
                        .fill(screenMemory.isCapturing ? Color.green : Color.secondary)
                        .frame(width: 6, height: 6)
                    Text(screenMemory.isCapturing ? "Екранна пам’ять працює" :
                            screenMemory.enabled ? "Екранна пам’ять на паузі" : "Екранна пам’ять вимкнена")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .help(screenMemory.status)
            }
            Spacer()
            if screenMemory.isCapturing {
                Button {
                    model.setContinuousCaptureEnabled(false)
                } label: {
                    Image(systemName: "pause.fill")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .help("Призупинити екранну пам’ять")
                .accessibilityLabel("Призупинити екранну пам’ять")
            }
            Button {
                model.manualScreenshot()
            } label: {
                Image(systemName: "camera")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .disabled(model.isCapturingScreenshot)
            .help("Скриншот активного вікна через 3 секунди")
            .accessibilityLabel("Зробити скриншот через 3 секунди")
        }
        .padding(.horizontal, 2)
    }

    private var search: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Пошук у збережених джерелах", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit { openSubmittedSearch() }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Очистити пошук")
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 38)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(searchFocused ? BrainStyle.accent.opacity(0.65) : Color.primary.opacity(0.09), lineWidth: 1)
        }
    }

    private var memorySummary: some View {
        card {
            Button {
                open(.library)
            } label: {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Пам’ять")
                            .font(.callout.weight(.semibold))
                        Text("\(model.totalCount) збережених джерел")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "brain.head.profile")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(BrainStyle.accent)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Відкрити бібліотеку пам’яті (\(model.totalCount) збережених джерел)")

            HStack(spacing: 8) {
                ForEach(MemoryKind.allCases, id: \.rawValue) { kind in
                    Button {
                        switch kind {
                        case .meeting: open(.meetings)
                        case .dictation: open(.dictations)
                        case .note: open(.library, search: kind.title)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label(kind.title, systemImage: kind.symbol)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text("\(model.counts[kind, default: 0])")
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(kind.title): \(model.counts[kind, default: 0]) джерел")
                }
            }
        }
    }

    private var shortcuts: some View {
        HStack(spacing: 8) {
            shortcut("Письмо", symbol: "text.cursor") { open(.writing) }
            shortcut("Словник", symbol: "character.book.closed") { open(.dictionary) }
            shortcut("Знання", symbol: "point.3.filled.connected.trianglepath.dotted") { open(.knowledge) }
            shortcut("tinyVoice", symbol: "waveform") { model.openTinyVoice() }
                .disabled(!tinyVoiceAppAvailable)
        }
    }

    private var syncControls: some View {
        let state = ControlPanelState.sync(
            sourceAvailable: model.tinyVoiceAvailable,
            enabled: model.syncEnabled,
            importing: model.isImporting
        )

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing:10) {
                VStack(alignment:.leading,spacing:4) {
                    Text("Автоімпорт tinyVoice")
                        .font(.headline)
                    HStack(spacing:8) {
                        status(state)
                        if let date = model.lastSync, model.tinyVoiceAvailable {
                            Text(date,style:.relative).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength:4)
                Button {
                    model.syncTinyVoice()
                } label: { Image(systemName:"arrow.triangle.2.circlepath") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Синхронізувати tinyVoice зараз")
                    .help(tinyVoiceAvailability)
                    .disabled(state == .working || state == .unavailable)
                Toggle("Автоімпорт", isOn: $model.syncEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!model.tinyVoiceAvailable)
                    .accessibilityLabel("Автоматична синхронізація tinyVoice")
            }
            if let error = model.errorMessage, !error.isEmpty {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private var autocompleteControls: some View {
        let trusted = AXIsProcessTrusted()
        let state = ControlPanelState.suggestions(
            enabled: autocomplete.enabled,
            accessibilityTrusted: trusted
        )

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing:10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Системні підказки")
                        .font(.headline)
                    status(state)
                }
                Spacer(minLength: 12)
                if trusted {
                    Toggle(
                        "Системні підказки",
                        isOn: Binding(
                            get: { autocomplete.enabled },
                            set: { autocomplete.setEnabled($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel("Системні підказки")
                } else {
                    Button("Надати доступ", systemImage: "lock.open") {
                        autocomplete.requestPermission()
                    }
                    .controlSize(.small)
                }
            }
            Text("\(autocomplete.shortcut.label) — доповнення · ×2 — відповідь · Tab — вставити")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if trusted && autocomplete.enabled && !autocomplete.status.isEmpty && !autocomplete.status.hasPrefix("Готово") {
                Text(autocomplete.status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .help(trusted ? autocomplete.status : "Потрібен доступ Accessibility у System Settings")
    }

    private var modelControls: some View {
        Button {
            open(.assistant)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label("Моделі", systemImage: "sparkles").font(.headline)
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                Text("Письмо · \(routeName(model.assistant.shortRoute))")
                Text("Мозок · \(routeName(model.assistant.replyRoute))")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Вибрати моделі в Помічнику")
    }

    private func routeName(_ id:String) -> String {
        model.channelInventory.choices.first(where:{$0.id == id})?.title ??
            (id.isEmpty ? "не вибрано" : "недоступна")
    }

    private var recordsList: some View {
        card {
            HStack {
                Text(trimmedQuery.isEmpty ? "Останні записи" : "Результати")
                    .font(.headline)
                Spacer()
                if !trimmedQuery.isEmpty && !results.isEmpty {
                    Text("до 5")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if isSearching {
                ProgressView("Шукаю…").controlSize(.small)
            } else if let searchError {
                Label(searchError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if visibleRecords.isEmpty {
                Text(trimmedQuery.isEmpty ? "Записів поки немає." : "Нічого не знайдено. Натисніть Return, щоб відкрити пошук у бібліотеці.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(visibleRecords) { item in
                        if item.id != visibleRecords.first?.id { Divider() }
                        recordButton(item)
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Button("Бібліотека", systemImage: "square.stack.3d.up") {
                open(.library)
            }
            Button("Налаштування", systemImage: "gearshape") {
                open(.connections)
            }
            Spacer()
            Button("Завершити", systemImage: "power") {
                autocomplete.stop()
                NSApp.terminate(nil)
            }
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 2)
        .padding(.top, 2)
    }

    private var trimmedQuery: String {
        BrainModel.panelQuery(query)
    }

    private var tinyVoiceAppAvailable: Bool {
        FileManager.default.fileExists(atPath: "/Applications/tinyVoice.app")
    }

    private var tinyVoiceAvailability: String {
        let app = tinyVoiceAppAvailable ? "застосунок знайдено" : "застосунок не знайдено"
        let source = model.tinyVoiceAvailable ? "джерело доступне" : "джерело недоступне"
        return "\(app); \(source)"
    }

    private var visibleRecords: [SearchHit] {
        if !trimmedQuery.isEmpty { return resultsQuery == trimmedQuery ? results : [] }
        return model.records
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(2)
            .map { SearchHit(record: $0, excerpt: "") }
    }

    @ViewBuilder
    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.07), lineWidth: 1)
            }
    }

    private func shortcut(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(BrainStyle.accent)
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 50)
        }
        .buttonStyle(.plain)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.07), lineWidth: 1)
        }
    }

    private func status(_ state: ControlPanelState) -> some View {
        Label(state.title, systemImage: state.panelSymbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(state.panelColor)
            .accessibilityLabel("Стан: \(state.title)")
    }

    private func recordButton(_ hit: SearchHit) -> some View {
        Button {
            open(.library, search: trimmedQuery.isEmpty ? nil : trimmedQuery, recordID: hit.id)
        } label: {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: hit.record.kind.symbol)
                    .foregroundStyle(BrainStyle.accent)
                    .frame(width: 18)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(hit.record.title)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if hit.excerpt.isEmpty {
                        Text(hit.record.updatedAt, style: .relative)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(hit.excerpt)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 3)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func openSubmittedSearch() {
        if resultsQuery == trimmedQuery, let first = results.first {
            open(.library, search: trimmedQuery, recordID: first.id)
        } else if !trimmedQuery.isEmpty {
            open(.library, search: trimmedQuery)
        }
    }

    private func open(_ section: BrainSection, search: String? = nil, recordID: String? = nil) {
        model.navigate(to: section, search: search, recordID: recordID)
        if let onOpenLibrary { onOpenLibrary() }
        else { openWindow(id: "library",value:"library") }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func updateResults() async {
        let text = trimmedQuery
        guard !text.isEmpty else {
            results = []
            resultsQuery = ""; isSearching = false
            searchError = nil
            return
        }
        results = []; resultsQuery = ""; isSearching = true
        defer { if text == trimmedQuery { isSearching = false } }
        do {
            try await Task.sleep(for: .milliseconds(160))
            let hits = try await model.panelSearch(text)
            try Task.checkCancellation()
            results = Array(hits.prefix(5))
            resultsQuery = text
            searchError = nil
        } catch is CancellationError {
            return
        } catch {
            guard text == trimmedQuery else { return }
            results = []
            searchError = "Пошук тимчасово недоступний"
        }
    }
}

private extension ControlPanelState {
    var panelSymbol: String {
        switch self {
        case .ready: return "checkmark.circle.fill"
        case .working: return "arrow.triangle.2.circlepath.circle.fill"
        case .paused: return "pause.circle.fill"
        case .permissionRequired: return "lock.trianglebadge.exclamationmark"
        case .unavailable: return "exclamationmark.triangle.fill"
        }
    }

    var panelColor: Color {
        switch self {
        case .ready: return BrainStyle.mint
        case .working: return BrainStyle.accent
        case .paused: return .secondary
        case .permissionRequired: return .orange
        case .unavailable: return .secondary
        }
    }
}
