import AppKit
import Combine
import SwiftUI

/// One native status item and one panel; the toolbar and keyboard use its same action.
@MainActor final class MenuPanelController: NSObject, ObservableObject, NSPopoverDelegate {
    private var item:NSStatusItem?
    private let popover = NSPopover()
    private var showLibrary:(() -> Void)?
    let palette = PaletteController()

    func attach(model:BrainModel,showLibrary:@escaping () -> Void) {
        self.showLibrary = showLibrary
        guard item == nil else { return }
        palette.attach(model:model,showLibrary:showLibrary)
        let statusItem = NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        statusItem.autosaveName = "tinyBrain.control-panel"
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName:"brain.head.profile",accessibilityDescription:"tinyBrain")
            button.image?.isTemplate = true
            button.toolTip = "tinyBrain — меню · \(PaletteController.hotKeyLabel) відкриває палітру"
            button.setAccessibilityLabel("tinyBrain — панель керування")
            button.target = self; button.action = #selector(togglePanel(_:))
        }
        item = statusItem
        popover.behavior = .transient
        popover.delegate = self
        let host = NSHostingController(rootView:
            CompactMenu(model:model,onPalette:{ [weak self] in self?.palette.show() },onSettings:{ [weak self] in
                model.navigate(to:.connections)
                self?.showLibrary?()
            },onDismiss:{ [weak self] in self?.popover.performClose(nil) })
        )
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
    }

    func toggle() { togglePanel(nil) }

    @objc private func togglePanel(_ sender:Any?) {
        if popover.isShown { popover.performClose(sender); return }
        guard let button = item?.button else { return }
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSApp.activate(ignoringOtherApps:true)
        popover.show(relativeTo:button.bounds,of:button,preferredEdge:.minY)
    }

    func popoverDidShow(_ notification:Notification) {
        popover.contentViewController?.view.window?.title = "tinyBrain — панель керування"
        popover.contentViewController?.view.window?.makeKey()
    }
}

struct LibraryHost: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model:BrainModel
    @ObservedObject var panel:MenuPanelController
    var body:some View {
        BrainView().environmentObject(model).environmentObject(panel)
            .onAppear {
                panel.attach(model:model) {
                    openWindow(id:"library",value:"library")
                    NSApp.activate(ignoringOtherApps:true)
                }
            }
    }
}
