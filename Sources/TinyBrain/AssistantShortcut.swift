import AppKit
import SwiftUI
import TinyBrainCore

struct AssistantShortcut: Codable, Equatable {
    let keyCode: Int64
    let modifiers: UInt64
    let label: String

    static let storageKey = "assistant.shortcut.v1"
    static let fn = AssistantShortcut(keyCode: 63, modifiers: 0, label: "Fn / Globe")
    static let presets = [fn,
        AssistantShortcut(keyCode: 61, modifiers: 0, label: "Right Option"),
        AssistantShortcut(keyCode: 62, modifiers: 0, label: "Right Control"),
        AssistantShortcut(keyCode: 80, modifiers: 0, label: "F19")]
    static let modifierFlags: [Int64: CGEventFlags] = [63: .maskSecondaryFn,
        56: .maskShift, 60: .maskShift, 59: .maskControl, 62: .maskControl,
        58: .maskAlternate, 61: .maskAlternate, 55: .maskCommand, 54: .maskCommand]
    static let functionKeys: Set<Int64> = [122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90]
    static let typingKeys = Set<Int64>(0...50).subtracting([36,48])

    static func load(from preferences: UserDefaults = .standard) -> Self {
        guard let data = preferences.data(forKey: storageKey),
              let value = try? JSONDecoder().decode(Self.self, from: data), value.isSafe else { return .fn }
        return value
    }

    func save(to preferences: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { preferences.set(data, forKey: Self.storageKey) }
    }

    var isSafe: Bool {
        guard ![48,53,36,76].contains(keyCode), Self.normalized(CGEventFlags(rawValue:modifiers)).rawValue == modifiers else { return false }
        if Self.modifierFlags[keyCode] != nil { return modifiers == 0 }
        return Self.typingKeys.contains(keyCode) || Self.functionKeys.contains(keyCode) || !CGEventFlags(rawValue:modifiers).intersection([.maskCommand,.maskControl,.maskAlternate]).isEmpty
    }

    var interceptsTyping: Bool { modifiers == 0 && Self.typingKeys.contains(keyCode) }

    static func normalized(_ flags: CGEventFlags) -> CGEventFlags {
        flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
    }

    static func capture(type: CGEventType, keyCode: Int64, flags: CGEventFlags, keyLabel:String? = nil) -> Self? {
        guard ![48,53,36,76].contains(keyCode) else { return nil }
        if type == .flagsChanged || type == .keyDown, let mask = modifierFlags[keyCode], flags.contains(mask),
           normalized(flags).subtracting(mask).isEmpty {
            let labels: [Int64: String] = [63:"Fn / Globe",56:"Left Shift",60:"Right Shift",
                59:"Left Control",62:"Right Control",58:"Left Option",61:"Right Option",55:"Left Command",54:"Right Command"]
            return Self(keyCode: keyCode, modifiers: 0, label: labels[keyCode]!)
        }
        guard type == .keyDown else { return nil }
        if keyCode == 63 { return .fn }
        let modifiers = normalized(flags)
        guard typingKeys.contains(keyCode) || functionKeys.contains(keyCode) || !modifiers.intersection([.maskCommand,.maskControl,.maskAlternate]).isEmpty else { return nil }
        let symbols = (modifiers.contains(.maskControl) ? "⌃" : "") + (modifiers.contains(.maskAlternate) ? "⌥" : "") + (modifiers.contains(.maskShift) ? "⇧" : "") + (modifiers.contains(.maskCommand) ? "⌘" : "")
        let functionOrder: [Int64] = [122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90]
        let visibleKey = keyLabel.flatMap { $0.count == 1 && !$0.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) ? $0.uppercased() : nil }
        let name = keyCode == 49 ? "Space" : (functionOrder.firstIndex(of:keyCode).map { "F\($0+1)" } ?? visibleKey ?? "Key \(keyCode)")
        return Self(keyCode:keyCode,modifiers:modifiers.rawValue,label:symbols+name)
    }

    func conflictsWithTinyVoice(preferences: UserDefaults? = UserDefaults(suiteName:"com.aed.whisper")) -> Bool {
        guard let preferences else { return false }
        let key = preferences.string(forKey:"trigger.key") ?? "fn"
        let voiceCode: Int64? = ["fn":63,"right_option":61,"right_control":62,"right_command":54,"f19":80][key]
            ?? (key == "custom" ? Int64(preferences.integer(forKey:"trigger.custom.keyCode")) : nil)
        return modifiers == 0 && voiceCode == keyCode
    }
}

