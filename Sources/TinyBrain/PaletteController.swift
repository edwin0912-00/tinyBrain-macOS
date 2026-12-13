import AppKit
import Carbon.HIToolbox
import SwiftUI
import TinyBrainCore

/// One row of the palette. Writing rows hand off to the existing Fn path, so
/// every allowlist and privacy check stays in `AutocompleteController`.
enum PaletteRow: Identifiable, Equatable {
    case reply(origin: String)
    case complete
    case record(MemoryRecord, excerpt: String)

    var id: String {
        switch self {
        case .reply: return "action.reply"
        case .complete: return "action.complete"
        case .record(let record, _): return record.id
        }
    }

    /// Empty query: actions for the origin window, then the newest records.
    /// Typed query: search hits only.
    static func build(query: String, hits: [SearchHit], records: [MemoryRecord],
                      originName: String?, recentLimit: Int = 4) -> [PaletteRow] {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return hits.map { .record($0.record, excerpt: $0.excerpt) }
        }
        var rows: [PaletteRow] = []
        if let originName, !originName.isEmpty { rows += [.reply(origin: originName), .complete] }
        rows += records.sorted { $0.updatedAt > $1.updatedAt }.prefix(recentLimit).map {
            .record($0, excerpt: String($0.body.prefix(160)))
        }
        return rows
    }
}

private final class PalettePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Global ⌥Space palette. The panel does not activate tinyBrain, so the origin
/// application keeps its focused field and gets the keyboard back on close.
@MainActor final class PaletteController: NSObject, NSWindowDelegate {
    static let hotKeyLabel = "⌥Space"
    private var panel: PalettePanel?
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private weak var model: BrainModel?
    private var showLibrary: (() -> Void)?
    private(set) var hotKeyRegistered = false

    func attach(model: BrainModel, showLibrary: @escaping () -> Void) {
        self.model = model
        self.showLibrary = showLibrary
        registerHotKey()
    }

    private func registerHotKey() {
        guard hotKey == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let controller = Unmanaged<PaletteController>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in controller.toggle() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
        let id = EventHotKeyID(signature: 0x7442_726E, id: 1)
        hotKeyRegistered = RegisterEventHotKey(
            UInt32(kVK_Space), UInt32(optionKey), id, GetApplicationEventTarget(), 0, &hotKey
        ) == noErr
    }

    func toggle() {
        if panel?.isVisible == true { hide() } else { show() }
    }

