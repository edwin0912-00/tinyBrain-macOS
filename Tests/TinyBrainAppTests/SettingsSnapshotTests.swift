import AppKit
import CryptoKit
import SwiftUI
import XCTest
@testable import TinyBrain
import TinyBrainCore

/// Offscreen composition evidence only: never opens a window or reads user data.
@MainActor final class SettingsSnapshotTests: XCTestCase {
    func testOptInOffscreenSettingsAndMenu() throws {
        guard let output = ProcessInfo.processInfo.environment["TINYBRAIN_RENDER_UI"] else {
            throw XCTSkip("Opt-in offscreen synthetic UI rendering")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-ui-" + UUID().uuidString)
        let suite = "tinybrain-ui-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let key = SymmetricKey(size: .bits256)
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false,
                               encryptedObservationKeyProvider: { key })
        let fast = ModelChoice(channel: .codex, model: "synthetic-fast", title: "Швидка модель")
        let smart = ModelChoice(channel: .claude, model: "synthetic-smart", title: "Розумна модель")
        model.channelInventory = ModelChannelInventory(choices: [fast, smart], claudeStatus: "Synthetic only", codexStatus: "Synthetic only")
        model.selectFastRoute(fast.id); model.selectSmartRoute(smart.id)
        let destination = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for group in SettingsGroup.allCases {
                try snapshot(ConnectionsDetail(group: group).environmentObject(model), size: NSSize(width: 720, height: 780),
                             appearance: appearance, to: destination.appendingPathComponent("settings-\(group.rawValue)-\(name).png"))
            }
            try snapshot(MenuBarPanel(model: model), size: NSSize(width: 430, height: 650),
                         appearance: appearance, to: destination.appendingPathComponent("menu-\(name).png"))
            let backdrop = Color(nsColor: .windowBackgroundColor)
            try snapshot(CompactMenu(model: model, onPalette: {}, onSettings: {}, onDismiss: {}).background(backdrop),
                         size: NSSize(width: 300, height: 262),
                         appearance: appearance, to: destination.appendingPathComponent("compact-menu-\(name).png"))
            model.records = ["Голосова нотатка про tinyTV", "Знімок макета головної", "HANDOFF tinyTV"].enumerated().map {
                MemoryRecord(title: $1, body: "Синтетичний запис для знімка інтерфейсу.", kind: MemoryKind.allCases[$0 % 3],
                             sourcePath: "/synthetic/\($0)", sourceID: "\($0)", createdAt: Date(timeIntervalSince1970: 0),
                             updatedAt: Date(timeIntervalSince1970: TimeInterval(10 - $0)))
            }
            try snapshot(PaletteView(model: model, originName: "Telegram", onRun: { _, _ in }, onClose: {})
                            .padding(30).background(backdrop),
                         size: NSSize(width: 780, height: 500),
                         appearance: appearance, to: destination.appendingPathComponent("palette-\(name).png"))
            model.records = []
            let cards: [(String, NSView)] = [
                ("card-quick", AutocompleteController.overlayCardForSnapshot(
                    text: "вже вільний сьогодні ввечері?", source: "GPT-6-Luna", deep: false, failure: nil)),
                ("card-reply", AutocompleteController.overlayCardForSnapshot(
                    text: "Встигаю, скину в четвер ввечері. Зранку гляну ще раз і допишу, якщо щось зміниться.",
                    source: "Claude Opus", deep: true, failure: nil)),
                ("card-failure", AutocompleteController.overlayCardForSnapshot(
                    text: "Модель для відповідей (Fn×2) недоступна: Claude CLI потребує входу. Змініть її в tinyBrain → Помічник.",
                    source: "", deep: false, failure: true))
            ]
            for (file, card) in cards {
                let holder = NSView(frame: card.frame.insetBy(dx: -24, dy: -24).offsetBy(dx: 24, dy: 24))
                holder.wantsLayer = true
                card.setFrameOrigin(NSPoint(x: 24, y: 24)); holder.addSubview(card)
                try snapshot(AnyViewHost(view: holder).background(backdrop), size: holder.frame.size,
                             appearance: appearance, to: destination.appendingPathComponent("\(file)-\(name).png"))
            }
        }
        for group in SettingsGroup.allCases {
            try snapshot(ConnectionsDetail(group: group).environmentObject(model), size: NSSize(width: 500, height: 680),
                         appearance: .darkAqua, to: destination.appendingPathComponent("settings-\(group.rawValue)-narrow.png"))
        }
    }

    private func snapshot<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name, to url: URL) throws {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: appearance)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertNil(host.window, "Snapshots must not create a window")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}

private struct AnyViewHost: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