struct AssistantShortcutGesture {
    enum Event: Equatable { case pressed, released(AssistantAction?), rejected }
    private var gesture = FnGesture()
    private var held = false
    private var downTime:TimeInterval = 0
    mutating func cancel() { held = false; gesture.cancel() }
    mutating func flush(at time: TimeInterval) -> AssistantAction? { gesture.flush(at:time) }

    mutating func observe(type: CGEventType, keyCode: Int64, flags: CGEventFlags,
                          at time: TimeInterval, binding: AssistantShortcut) -> Event? {
        guard keyCode == binding.keyCode else {
            if type == .keyDown { cancel() }
            return nil
        }
        let down: Bool
        switch type {
        case .keyDown: down = true
        case .keyUp: down = false
        case .flagsChanged:
            guard let mask = AssistantShortcut.modifierFlags[keyCode] else { return nil }
            down = flags.contains(mask)
        default: return nil
        }
        if down {
            let ownMask = AssistantShortcut.modifierFlags[keyCode] ?? []
            guard AssistantShortcut.normalized(flags).subtracting(ownMask).rawValue == binding.modifiers else { cancel(); return .rejected }
            guard !held else { return .pressed }
            held = true; downTime=time; gesture.press(at:time); return .pressed
        }
        guard held else { return nil }
        let ownMask = AssistantShortcut.modifierFlags[keyCode] ?? []
        guard AssistantShortcut.normalized(flags).subtracting(ownMask).subtracting(CGEventFlags(rawValue:binding.modifiers)).isEmpty else { cancel(); return .rejected }
        guard time.isFinite, downTime.isFinite,
              time >= downTime, time < downTime + 0.3 else { cancel(); return .rejected }
        held = false
        return .released(gesture.release(at:time))
    }
}

struct AssistantShortcutControls: View {
    @ObservedObject var controller: AutocompleteController
    var compact = false
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text("Клавіша помічника").font(.callout.bold())
                Menu(controller.shortcut.label) {
                    ForEach(AssistantShortcut.presets,id:\.keyCode) { shortcut in
                        Button(shortcut.label) { controller.assignShortcut(shortcut) }
                    }
                }
                .disabled(controller.isLearningShortcut || controller.isCheckingShortcut)
            }
            if compact {
                VStack(spacing: 6) {
                    LabeledContent("1 натискання", value: "Доповнити текст")
                    LabeledContent("2 натискання", value: "Відповісти з контексту")
                    LabeledContent("Tab / Shift-Tab", value: "Слово / вся підказка")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            HStack {
                Button(controller.isLearningShortcut ? "Натисніть клавішу…" : (compact ? "Призначити свою" : "Призначити свою…")) { controller.beginShortcutCheck(learning:true) }
                    .disabled(controller.isLearningShortcut || controller.isCheckingShortcut)
                Button(compact ? "Перевірити" : "Перевірити клавішу") { controller.beginShortcutCheck(learning:false) }
                    .disabled(controller.isLearningShortcut || controller.isCheckingShortcut)
            }
            if !compact {
                Text("Один тап — доповнення; два — відповідь. Можна обрати одну літеру, пробіл, модифікатор, F-клавішу або комбінацію. Esc скасовує перевірку.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if controller.shortcut.interceptsTyping {
                Text("\(controller.shortcut.label) працює без комбінації. Поки помічник обробляє її, ця клавіша не друкується. Щоб повернути звичайний друк, оберіть Fn.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !controller.shortcutDiagnostic.isEmpty {
                Text(controller.shortcutDiagnostic).font(.caption).textSelection(.enabled)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            if !controller.inputDiagnostics.isEmpty {
                if compact {
                    DisclosureGroup("Діагностика клавіші") {
                        Text(controller.inputDiagnostics).font(.caption).textSelection(.enabled)
                    }
                    .font(.caption)
                } else {
                    Text(controller.inputDiagnostics).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .accessibilityIdentifier("assistant.shortcutControls")
    }
}
