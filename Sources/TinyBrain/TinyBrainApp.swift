import SwiftUI
import AppKit

@main struct TinyBrainApp: App {
    @StateObject private var model = BrainModel()
    @StateObject private var panel = MenuPanelController()
    var body: some Scene {
        // A Window scene terminates the app on close; a keyed group keeps the status item alive.
        WindowGroup("tinyBrain",id:"library",for:String.self) { _ in
            LibraryHost(model:model,panel:panel)
                .environment(\.locale,Locale(identifier:"uk_UA"))
                .frame(minWidth:1000,minHeight:650)
        } defaultValue: { "library" }
        .defaultSize(width:1220,height:810)
        .commands {
            CommandGroup(replacing:.newItem) { Button("Імпортувати…") { model.importFiles() }.keyboardShortcut("i") }
            CommandGroup(after:.newItem) {
                Button("Синхронізувати tinyVoice") { model.syncTinyVoice() }
                    .keyboardShortcut("r")
                    .disabled(model.isImporting || !model.tinyVoiceAvailable)
            }
            CommandGroup(after:.toolbar) {
                Button("Панель керування") { panel.toggle() }
                    .keyboardShortcut("p",modifiers:[.command,.shift])
            }
        }
    }
}