    func show() {
        guard let model else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let own = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        let originName = own ? nil : front?.localizedName
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.contentView = NSHostingView(rootView: PaletteView(
            model: model, originName: originName,
            onRun: { [weak self] row, query in self?.run(row, query: query) },
            onClose: { [weak self] in self?.hide() }
        ))
        let size = NSSize(width: 720, height: 440)
        let screen = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrame(NSRect(x: screen.midX - size.width / 2,
                              y: screen.minY + screen.height * 0.62 - size.height / 2,
                              width: size.width, height: size.height), display: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() { panel?.orderOut(nil) }

    func windowDidResignKey(_ notification: Notification) { hide() }

    private func makePanel() -> PalettePanel {
        let panel = PalettePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                                 backing: .buffered, defer: true)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.title = "tinyBrain — палітра"
        panel.delegate = self
        return panel
    }

    private func run(_ row: PaletteRow, query: String) {
        guard let model else { return }
        hide()
        switch row {
        case .reply, .complete:
            let action: AssistantAction = row == .complete ? .complete : .reply
            // The origin field becomes key again after the panel leaves; then the Fn path reads it.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                model.autocomplete.refresh(action: action)
            }
        case .record(let record, _):
            let text = BrainModel.panelQuery(query)
            model.navigate(to: .library, search: text.isEmpty ? nil : text, recordID: record.id)
            showLibrary?()
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

struct PaletteView: View {
    @ObservedObject var model: BrainModel
    @ObservedObject private var autocomplete: AutocompleteController
    let originName: String?
    let onRun: (PaletteRow, String) -> Void
    let onClose: () -> Void

    @State private var query = ""
    @State private var hits: [SearchHit] = []
    @State private var searchedQuery = ""
    @State private var searchError: String?
    @State private var selection = 0
    @FocusState private var focused: Bool

    init(model: BrainModel, originName: String?,
         onRun: @escaping (PaletteRow, String) -> Void, onClose: @escaping () -> Void) {
        self.model = model
        autocomplete = model.autocomplete
        self.originName = originName
        self.onRun = onRun
        self.onClose = onClose
    }

    private var trimmed: String { BrainModel.panelQuery(query) }
    private var rows: [PaletteRow] {
        PaletteRow.build(query: trimmed, hits: searchedQuery == trimmed ? hits : [],
                         records: model.records, originName: originName)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "brain.head.profile").font(.title2).foregroundStyle(.tint)
                TextField("Знайти в пам’яті…", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 22)).focused($focused)
                    .onSubmit { runSelected() }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.escape) { onClose(); return .handled }
                    .accessibilityIdentifier("palette.query")
                Text(PaletteController.hotKeyLabel).font(.caption).padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            Divider()
            if let originName, trimmed.isEmpty {
                HStack(spacing: 6) {
                    Text("Звідки:").foregroundStyle(.secondary)
                    Text(originName).padding(.horizontal, 8).padding(.vertical, 2)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    Spacer()
                }
                .font(.caption).padding(.horizontal, 20).padding(.vertical, 8)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if rows.isEmpty {
                        Text(emptyText).foregroundStyle(.secondary).padding(20)
                    }
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if let header = header(before: index) {
                            Text(header).font(.caption2).foregroundStyle(.secondary).textCase(.uppercase)
                                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 2)
                        }
                        rowView(row, selected: index == selection)
                            .contentShape(Rectangle())
                            .onTapGesture { selection = index; runSelected() }
                    }
                }
                .padding(8)
            }
            Divider()
            HStack(spacing: 14) {
                Circle().fill(.green).frame(width: 7, height: 7)
                Text("Локально · \(model.totalCount) джерел")
                Spacer()
                Text("↑↓ вибір"); Text("↵ відкрити"); Text("Esc закрити")
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.vertical, 9)
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.14)))
        .onAppear { focused = true }
        .onExitCommand(perform: onClose)
        .task(id: trimmed) { await search() }
    }

    private var emptyText: String {
        if let searchError { return searchError }
        if trimmed.isEmpty { return "Пам’ять ще порожня." }
        return searchedQuery == trimmed ? "Нічого не знайдено." : "Шукаю…"
    }

    private func header(before index: Int) -> String? {
        guard trimmed.isEmpty else { return index == 0 ? "Знайдено" : nil }
        switch rows[index] {
        case .reply: return "Для цього вікна"
        case .complete: return nil
        case .record:
            if index == 0 { return "Останнє в пам’яті" }
            if case .record = rows[index - 1] { return nil }
            return "Останнє в пам’яті"
        }
    }

    @ViewBuilder private func rowView(_ row: PaletteRow, selected: Bool) -> some View {
        let content: (symbol: String, title: String, subtitle: String) = {
            let off = autocomplete.enabled ? nil : "Підказки вимкнено. Увімкніть їх у меню tinyBrain."
            switch row {
            case .reply(let origin):
                return ("arrowshape.turn.up.left", "Відповісти в \(origin)",
                        off ?? "Чернетка з’явиться біля курсора. Tab вставляє.")
            case .complete:
                return ("pencil.line", "Продовжити мій текст", off ?? "Доповнення з місця курсора. Tab вставляє.")
            case .record(let record, let excerpt):
                return (record.kind.symbol, record.title,
                        excerpt.replacingOccurrences(of: "\n", with: " "))
            }
        }()
        HStack(spacing: 12) {
            Image(systemName: content.symbol).frame(width: 30, height: 30)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 1) {
                Text(content.title).fontWeight(.semibold).lineLimit(1)
                Text(content.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if selected { Text("↵").font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(selected ? AnyShapeStyle(.tint.opacity(0.25)) : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private func move(_ step: Int) {
        guard !rows.isEmpty else { return }
        selection = min(max(selection + step, 0), rows.count - 1)
    }

    private func runSelected() {
        guard rows.indices.contains(selection) else { return }
        let row = rows[selection]
        if case .record = row {} else if !autocomplete.enabled { return }
        onRun(row, query)
    }

    private func search() async {
        selection = 0
        let text = trimmed
        guard !text.isEmpty else { hits = []; searchedQuery = ""; searchError = nil; return }
        do {
            try await Task.sleep(for: .milliseconds(140))
            let found = try await model.panelSearch(text)
            try Task.checkCancellation()
            hits = found; searchedQuery = text; searchError = nil
        } catch is CancellationError {
            return
        } catch {
            hits = []; searchedQuery = text; searchError = "Пошук тимчасово недоступний"
        }
    }
}
