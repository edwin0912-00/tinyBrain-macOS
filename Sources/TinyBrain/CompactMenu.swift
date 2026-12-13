import AppKit
import SwiftUI

/// The status-item menu: state plus five rows. Search lives in the palette;
/// models, sync and access live in the library settings.
struct CompactMenu: View {
    @ObservedObject var model: BrainModel
    @ObservedObject private var autocomplete: AutocompleteController
    @ObservedObject private var screenMemory: ScreenMemoryController
    let onPalette: () -> Void
    let onSettings: () -> Void
    let onDismiss: () -> Void

    init(model: BrainModel, onPalette: @escaping () -> Void,
         onSettings: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.model = model
        autocomplete = model.autocomplete
        screenMemory = model.screenMemory
        self.onPalette = onPalette; self.onSettings = onSettings; self.onDismiss = onDismiss
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Circle().fill(autocomplete.enabled ? .green : .secondary).frame(width: 8, height: 8)
                Text(autocomplete.enabled ? "Працює" : "Підказки вимкнено").fontWeight(.semibold)
                Spacer()
                Text("\(model.totalCount) джерел").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            Divider().padding(.vertical, 3)
            button("Відкрити tinyBrain", symbol: "brain.head.profile", hint: PaletteController.hotKeyLabel) {
                onDismiss(); onPalette()
            }
            button(model.isCapturingScreenshot ? "Знімаю…" : "Знімок у пам’ять", symbol: "camera", hint: "через 3 с") {
                onDismiss(); model.manualScreenshot()
            }
            .disabled(model.isCapturingScreenshot)
            toggle("Підказки під час письма", symbol: "pencil.line", isOn: Binding(
                get: { autocomplete.enabled },
                set: { AXIsProcessTrusted() || !$0 ? autocomplete.setEnabled($0) : autocomplete.requestPermission() }
            ))
            toggle("Екранна пам’ять", symbol: "pause.circle", isOn: Binding(
                get: { screenMemory.isCapturing },
                set: { model.setContinuousCaptureEnabled($0) }
            ))
            Divider().padding(.vertical, 3)
            button("Налаштування…", symbol: "gearshape", hint: "") { onDismiss(); onSettings() }
            button("Завершити", symbol: "power", hint: "") {
                autocomplete.stop()
                NSApp.terminate(nil)
            }
        }
        .padding(8)
        .frame(width: 300)
    }

    private func button(_ title: String, symbol: String, hint: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 18)
                Text(title)
                Spacer()
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toggle(_ title: String, symbol: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 18)
            Text(title)
            Spacer()
            Toggle(title, isOn: isOn).toggleStyle(.switch).controlSize(.small).labelsHidden()
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
    }
}
