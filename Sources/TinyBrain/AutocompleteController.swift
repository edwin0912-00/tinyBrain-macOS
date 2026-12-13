import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import OSLog
import TinyBrainCore

@MainActor
final class AutocompleteController: ObservableObject {
    @Published var enabled = false
    @Published var automaticEnabled = false
    @Published private(set) var automaticPreviewState: AutomaticPreviewState = .idle
    @Published var status = "Автодоповнення вимкнено"
    @Published var appName = ""
    @Published var lastSuggestion = ""
    @Published private(set) var lastExplicitPreviewTiming = ""
    @Published private(set) var shortcutFeedbackVisible=false
    @Published private(set) var inputDiagnostics=""
    private var keyboardEventsSeen=0
    private var fieldChangesSeen=0
    private var lastAutomaticFailure=""
    private var inputObserver:AXObserver?
    private var observedInput:AXUIElement?
    private var observedInputPID:pid_t=0
    private static let editableRoles=["AXTextField","AXTextArea","AXComboBox","AXSearchField"]
    private static let inputTargetLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.local.tinybrain",
        category: "InputTarget"
    )
    private var shortcutFeedbackTask:Task<Void,Never>?

    var propose: ((String, String) async -> CompletionSuggestion?)?
    var automaticPropose: ((String, String, AutomaticTargetContext) async -> CompletionSuggestion?)?
    var explicitLocalPropose: ((String, String, AutomaticTargetContext) async -> CompletionSuggestion?)?
    var explicitExternalPropose: ((String, String, AutomaticTargetContext) async -> CompletionSuggestion?)?
    var automaticExternalPropose: ((String, String, AutomaticTargetContext) async -> CompletionSuggestion?)?
    var reply: ((String, String, AutomaticTargetContext) async -> CompletionSuggestion?)?
    var repeatExplicitCompletionAfterTyping = true
    var tinyVoiceBusy: () -> Bool = { false }
    private var armed=false
    private var armedElement:AXUIElement?
    @Published private(set) var shortcut:AssistantShortcut
    private let shortcutPreferences:UserDefaults
    @Published private(set) var shortcutDiagnostic = ""
    @Published private(set) var isLearningShortcut = false
    @Published private(set) var isCheckingShortcut = false
    private var gesture=AssistantShortcutGesture()
    private var gestureTask:Task<Void,Never>?
    private var shortcutCheckTask:Task<Void,Never>?
    private var shortcutCheckMonitor:Any?
    private var editorShortcutMonitor:Any?
    private var diagnosticGesture=AssistantShortcutGesture()
    private var pendingLearnedModifier:AssistantShortcut?

    struct Snapshot {
        let element: AXUIElement
        let pid: pid_t
        let bundleID: String
        let windowID: UInt32
        let windowTitle: String
        let browserURL: URL?
        let isPrivateWindow: Bool?
        let privateWindowKnown: Bool?
        let selection: CFRange
        let fullValue: String
        let prefix: String
        let after: String
        let caretRect: CGRect
        var targetSnapshotForTesting: TargetSnapshot? = nil
    }

    private struct ActiveSuggestion {
        var value: CompletionSuggestion
        var remaining: String
        let sourceSnapshot: Snapshot
        var snapshot: Snapshot
        var isReply=false
        var isAutomatic=false
    }

    enum AutomaticSuggestionResult: Sendable {
        case local(CompletionSuggestion?, finishedAt: TimeInterval)
        case external(CompletionSuggestion?, finishedAt: TimeInterval)
        case localGraceExpired
    }

    typealias AutomaticSuggestionProposer = (String, String, AutomaticTargetContext) async -> CompletionSuggestion?

    static func localProposerForRequest(
        explicit: Bool,
        explicitLocalPropose: AutomaticSuggestionProposer?,
        automaticPropose: AutomaticSuggestionProposer?
    ) -> AutomaticSuggestionProposer? {
        if explicit, let explicitLocalPropose { return explicitLocalPropose }
        return automaticPropose
    }

    static func automaticSuggestionResults(
        local: (() async -> CompletionSuggestion?)?,
        external: (() async -> CompletionSuggestion?)?,
        localGraceDeadline: TimeInterval
    ) -> AsyncStream<AutomaticSuggestionResult> {
        AsyncStream { continuation in
            let producer = Task { @MainActor in
                await withTaskGroup(of: AutomaticSuggestionResult.self) { group in
                    var localFinished = local == nil
                    var graceScheduled = false
                    if let local {
                        group.addTask {
                            let suggestion = await local()
                            return .local(suggestion, finishedAt: ProcessInfo.processInfo.systemUptime)
                        }
                    }
                    if let external {
                        group.addTask {
                            let suggestion = await external()
                            return .external(suggestion, finishedAt: ProcessInfo.processInfo.systemUptime)
                        }
                    }

                    while let result = await group.next() {
                        continuation.yield(result)
                        switch result {
                        case .local:
                            localFinished = true
                        case .external(let suggestion, let finishedAt):
                            guard !localFinished, !graceScheduled,
                                  let suggestion, !suggestion.text.isEmpty else { continue }
                            graceScheduled = true
                            let remaining = max(0, localGraceDeadline - finishedAt)
                            let grace = Duration.milliseconds(Int64((remaining * 1_000).rounded()))
                            group.addTask {
                                try? await Task.sleep(for: grace)
                                return .localGraceExpired
                            }
                        case .localGraceExpired:
                            guard !localFinished else { continue }
                            group.cancelAll()
                            return
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }

    private static let injectionTag: Int64 = 0x5442_524E // "TBRN"
    private static let excludedBundleFragments = [
        "tinybrain", "tinyvoice", "com.aed.whisper", "1password", "agilebits", "bitwarden",
        "lastpass", "dashlane", "keychainaccess", "com.apple.passwords",
        "com.apple.terminal", "iterm", "warp", "wezterm", "alacritty"
    ]

    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var clickMonitor: Any?
    private var localClickMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private var focusTimer: Timer?
    private var refreshTask: Task<Void, Never>?
    private var automaticTask: Task<Void, Never>?
    private var requestTask: Task<Void, Never>?
    private var insertionTask: Task<Void, Never>?
    private var requestID = 0
    private var automaticRequestPending = false
    private var pendingSnapshot: Snapshot?
    // Nil in production; fixtures can avoid live Accessibility and session-flag reads.
    var focusedSnapshotReaderForTesting: (() -> Snapshot?)?
    var eventFlagsForTesting: CGEventFlags?
    private var active: ActiveSuggestion?
    private lazy var overlay = SuggestionOverlay()

    init(preferences:UserDefaults = .standard) {
        shortcutPreferences=preferences
        shortcut=AssistantShortcut.load(from:preferences)
        editorShortcutMonitor=NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.keyUp,.flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.routeLocalShortcut(event)
        }
    }

    deinit {
        if let editorShortcutMonitor { NSEvent.removeMonitor(editorShortcutMonitor) }
    }

    func routeLocalShortcut(_ event:NSEvent, responder:NSResponder? = nil) -> NSEvent? {
        if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.injectionTag { return event }
        guard !isLearningShortcut, !isCheckingShortcut else { return event }
        let responder=responder ?? (event.window ?? NSApp.keyWindow)?.firstResponder
        if let editor=responder as? AssistantTextView {
            if event.type == .keyDown, Int64(event.keyCode) != editor.shortcutBinding().keyCode { editor.cancelGesture() }
            return editor.handleShortcut(with:event) ? nil : event
        }
        if let editor=responder as? WritingInlineTextView {
            if event.type == .keyDown, Int64(event.keyCode) != editor.shortcutBinding().keyCode { editor.cancelGesture() }
            return editor.handleShortcut(with:event) ? nil : event
        }
        return event
    }

    static func shouldResume(savedEnabled: Bool, trusted: Bool, enabled: Bool) -> Bool {
        savedEnabled && trusted && !enabled
    }

    static let localPreparingStatus = "Готую локальну підказку…"
    static let onlinePreparingStatus = "Готую онлайн підказку…"

    static func finalNoSuggestionStatus(currentStatus: String, explicit: Bool) -> String {
        guard currentStatus == localPreparingStatus || currentStatus == onlinePreparingStatus else {
            return currentStatus
        }
        return explicit ? "Немає підказки" : "Немає автоматичної підказки"
    }

    static func statusAfterLocalMiss(currentStatus: String) -> String {
        currentStatus == localPreparingStatus ? onlinePreparingStatus : currentStatus
    }

    static func shouldPresentPreviewOverlay(environment: [String: String]) -> Bool {
        environment["TINYBRAIN_HEADLESS_TESTS"] != "1"
    }

    static func shouldBufferOnlinePreview(localFinished: Bool, withinLocalGrace: Bool) -> Bool {
        !localFinished && withinLocalGrace
    }

    static func isLocalPreviewWithinGrace(finishedAt: TimeInterval, deadline: TimeInterval) -> Bool {
        finishedAt < deadline
    }

    static func constrainedPreviewFrame(_ preferred:CGRect, visibleFrame:CGRect) -> CGRect {
        let bounds=visibleFrame.insetBy(dx:6,dy:6)
        guard bounds.width > 0, bounds.height > 0 else { return preferred }
        var frame=preferred
        frame.size.width=min(frame.width,bounds.width)
        frame.size.height=min(frame.height,bounds.height)
        frame.origin.x=min(max(frame.minX,bounds.minX),bounds.maxX-frame.width)
        frame.origin.y=min(max(frame.minY,bounds.minY),bounds.maxY-frame.height)
        return frame
    }

    func showShortcutFeedback(_ message:String, failure:Bool, at caret:CGRect? = nil) {
        shortcutFeedbackTask?.cancel()
        status=message
        shortcutFeedbackVisible=true
        let anchor=caret ?? CGRect(origin:NSEvent.mouseLocation,size:CGSize(width:1,height:18))
        overlay.show(message,source:"tinyBrain",at:anchor,mode:.status(isFailure:failure))
        if failure { logLatency(outcome: "failed", source: message, characters: 0) }
        if failure {
            shortcutFeedbackTask=Task { @MainActor [weak self] in
                try? await Task.sleep(for:.seconds(6))
                guard !Task.isCancelled, let self, self.active == nil else { return }
                self.shortcutFeedbackVisible=false; self.overlay.hide()
            }
        }
    }

    private func clearShortcutFeedback() {
        shortcutFeedbackTask?.cancel(); shortcutFeedbackTask=nil; shortcutFeedbackVisible=false
    }

    private func reportShortcutFailure(_ message:String) {
        status=message
        gestureTask?.cancel()
        gestureTask=Task { @MainActor [weak self] in self?.showShortcutFeedback(message,failure:true) }
    }

    func refreshPermissionState() {
        let trusted = AXIsProcessTrusted()
        if enabled && !trusted {
            stop()
            status = "Потрібен доступ Accessibility"
        } else if Self.shouldResume(
            savedEnabled: UserDefaults.standard.bool(forKey: "systemAutocompleteEnabled"),
            trusted: trusted, enabled: enabled
        ) {
            setEnabled(true)
        }
    }

    func setEnabled(_ value: Bool) {
        UserDefaults.standard.set(value,forKey:"systemAutocompleteEnabled")
        guard value else {
            stop()
            return
        }
        guard AXIsProcessTrusted() else {
            enabled = false
            status = "Потрібен доступ Accessibility"
            if automaticEnabled { automaticPreviewState = .blocked }
            return
        }
        enabled = true
        status = "Готово: \(shortcut.label) — підказки, \(shortcut.label)×2 — відповідь"
        installEventTap()
        if tap == nil {
            enabled = false
            status = "Не вдалося запустити клавіатурний монітор"
            if automaticEnabled { automaticPreviewState = .blocked }
            return
        }
        installClickMonitor()
        installFocusObservers()
        if automaticEnabled { automaticPreviewState = .idle }
    }

    func setAutomaticEnabled(_ value: Bool) {
        automaticEnabled = value
        if !value { stopInputObservation() }
        guard !value else {
            if !enabled { automaticPreviewState = .blocked }
            return
        }
        if automaticTask != nil || automaticRequestPending || active?.isAutomatic == true {
            invalidateSuggestion(keepStatus: true)
        }
        automaticPreviewState = .idle
    }

    func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) {
            if UserDefaults.standard.bool(forKey: "systemAutocompleteEnabled") {
                setEnabled(true)
            } else {
                status = "Accessibility дозволено. Увімкніть системні підказки."
            }
        } else {
            status = "Додайте \(Bundle.main.bundleURL.lastPathComponent) кнопкою «+» у Accessibility та увімкніть доступ."
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func revealAppForPermission() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func assignShortcut(_ value: AssistantShortcut) {
        guard value.isSafe else { shortcutDiagnostic = "Tab, Esc і Enter зарезервовані; ця клавіша не підтримується."; return }
        guard !value.conflictsWithTinyVoice() else {
            shortcutDiagnostic = "\(value.label) зайнята tinyVoice. Оберіть іншу клавішу."; return
        }
        shortcut = value; value.save(to:shortcutPreferences); gesture.cancel(); gestureTask?.cancel()
        invalidateSuggestion(keepStatus:true)
        shortcutDiagnostic = "Збережено: \(value.label). Один тап — доповнення; два — відповідь."
    }

    func beginShortcutCheck(learning: Bool) {
        finishShortcutCheck()
        gesture.cancel(); gestureTask?.cancel(); invalidateSuggestion(keepStatus:true)
        diagnosticGesture.cancel()
        pendingLearnedModifier=nil
        if AXIsProcessTrusted() { installEventTap() }
        isLearningShortcut = learning; isCheckingShortcut = !learning
        let monitorReady = tap.map { CGEvent.tapIsEnabled(tap:$0) } ?? false
        shortcutDiagnostic = monitorReady
            ? "Системний монітор активний. Натисніть і відпустіть \(learning ? "потрібну клавішу" : shortcut.label) (до 15 с)."
            : "Системний монітор недоступний. Перевіряю лише події у вікні tinyBrain; потрібен Accessibility."
        // AppKit also delivers session-injected events which bypass a HID tap.
        // Name the local source explicitly; it does not prove delivery in another app.
        shortcutCheckMonitor = NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.keyUp,.flagsChanged]) { [weak self] event in
            guard let self else { return event }
            let type:CGEventType = event.type == .flagsChanged ? .flagsChanged : (event.type == .keyUp ? .keyUp : .keyDown)
            let consumed = self.observeShortcutCheck(type:type,keyCode:Int64(event.keyCode),
                flags:CGEventFlags(rawValue:UInt64(event.modifierFlags.rawValue)),source:"Вікно tinyBrain (AppKit)",keyLabel:event.charactersIgnoringModifiers,eventTime:event.timestamp)
            return consumed ? nil : event
        }
        shortcutCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for:.seconds(15))
            guard !Task.isCancelled, let self else { return }
            if self.isLearningShortcut || self.isCheckingShortcut {
                self.shortcutDiagnostic += "\nПеревірку завершено без розпізнаного тапу. Якщо Fn не видно, призначте Right Option або F-клавішу."
                self.finishShortcutCheck()
            }
        }
    }

    func finishShortcutCheck() {
        isLearningShortcut = false; isCheckingShortcut = false
        shortcutCheckTask?.cancel(); shortcutCheckTask = nil
        if let shortcutCheckMonitor { NSEvent.removeMonitor(shortcutCheckMonitor) }
        shortcutCheckMonitor = nil
        pendingLearnedModifier=nil
    }

    @discardableResult
    func observeShortcutCheck(type:CGEventType,keyCode:Int64,flags:CGEventFlags,source:String,keyLabel:String? = nil,eventTime:TimeInterval? = nil) -> Bool {
        guard isLearningShortcut || isCheckingShortcut else { return false }
        if type == .keyDown, keyCode == 53 {
            shortcutDiagnostic = "Перевірку скасовано."; finishShortcutCheck(); return true
        }
        if isLearningShortcut {
            if let pending=pendingLearnedModifier, keyCode == pending.keyCode,
               type == .keyUp || (type == .flagsChanged && !(AssistantShortcut.modifierFlags[keyCode].map { flags.contains($0) } ?? false)) {
                assignShortcut(pending); shortcutDiagnostic += " Джерело: \(source). Код: \(keyCode)."
                finishShortcutCheck()
            } else if let value = AssistantShortcut.capture(type:type,keyCode:keyCode,flags:flags,keyLabel:keyLabel) {
                if AssistantShortcut.modifierFlags[keyCode] != nil {
                    pendingLearnedModifier=value
                    shortcutDiagnostic="\(source): \(value.label) натиснута. Відпустіть для окремої клавіші або додайте клавішу для комбінації."
                } else {
                    assignShortcut(value); shortcutDiagnostic += " Джерело: \(source). Код: \(keyCode)."
                    finishShortcutCheck()
                }
            } else if type == .keyDown {
                pendingLearnedModifier=nil
                shortcutDiagnostic = "\(source) побачив код \(keyCode). Ця клавіша зарезервована або не підтримується. Літери й пробіл можна призначати без комбінації."
                return false
            } else {
                return false
            }
        } else {
            guard let observed = diagnosticGesture.observe(type:type,keyCode:keyCode,flags:flags,
                at:eventTime ?? ProcessInfo.processInfo.systemUptime,binding:shortcut) else {
                if type != .keyUp { shortcutDiagnostic = "\(source): код \(keyCode), flags \(flags.rawValue). Очікую \(shortcut.label) (код \(shortcut.keyCode))." }
                return keyCode == shortcut.keyCode
            }
            switch observed {
            case .rejected:
                shortcutDiagnostic = "\(source): подія отримана, але клавіша утримувалась ≥0,3 с або натиснута з іншими модифікаторами. Спробуйте короткий тап."
                finishShortcutCheck()
            case .pressed: shortcutDiagnostic = "\(source): \(shortcut.label) натиснута. Код \(keyCode); \(type == .flagsChanged ? "flagsChanged" : "keyDown")."
            case .released:
                shortcutDiagnostic = "\(source): \(shortcut.label) натиснута й відпущена. Подія доходить до tinyBrain; перевірка не запускає модель."
                finishShortcutCheck()
            }
        }
        return true
    }

    func stop() {
        finishShortcutCheck()
        enabled = false
        armed=false; gesture.cancel(); gestureTask?.cancel()
        refreshTask?.cancel()
        automaticTask?.cancel()
        requestTask?.cancel()
        refreshTask = nil
        automaticTask = nil
        requestTask = nil
        invalidateSuggestion()
        automaticPreviewState = automaticEnabled ? .blocked : .idle

        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        focusTimer?.invalidate()
        stopInputObservation()
        tap = nil
        tapSource = nil
        clickMonitor = nil
        localClickMonitor = nil
        activationObserver = nil
        focusTimer = nil
        appName = ""
        status = "Автодоповнення вимкнено"
    }

    private func installEventTap() {
        guard tap == nil else { return }
        let mask = CGEventMask(
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)
        )
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let controller = Unmanaged<AutocompleteController>.fromOpaque(context).takeUnretainedValue()
            let consumed = MainActor.assumeIsolated {
                controller.dispatchEvent(type:type,event:event) { type,event in controller.handleEvent(type:type,event:event) }
            }
            return consumed ? nil : Unmanaged.passUnretained(event)
        }
        func createTap(at location:CGEventTapLocation) -> CFMachPort? { CGEvent.tapCreate(
            tap: location,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) }
        // Hardware Fn/Globe uses the same HID-first route as tinyVoice.
        // Keep the session stream only as a fallback when HID installation fails.
        tap = createTap(at:.cghidEventTap) ?? createTap(at:.cgSessionEventTap)
        guard let tap else { return }
        tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let tapSource { CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func dispatchEvent(type:CGEventType,event:CGEvent,handler:@escaping(CGEventType,CGEvent)->Bool) -> Bool {
        if event.getIntegerValueField(.eventSourceUserData) == Self.injectionTag { return false }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap:tap,enable:true) }
            return false
        }
        guard let copied=event.copy() else { return false }
        keyboardEventsSeen += 1
        let key=event.getIntegerValueField(.keyboardEventKeycode)
        let target=pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))
        let originalPID=target > 0 ? target : (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        let consumed:Bool
        if isLearningShortcut {
            consumed=originalPID == getpid() && type == .keyDown
                && (key == 53 || AssistantShortcut.capture(type:type,keyCode:key,flags:event.flags) != nil)
        } else if isCheckingShortcut {
            consumed=key == shortcut.keyCode && AssistantShortcut.modifierFlags[key] == nil
        } else if !enabled {
            consumed=false
        } else if key == 48 {
            consumed=active != nil && event.flags.intersection([.maskCommand,.maskControl,.maskAlternate,.maskSecondaryFn]).isEmpty
        } else if key == 53 {
            consumed=active != nil || requestTask != nil || automaticTask != nil || armed || shortcutFeedbackVisible
        } else {
            consumed=key == shortcut.keyCode && AssistantShortcut.modifierFlags[key] == nil
        }
        // Never call AX, model/UI work or cross-process window APIs inside the raw tap.
        // The target app may itself be waiting for this callback to return.
        DispatchQueue.main.async {
            let handled=handler(type,copied)
            if consumed, !handled, originalPID > 0 {
                copied.setIntegerValueField(.eventSourceUserData,value:Self.injectionTag)
                copied.postToPid(originalPID)
            }
        }
        return consumed
    }

    private func installClickMonitor() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if clickMonitor == nil {
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
                Task { @MainActor in self?.armed=false; self?.invalidateSuggestion() }
            }
        }
        if localClickMonitor == nil {
            localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                self?.armed=false; self?.invalidateSuggestion()
                return event
            }
        }
    }

    private func installFocusObservers() {
        if activationObserver == nil {
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.stopInputObservation(); self?.armed=false; self?.gesture.cancel(); self?.gestureTask?.cancel(); self?.invalidateSuggestion() }
            }
        }
        if focusTimer == nil {
            let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshInputObservation(); self?.clearIfFocusChanged() }
            }
            RunLoop.main.add(timer, forMode: .common)
            focusTimer = timer
        }
    }

    private func stopInputObservation() {
        if let inputObserver { CFRunLoopRemoveSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(inputObserver),.commonModes) }
        inputObserver=nil; observedInput=nil; observedInputPID=0
    }

    private func refreshInputObservation() {
        guard enabled, automaticEnabled, AXIsProcessTrusted(),
              let app=NSWorkspace.shared.frontmostApplication,
              let id=app.bundleIdentifier, app.processIdentifier != getpid() else { stopInputObservation(); return }
        let summary="\(app.localizedName ?? id) · \(id) · подій за сеанс: клавіатура \(keyboardEventsSeen), зміни поля \(fieldChangesSeen)"
            + (lastAutomaticFailure.isEmpty ? "" : " · Остання відмова: "+lastAutomaticFailure)
        guard TargetAllowlistConfig.load(from:.standard).isAllowed(bundleID:id,appName:app.localizedName ?? id) == .allowed else {
            stopInputObservation(); inputDiagnostics=summary+" · програма не дозволена"; return
        }
        guard let field=Self.focusedUIElement(timeout:0.1) else {
            stopInputObservation(); inputDiagnostics=summary+" · фокус недоступний"; return
        }
        var fieldPID:pid_t=0
        guard AXUIElementGetPid(field,&fieldPID) == .success, fieldPID == app.processIdentifier else {
            stopInputObservation(); inputDiagnostics=summary+" · фокус не належить передній програмі"; return
        }
        let role:String=Self.attribute(field,kAXRoleAttribute) ?? "невідома роль"
        guard Self.editableRoles.contains(role),
              (Self.attribute(field,kAXSubroleAttribute) as String?) != "AXSecureTextField",
              !Self.looksCredentialRelated(field) else {
            stopInputObservation(); inputDiagnostics=summary+" · \(role): не звичайне текстове поле"; return
        }
        inputDiagnostics=summary+" · \(role) · "+status
        if observedInputPID == app.processIdentifier, let observedInput, CFEqual(observedInput,field) { return }
        stopInputObservation()
        var observer:AXObserver?
        let callback:AXObserverCallback={ _,field,_,context in
            guard let context else { return }
            let controller=Unmanaged<AutocompleteController>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { [weak controller] in
                guard let controller, let expected=controller.observedInput,
                      CFEqual(expected,field),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == controller.observedInputPID else { return }
                controller.observedInputChanged()
            }
        }
        guard AXObserverCreate(app.processIdentifier,callback,&observer) == .success, let observer else {
            inputDiagnostics=summary+" · не вдалося підключити AX-спостерігач"; return
        }
        let context=Unmanaged.passUnretained(self).toOpaque()
        let results=[kAXValueChangedNotification,kAXSelectedTextChangedNotification].map {
            AXObserverAddNotification(observer,field,$0 as CFString,context)
        }
        guard results.contains(.success) else {
            inputDiagnostics=summary+" · поле не підтримує AX-події змін"; return
        }
        inputObserver=observer; observedInput=field; observedInputPID=app.processIdentifier
        CFRunLoopAddSource(CFRunLoopGetMain(),AXObserverGetRunLoopSource(observer),.commonModes)
        if !isLearningShortcut, !isCheckingShortcut { scheduleAutomaticPreview() }
    }

    func observedInputChanged() {
        guard enabled, automaticEnabled, !isLearningShortcut, !isCheckingShortcut else { return }
        fieldChangesSeen += 1
        if let expected = active?.snapshot ?? pendingSnapshot,
           let current = focusedSnapshot(), sameContext(expected, current) {
            if active == nil && pendingSnapshot != nil {
                Self.inputTargetLogger.info("pending_duplicate_ignored")
            }
            return
        }
        if active == nil && pendingSnapshot != nil {
            Self.inputTargetLogger.info("pending_target_invalidated")
        }
        invalidateSuggestion(keepStatus:true)
        scheduleAutomaticPreview()
    }

    private func clearIfFocusChanged() {
        guard let expected = active?.snapshot ?? pendingSnapshot else { return }
        let pendingRequest = active == nil && pendingSnapshot != nil
        guard !tinyVoiceBusy(),
              let current = focusedSnapshot(freshBrowserCheck: false, skipBrowserAppleScript: true),
              sameContext(expected, current) else {
            if pendingRequest { Self.inputTargetLogger.info("pending_focus_poll_invalidated") }
            invalidateSuggestion(keepStatus: true)
            return
        }
        if let active {
            self.active?.snapshot = current
            overlay.show(
                active.remaining,
                source: active.value.origin,
                at: current.caretRect,
                mode: active.isReply ? .deep : .quick,
                animate: false
            )
        } else {
            pendingSnapshot = current
        }
    }

    func handleEvent(type: CGEventType, event: CGEvent) -> Bool {
        if event.getIntegerValueField(.eventSourceUserData) == Self.injectionTag { return false }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        let observedKeyCode = event.getIntegerValueField(.keyboardEventKeycode)
        if observedKeyCode == shortcut.keyCode, !isLearningShortcut, !isCheckingShortcut {
            shortcutDiagnostic="Системний монітор: \(shortcut.label), \(type == .flagsChanged ? "flagsChanged" : (type == .keyUp ? "keyUp" : "keyDown")), код \(observedKeyCode), flags \(event.flags.rawValue)."
        }
        if isLearningShortcut, NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid() { return false }
        if isLearningShortcut || isCheckingShortcut {
            return observeShortcutCheck(type:type,keyCode:observedKeyCode,flags:event.flags,source:"Системний монітор",
                keyLabel:isLearningShortcut ? NSEvent(cgEvent:event)?.charactersIgnoringModifiers : nil,eventTime:Self.keyboardEventTime(event))
        }
        guard enabled else { return false }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(), observedKeyCode == shortcut.keyCode {
            guard let nativeEvent=NSEvent(cgEvent:event) else { return false }
            if routeLocalShortcut(nativeEvent) == nil { return true }
            reportShortcutFailure("Клавіша отримана. Поставте курсор у редактор письма або помічника.")
            return false
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid(), observedKeyCode == shortcut.keyCode {
            // A typing key must remain ordinary input outside a permitted editable field.
            if shortcut.interceptsTyping, focusedSnapshot() == nil { gesture.cancel(); return false }
            guard !shortcut.conflictsWithTinyVoice() else {
                reportShortcutFailure("\(shortcut.label) зайнята tinyVoice. Оберіть іншу клавішу."); return false
            }
            let time=Self.keyboardEventTime(event)
            guard let observed = gesture.observe(type:type,keyCode:observedKeyCode,flags:event.flags,at:time,binding:shortcut) else { return false }
            if case .rejected = observed { reportShortcutFailure("Клавіша отримана: використайте короткий тап без сторонніх модифікаторів."); return false }
            if case .pressed = observed { return AssistantShortcut.modifierFlags[observedKeyCode] == nil }
            if case .released(let action?) = observed {
                markGesture(action == .reply ? "fn2" : "fn")
                gestureTask?.cancel()
                gestureTask=Task { @MainActor [weak self] in self?.armed=false; self?.refresh(action:action) }
            } else {
                // The completion starts at the first tap release. A second tap replaces it with a reply.
                let firstTapReleased = observed == .released(nil)
                if firstTapReleased { markGesture("fn") }
                gestureTask?.cancel(); gestureTask=Task { @MainActor [weak self] in
                    guard let self else { return }
                    var startedEarly = false
                    if firstTapReleased, let current=self.focusedSnapshot() {
                        self.armed=true; self.armedElement=current.element; self.refresh(action:.complete)
                        startedEarly = true
                    }
                    try? await Task.sleep(for:.milliseconds(360)); guard !Task.isCancelled else { return }
                    if let action=self.gesture.flush(at:ProcessInfo.processInfo.systemUptime) {
                        if startedEarly, action == .complete { return }
                        guard let current=self.focusedSnapshot() else {
                            self.showShortcutFeedback(self.status,failure:true); return
                        }
                        self.armed=true; self.armedElement=current.element; self.refresh(action:action)
                    }
                }
            }
            return AssistantShortcut.modifierFlags[observedKeyCode] == nil
        }
        if type == .flagsChanged {
            let nonShift = event.flags.intersection([
                .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn
            ])
            if !nonShift.isEmpty {
                invalidateSuggestion()
            } else if !event.flags.contains(.maskShift), active == nil {
                scheduleRefresh()
            }
            return false
        }
        guard type == .keyDown else { return false }
        gesture.cancel(); gestureTask?.cancel()

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        if keyCode == 53 { // Escape
            let consumed = active != nil || requestTask != nil || automaticTask != nil || armed || shortcutFeedbackVisible
            armed=false
            invalidateSuggestion()
            return consumed
        }
        if keyCode == 48 { // Tab / Shift-Tab
            let disallowed = event.flags.intersection([
                .maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn
            ])
            guard disallowed.isEmpty, active != nil else {
                invalidateSuggestion()
                return false
            }
            cancelAutomaticPromotion()
            let isShift = event.flags.contains(.maskShift)
            // Immediately consume Tab on the event tap thread to prevent watchdog timeout.
            // Dispatch heavy AX & AppleScript validation asynchronously onto MainActor.
            insertionTask?.cancel()
            insertionTask = Task { @MainActor [weak self] in
                await self?.performAcceptance(all: isShift)
            }
            return true
        }

        var unicodeCount = 0
        var unicodeUnits = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(
            maxStringLength: unicodeUnits.count,
            actualStringLength: &unicodeCount,
            unicodeString: &unicodeUnits
        )
        let typedText = String(decoding: unicodeUnits.prefix(min(unicodeCount, unicodeUnits.count)), as: UTF16.self)
        let isTyping = AutocompleteInputPolicy.shouldScheduleTypingPreview(
            keyCode: keyCode,
            flags: event.flags,
            unicode: typedText
        )
        invalidateSuggestion()
        if isTyping {
            if AutocompleteInputPolicy.shouldRepeatExplicitCompletion(
                armed: armed,
                settingEnabled: repeatExplicitCompletionAfterTyping
            ) {
                scheduleRefresh()
            } else if armed {
                armed = false
            }
            if automaticEnabled { scheduleAutomaticPreview() }
        }
        return false
    }

    static func keyboardEventTime(_ event:CGEvent) -> TimeInterval {
        event.timestamp > 0 ? Double(event.timestamp)/1_000_000_000 : ProcessInfo.processInfo.systemUptime
    }

    private func scheduleRefresh(after delay: Duration = .milliseconds(400)) {
        guard AutocompleteInputPolicy.shouldRepeatExplicitCompletion(
            armed: armed,
            settingEnabled: repeatExplicitCompletionAfterTyping
        ) else { return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    private func scheduleAutomaticPreview() {
        automaticTask?.cancel()
        guard automaticEnabled else { return }
        guard enabled else {
            automaticPreviewState = .blocked
            return
        }
        guard automaticPropose != nil || automaticExternalPropose != nil else {
            automaticPreviewState = .blocked
            return
        }

        pendingSnapshot = nil
        automaticPreviewState = .preparing
        automaticTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled,
                  self.automaticEnabled,
                  let current = self.focusedSnapshot() else {
                if !Task.isCancelled { self.cancelAutomaticPreview(blocked: true) }
                return
            }
            self.pendingSnapshot = current

            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled,
                  self.automaticEnabled,
                  let stable = self.focusedSnapshot(),
                  self.sameContext(current, stable) else {
                if !Task.isCancelled { self.cancelAutomaticPreview(blocked: false) }
                return
            }
            self.automaticTask = nil
            self.requestAutomaticPreview(for: stable)
        }
    }

    private func requestAutomaticPreview(for snapshot: Snapshot, explicit: Bool = false) {
        let localPropose = Self.localProposerForRequest(
            explicit: explicit,
            explicitLocalPropose: explicitLocalPropose,
            automaticPropose: automaticPropose
        )
        let externalPropose: ((String, String, AutomaticTargetContext) async -> CompletionSuggestion?)?
        if explicit, let explicitExternalPropose {
            externalPropose = explicitExternalPropose
        } else if explicit, let propose {
            externalPropose = { prefix, after, _ in await propose(prefix, after) }
        } else {
            externalPropose = automaticExternalPropose
        }
        guard (explicit || automaticEnabled), enabled,
              localPropose != nil || externalPropose != nil else {
            status="Джерело підказок недоступне. Перевірте вибір моделі."
            cancelAutomaticPreview(blocked: true, reportsAutomaticState: !explicit)
            if explicit { showShortcutFeedback("Джерело підказок недоступне. Перевірте вибір моделі.",failure:true) }
            return
        }
        guard !tinyVoiceBusy() else {
            status = "Пауза: tinyVoice працює"
            cancelAutomaticPreview(blocked: true, reportsAutomaticState: !explicit)
            if explicit { showShortcutFeedback(status,failure:true) }
            return
        }
        let currentFlags = sessionEventFlags()
        guard !Self.modifiersAreActive(explicit ? currentFlags.subtracting(CGEventFlags(rawValue:shortcut.modifiers)) : currentFlags) else {
            cancelAutomaticPreview(blocked: false, reportsAutomaticState: !explicit)
            return
        }
        guard let current = focusedSnapshot(freshBrowserCheck: true), sameContext(snapshot, current) else {
            cancelAutomaticPreview(blocked: false, reportsAutomaticState: !explicit)
            return
        }

        requestTask?.cancel()
        requestID += 1
        let id = requestID
        automaticRequestPending = true
        pendingSnapshot = current
        if !explicit { automaticPreviewState = .preparing }
        status = localPropose == nil ? Self.onlinePreparingStatus : Self.localPreparingStatus
        if explicit { showShortcutFeedback(status,failure:false,at:current.caretRect) }
        let target = AutomaticTargetContext(bundleID: current.bundleID, windowID: current.windowID,
            windowTitle:current.windowTitle,browserURL:current.browserURL)
        let expectedTarget = Self.makeTargetSnapshot(from: current)
        let startedAt = ProcessInfo.processInfo.systemUptime
        requestStartedAt = startedAt
        let localGraceDeadline = startedAt + 1
        requestTask = Task { [weak self] in
            guard !Task.isCancelled, let self, id == self.requestID else { return }
            let localRequest = localPropose.map { proposer in
                { await proposer(current.prefix, current.after, target) }
            }
            let externalRequest = externalPropose.map { proposer in
                { await proposer(current.prefix, current.after, target) }
            }
            let results = Self.automaticSuggestionResults(
                local: localRequest,
                external: externalRequest,
                localGraceDeadline: localGraceDeadline
            )
            var localSuggestion: CompletionSuggestion?
            var localFinished = localPropose == nil
            var bufferedOnline: CompletionSuggestion?
            var onlineWon = false
            var firstExplicitPreviewStatus: String?

            @MainActor func reveal(_ suggestion: CompletionSuggestion, source: String, at target: Snapshot) {
                if explicit, firstExplicitPreviewStatus == nil {
                    let elapsed = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000).rounded())
                    firstExplicitPreviewStatus = Self.explicitPreviewTiming(
                        source: source, elapsedMilliseconds: elapsed
                    )
                    self.lastExplicitPreviewTiming = firstExplicitPreviewStatus ?? ""
                }
                let timingStatus = explicit
                    ? firstExplicitPreviewStatus.map { "\($0) · Tab — слово · ⇧Tab — усе · Esc — сховати" }
                    : nil
                self.showAutomaticPreview(
                    suggestion, at: target,
                    reportsAutomaticState: !explicit,
                    statusText: timingStatus
                )
            }

            for await result in results {
                guard !Task.isCancelled, id == self.requestID else {
                    return
                }
                guard (explicit || self.automaticEnabled), self.enabled,
                      !self.tinyVoiceBusy(),
                      let latest = self.focusedSnapshot(freshBrowserCheck: true),
                      self.sameContext(current, latest) else {
                    self.cancelAutomaticPreview(blocked: false, reportsAutomaticState: !explicit)
                    return
                }
                let latestTarget = Self.makeTargetSnapshot(from: latest)
                guard Self.sameAutomaticPreviewTarget(expected: expectedTarget, current: latestTarget) else {
                    self.cancelAutomaticPreview(blocked: false, reportsAutomaticState: !explicit)
                    return
                }

                switch result {
                case .local(let result, let finishedAt):
                    localFinished = true
                    localSuggestion = result.flatMap { $0.text.isEmpty ? nil : $0 }
                    if localSuggestion == nil, bufferedOnline == nil, self.active == nil, externalPropose != nil {
                        self.status = Self.statusAfterLocalMiss(currentStatus: self.status)
                    }
                    let localFinishedWithinGrace = Self.isLocalPreviewWithinGrace(
                        finishedAt: finishedAt, deadline: localGraceDeadline
                    )
                    if localSuggestion != nil, !localFinishedWithinGrace {
                        if let online = bufferedOnline {
                            reveal(online, source: "онлайн", at: latest)
                            bufferedOnline = nil
                            onlineWon = true
                            localSuggestion = nil
                        } else if explicit {
                            localSuggestion = nil
                        }
                    }
                    let orderedSuggestions = Self.automaticPreviewOrder(
                        local: localSuggestion, bufferedOnline: bufferedOnline,
                        onlineAlreadyShown: onlineWon
                    )
                    for (index, suggestion) in orderedSuggestions.enumerated() {
                        if index == 1, let localSuggestion {
                            var promotionTarget = latestTarget
                            var displayTarget = latest
                            if explicit {
                                await Task.yield()
                                guard !Task.isCancelled, id == self.requestID,
                                      !self.tinyVoiceBusy(),
                                      let refreshed = self.focusedSnapshot(freshBrowserCheck: true),
                                      self.sameContext(current, refreshed) else {
                                    self.cancelAutomaticPreview(blocked: false, reportsAutomaticState: !explicit)
                                    return
                                }
                                displayTarget = refreshed
                                promotionTarget = Self.makeTargetSnapshot(from: refreshed)
                            }
                            guard Self.sameAutomaticPreviewTarget(
                                expected: expectedTarget, current: promotionTarget
                            ), let active = self.active, active.isAutomatic,
                            Self.canPromoteAutomaticSuggestion(
                                expected: expectedTarget, current: promotionTarget,
                                localSuggestion: localSuggestion,
                                activeSuggestion: active.value, activeRemaining: active.remaining
                            ) else {
                                self.cancelAutomaticPreview(blocked: false, reportsAutomaticState: !explicit)
                                return
                            }
                            reveal(suggestion, source: "онлайн", at: displayTarget)
                            onlineWon = explicit
                            bufferedOnline = nil
                            continue
                        }
                        let source = localSuggestion == nil || index > 0 ? "онлайн" : "локально"
                        reveal(suggestion, source: source, at: latest)
                    }
                case .external(let result, let finishedAt):
                    guard let suggestion = result, !suggestion.text.isEmpty else { continue }
                    if !localFinished {
                        let withinGrace = Self.isLocalPreviewWithinGrace(
                            finishedAt: finishedAt, deadline: localGraceDeadline
                        )
                        if Self.shouldBufferOnlinePreview(
                            localFinished: localFinished, withinLocalGrace: withinGrace
                        ) {
                            bufferedOnline = suggestion
                            continue
                        }
                        reveal(suggestion, source: "онлайн", at: latest)
                        onlineWon = true
                        continue
                    }
                    if let localSuggestion {
                        var promotionTarget = latestTarget
                        var displayTarget = latest
                        if explicit {
                            await Task.yield()
                            guard !Task.isCancelled, id == self.requestID,
                                  !self.tinyVoiceBusy(),
                                  let refreshed = self.focusedSnapshot(freshBrowserCheck: true),
                                  self.sameContext(current, refreshed) else {
                                self.cancelAutomaticPreview(blocked: false, reportsAutomaticState: !explicit)
                                return
                            }
                            displayTarget = refreshed
                            promotionTarget = Self.makeTargetSnapshot(from: refreshed)
                        }
                        guard Self.sameAutomaticPreviewTarget(
                            expected: expectedTarget, current: promotionTarget
                        ), let active = self.active, active.isAutomatic,
                        Self.canPromoteAutomaticSuggestion(
                            expected: expectedTarget, current: promotionTarget,
                            localSuggestion: localSuggestion,
                            activeSuggestion: active.value,
                            activeRemaining: active.remaining
                        ) else {
                            self.cancelAutomaticPreview(blocked: false, reportsAutomaticState: !explicit)
                            return
                        }
                        reveal(suggestion, source: "онлайн", at: displayTarget)
                        onlineWon = explicit
                    } else if self.active == nil {
                        reveal(suggestion, source: "онлайн", at: latest)
                        onlineWon = explicit
                    }
                case .localGraceExpired:
                    if let online = bufferedOnline, !localFinished, self.active == nil {
                        reveal(online, source: "онлайн", at: latest)
                        onlineWon = true
                        bufferedOnline = nil
                    }
                }
            }
            guard !Task.isCancelled, id == self.requestID else { return }
            self.automaticRequestPending = false
            self.pendingSnapshot = nil
            self.requestTask = nil
            if self.active?.isAutomatic != true {
                if !explicit { self.automaticPreviewState = .idle }
                self.status = Self.finalNoSuggestionStatus(currentStatus: self.status, explicit: explicit)
                if explicit { self.showShortcutFeedback(self.status,failure:true,at:current.caretRect) }
            }
        }
    }

    private func showAutomaticPreview(
        _ suggestion: CompletionSuggestion,
        at snapshot: Snapshot,
        reportsAutomaticState: Bool = true,
        statusText: String? = nil
    ) {
        clearShortcutFeedback()
        if var active, active.isAutomatic {
            active.value = suggestion
            active.remaining = suggestion.text
            active.snapshot = snapshot
            self.active = active
        } else {
            active = ActiveSuggestion(
                value: suggestion,
                remaining: suggestion.text,
                sourceSnapshot: snapshot,
                snapshot: snapshot,
                isAutomatic: true
            )
        }
        lastSuggestion = suggestion.text
        overlay.show(
            suggestion.text,
            source: suggestion.origin,
            at: snapshot.caretRect,
            mode: .quick
        )
        logLatency(outcome: "shown", source: suggestion.origin, characters: suggestion.text.count)
        if reportsAutomaticState { automaticPreviewState = .ready }
        status = statusText ?? "Tab — слово · ⇧Tab — усе · Esc — сховати"
    }

    static func automaticPreviewOrder(
        local: CompletionSuggestion?, bufferedOnline: CompletionSuggestion?, onlineAlreadyShown: Bool = false
    ) -> [CompletionSuggestion] {
        guard !onlineAlreadyShown else { return [] }
        return [local, bufferedOnline].compactMap { $0 }
    }

    static func explicitPreviewTiming(source: String, elapsedMilliseconds: Int) -> String {
        "Перша підказка: \(source), \(max(0, elapsedMilliseconds)) мс"
    }

    private func cancelAutomaticPromotion() {
        guard active?.isAutomatic == true, automaticRequestPending else { return }
        requestID += 1
        requestTask?.cancel()
        requestTask = nil
        automaticRequestPending = false
        pendingSnapshot = nil
    }

    private func cancelAutomaticPreview(blocked: Bool, reportsAutomaticState: Bool = true) {
        if blocked, reportsAutomaticState {
            let app=NSWorkspace.shared.frontmostApplication
            lastAutomaticFailure="\(app?.localizedName ?? "Невідома програма") · \(app?.bundleIdentifier ?? "без ID") · \(status)"
        }
        if shortcutFeedbackVisible { clearShortcutFeedback(); overlay.hide() }
        automaticTask?.cancel()
        automaticTask = nil
        if automaticRequestPending {
            requestID += 1
            requestTask?.cancel()
            requestTask = nil
            automaticRequestPending = false
        }
        pendingSnapshot = nil
        if active?.isAutomatic == true {
            active = nil
            lastSuggestion = ""
            overlay.hide()
        }
        if reportsAutomaticState { automaticPreviewState = blocked ? .blocked : .cancelled }
    }

    func refresh(action:AssistantAction = .complete) {
        guard enabled else { return }
        guard !tinyVoiceBusy() else {
            status = "Пауза: tinyVoice працює"
            invalidateSuggestion(keepStatus: true)
            showShortcutFeedback(status,failure:true)
            return
        }
        guard !Self.modifiersAreActive(sessionEventFlags().subtracting(CGEventFlags(rawValue:shortcut.modifiers))) else {
            invalidateSuggestion(keepStatus:true)
            showShortcutFeedback("Відпустіть модифікатори й повторіть короткий тап.",failure:true)
            return
        }
        guard let snapshot = focusedSnapshot() else {
            invalidateSuggestion(keepStatus: true)
            showShortcutFeedback(status,failure:true)
            return
        }
        if armed, let armedElement, !CFEqual(armedElement,snapshot.element) {
            armed=false; invalidateSuggestion(); return
        }
        guard action == .reply ? reply != nil : (propose != nil || automaticPropose != nil) else {
            status = "Джерело підказок не підключено"
            invalidateSuggestion(keepStatus: true)
            showShortcutFeedback(status,failure:true)
            return
        }

        if action == .complete, automaticPropose != nil {
            invalidateSuggestion(keepStatus: true)
            lastExplicitPreviewTiming = ""
            requestAutomaticPreview(for: snapshot, explicit: true)
            return
        }

        invalidateSuggestion(keepStatus: true)
        requestID += 1
        let id = requestID
        status = "Шукаю підказку…"
        requestStartedAt = ProcessInfo.processInfo.systemUptime
        showShortcutFeedback(status,failure:false,at:snapshot.caretRect)
        pendingSnapshot = snapshot
        requestTask = Task { [weak self] in
            guard let self else { return }
            let suggestion = action == .reply
                ? await self.reply?(snapshot.prefix, snapshot.after,
                    AutomaticTargetContext(bundleID:snapshot.bundleID,windowID:snapshot.windowID,
                        windowTitle:snapshot.windowTitle,browserURL:snapshot.browserURL))
                : await self.propose?(snapshot.prefix, snapshot.after)
            guard !Task.isCancelled, id == self.requestID else { return }
            guard !self.tinyVoiceBusy(), let current = self.focusedSnapshot(), self.sameContext(snapshot, current) else {
                self.invalidateSuggestion(keepStatus: true)
                return
            }
            guard let suggestion, !suggestion.text.isEmpty else {
                self.pendingSnapshot = nil
                self.requestTask = nil
                if self.status == "Шукаю підказку…" { self.status = "Немає підказки" }
                self.showShortcutFeedback(self.status,failure:true,at:current.caretRect)
                return
            }
            self.pendingSnapshot = nil
            self.requestTask = nil
            self.active = ActiveSuggestion(
                value: suggestion,
                remaining: suggestion.text,
                sourceSnapshot: current,
                snapshot: current,
                isReply: action == .reply
            )
            self.lastSuggestion = suggestion.text
            self.clearShortcutFeedback()
            self.overlay.show(
                suggestion.text,
                source: suggestion.origin,
                at: current.caretRect,
                mode: action == .reply ? .deep : .quick
            )
            self.logLatency(outcome: "shown", source: suggestion.origin, characters: suggestion.text.count)
            self.status = "Tab — слово · ⇧Tab — усе · Esc — сховати"
        }
    }

    /// Asynchronously revalidates target invariants and performs text insertion.
    /// Runs on MainActor outside the raw CGEventTap callback thread to protect macOS watchdog timeouts.
    private func performAcceptance(all: Bool) async {
        guard !Task.isCancelled,
              enabled,
              !tinyVoiceBusy(),
              var active,
              let current = focusedSnapshot(freshBrowserCheck: true),
              sameContext(active.snapshot, current) else {
            invalidateSuggestion(keepStatus: true)
            return
        }

        // Fail-closed revalidation against immutable origin source snapshot (prevent tab/window switch races)
        guard active.sourceSnapshot.pid == current.pid,
              active.sourceSnapshot.bundleID == current.bundleID,
              active.sourceSnapshot.windowID == current.windowID,
              active.sourceSnapshot.browserURL == current.browserURL,
              active.sourceSnapshot.isPrivateWindow == current.isPrivateWindow,
              active.sourceSnapshot.privateWindowKnown == current.privateWindowKnown else {
            invalidateSuggestion(keepStatus: true)
            return
        }

        let expectedTarget = Self.makeTargetSnapshot(from: active.snapshot)
        let currentTarget = Self.makeTargetSnapshot(from: current)
        let validation = TargetSafetyValidator.validateForInsertion(
            expected: expectedTarget,
            current: currentTarget,
            tinyVoiceBusy: tinyVoiceBusy()
        )
        guard validation == .valid, !Task.isCancelled else {
            invalidateSuggestion(keepStatus: true)
            return
        }

        let accepted: String
        let remainder: String
        if all || active.isReply {
            accepted = active.remaining
            remainder = ""
        } else {
            let split = CompletionBlocks.nextWord(active.remaining)
            accepted = split.head
            remainder = split.rest
        }
        guard !accepted.isEmpty else {
            invalidateSuggestion()
            return
        }

        let replaceCharacters = active.value.replaceCharacters
        let removed = String(current.prefix.suffix(replaceCharacters))
        let removedUTF16 = (removed as NSString).length
        postDelete(count: replaceCharacters)
        postText(accepted)

        guard !remainder.isEmpty else {
            lastSuggestion = accepted
            self.active = nil
            overlay.hide()
            if active.isAutomatic { automaticPreviewState = .idle }
            status = "Вставлено"
            scheduleRefresh(after: .milliseconds(220))
            return
        }

        let prefix = String(current.prefix.dropLast(replaceCharacters)) + accepted
        let fullValue = (current.fullValue as NSString).replacingCharacters(
            in: NSRange(location: current.selection.location - removedUTF16, length: removedUTF16),
            with: accepted
        )
        active.value.replaceCharacters = 0
        active.remaining = remainder
        active.snapshot = Snapshot(
            element: current.element,
            pid: current.pid,
            bundleID: current.bundleID,
            windowID: current.windowID,
            windowTitle: current.windowTitle,
            browserURL: current.browserURL,
            isPrivateWindow: current.isPrivateWindow,
            privateWindowKnown: current.privateWindowKnown,
            selection: CFRange(
                location: current.selection.location
                    - removedUTF16
                    + (accepted as NSString).length,
                length: 0
            ),
            fullValue: fullValue,
            prefix: prefix,
            after: current.after,
            caretRect: CGRect(
                x: current.caretRect.maxX,
                y: current.caretRect.minY,
                width: 1,
                height: current.caretRect.height
            )
        )
        self.active = active
        lastSuggestion = remainder
        overlay.show(
            remainder,
            source: active.value.origin,
            at: active.snapshot.caretRect,
            mode: active.isReply ? .deep : .quick
        )
    }

    // Latency log: numbers and status text only, never the user's text.
    private var gestureReleasedAt: TimeInterval?
    private var gestureKind = "auto"
    private var requestStartedAt: TimeInterval?
    private func markGesture(_ kind: String) {
        gestureReleasedAt = ProcessInfo.processInfo.systemUptime; gestureKind = kind
    }
    private func logLatency(outcome: String, source: String, characters: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        var fields = ["outcome=\(outcome)"]
        if let released = gestureReleasedAt, now - released < 120 {
            fields += ["kind=\(gestureKind)", "press_ms=\(Int((now - released) * 1000))"]
            gestureReleasedAt = nil
        } else {
            fields.append("kind=auto")
        }
        if let started = requestStartedAt { fields.append("request_ms=\(Int((now - started) * 1000))") }
        fields += ["chars=\(characters)",
                   "app=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-")",
                   "source=\"\(source)\""]
        LatencyLog.append(fields.joined(separator: " "))
    }

    private static var manualAccessibilityRequested = Set<pid_t>()

    /// The focused element of the front application. Electron and Chromium build their
    /// accessibility tree only on request, so the system-wide lookup fails there. For an
    /// allowed application the tree is requested once, then the application is asked directly.
    private static func focusedUIElement(timeout: Float) -> AXUIElement? {
        func focused(of owner: AXUIElement) -> AXUIElement? {
            AXUIElementSetMessagingTimeout(owner, timeout)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(owner, kAXFocusedUIElementAttribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        if let element = focused(of: AXUIElementCreateSystemWide()) { return element }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(),
              let bundleID = app.bundleIdentifier,
              TargetAllowlistConfig.load(from: .standard)
                  .isAllowed(bundleID: bundleID, appName: app.localizedName ?? bundleID) == .allowed else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        if manualAccessibilityRequested.insert(app.processIdentifier).inserted {
            AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        return focused(of: application)
    }

    private func focusedSnapshot(freshBrowserCheck: Bool = true, skipBrowserAppleScript: Bool = false) -> Snapshot? {
        if let focusedSnapshotReaderForTesting { return focusedSnapshotReaderForTesting() }
        guard AXIsProcessTrusted() else {
            status = "Потрібен доступ Accessibility"
            return nil
        }
        guard !IsSecureEventInputEnabled() else {
            status = "Пауза: захищене введення"
            return nil
        }
        guard !Self.composingInputSourceIsActive() else {
            status = "Пауза: активний метод введення"
            return nil
        }

        guard let element = Self.focusedUIElement(timeout: 0.15) else {
            status = "Немає доступного текстового поля"
            return nil
        }
        AXUIElementSetMessagingTimeout(element, 0.15)

        guard let role: String = Self.attribute(element, kAXRoleAttribute),
              Self.editableRoles.contains(role),
              (Self.attribute(element, kAXSubroleAttribute) as String?) != "AXSecureTextField",
              !Self.looksCredentialRelated(element) else {
            status = "Це поле не підтримується"
            return nil
        }

        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              pid != ProcessInfo.processInfo.processIdentifier,
              let application = NSRunningApplication(processIdentifier: pid) else { return nil }
        let bundleID = application.bundleIdentifier ?? ""
        appName = application.localizedName ?? bundleID
        var axWindowRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element,kAXWindowAttribute as CFString,&axWindowRef)
        let axWindow:AXUIElement? = axWindowRef.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let nativeComposer=Self.isNativeChatClient(bundleID)
            && TerminalWindowSafety.isFieldSafe(element,window:axWindow,rejectsWebContent:true)
        guard nativeComposer || !BrowserMetadataHelper.isUnverifiedBrowser(bundleID: bundleID, bundleURL: application.bundleURL) else {
            status = "Неперевірений браузер: приватність вікна не підтверджено"
            return nil
        }
        let identity = (bundleID + " " + appName).lowercased()
        guard !Self.excludedBundleFragments.contains(where: identity.contains) else {
            status = "Пауза для \(appName)"
            return nil
        }

        let allowlistConfig = TargetAllowlistConfig.load(from: .standard)
        let verdict = allowlistConfig.isAllowed(bundleID: bundleID, appName: appName)
        guard verdict == .allowed,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            switch verdict {
            case .deniedDisabled:
                status = "Автодоповнення вимкнено в налаштуваннях"
            case .deniedExcluded(let reason):
                status = reason
            case .deniedNotInAllowlist:
                status = "\(appName) не дозволена. tinyBrain → Налаштування → Підказки → Програми та винятки."
            case .deniedEmptyBundleID, .allowed:
                status = "Поле має належати активній дозволеній програмі"
            }
            return nil
        }

        guard TerminalWindowSafety.isFieldSafe(element,window:axWindow) else {
            status = "Пауза: термінальне поле або приватність його батьків не перевірена"
            return nil
        }
        let windowTitle: String = axWindow.flatMap { Self.attribute($0, kAXTitleAttribute) } ?? ""
        var browserURL: URL?
        var isPrivateWindow: Bool?
        var privateWindowKnown: Bool?

        guard let windowID = Self.resolveWindowID(pid: pid, axWindow: axWindow) else {
            status = "Не вдалося ідентифікувати активне вікно"
            return nil
        }

        // Strict browser privacy check BEFORE reading AXValue:
        if BrowserMetadataHelper.isKnownBrowser(bundleID: bundleID) {
            // In polling mode (skipBrowserAppleScript = true), if we already hold an active suggestion
            // with matching window identity, reuse its verified browser metadata to prevent AppleScript IPC spam.
            let heldSnapshot = active?.snapshot ?? pendingSnapshot
            if !freshBrowserCheck,
               skipBrowserAppleScript,
               let heldSnapshot,
               heldSnapshot.pid == pid,
               heldSnapshot.windowID == windowID,
               heldSnapshot.windowTitle == windowTitle {
                browserURL = heldSnapshot.browserURL
                isPrivateWindow = heldSnapshot.isPrivateWindow
                privateWindowKnown = heldSnapshot.privateWindowKnown
            } else {
                let eval = BrowserMetadataHelper.inspectBrowser(
                    bundleID: bundleID,
                    windowTitle: windowTitle,
                    axWindow: axWindow,
                    appAllowed: true,
                    windowID: windowID
                )
                switch eval {
                case .success(let meta):
                    if meta.isPrivateWindow == true || meta.privateWindowKnown != true {
                        status = "Браузер у приватному або неперевіреному режимі — читання поля заборонено"
                        return nil
                    }
                    browserURL = meta.browserURL
                    isPrivateWindow = meta.isPrivateWindow
                    privateWindowKnown = meta.privateWindowKnown
                case .failure(let failure):
                    status = failure.description
                    return nil
                }
            }
        }

        guard !Self.hasMarkedText(element),
              let selection = selectedRange(element), selection.length == 0,
              let value: String = Self.attribute(element, kAXValueAttribute) else {
            status = "Пауза: виділення або композиція тексту"
            return nil
        }
        let nsValue = value as NSString
        guard selection.location >= 0, selection.location <= nsValue.length else { return nil }
        let beforeStart = max(0, selection.location - 1_200)
        let afterLength = min(300, nsValue.length - selection.location)
        let prefix = nsValue.substring(with: NSRange(
            location: beforeStart,
            length: selection.location - beforeStart
        ))
        let after = nsValue.substring(with: NSRange(location: selection.location, length: afterLength))
        guard !Self.looksMasked(prefix), let caretRect = caretRect(element, selection: selection) else {
            status = "Немає надійної позиції курсора"
            return nil
        }

        let appIdentity = TargetAppIdentity(pid: pid, bundleID: bundleID, appName: appName)
        let windowIdentity = TargetWindowIdentity(
            windowID: windowID,
            windowTitle: windowTitle,
            isFrontmost: true,
            isBrowser: BrowserMetadataHelper.isKnownBrowser(bundleID: bundleID),
            browserURL: browserURL,
            isPrivateWindow: isPrivateWindow,
            privateWindowKnown: privateWindowKnown
        )
        let elementIdentity = TargetElementIdentity(
            role: role,
            subrole: Self.attribute(element, kAXSubroleAttribute),
            title: Self.attribute(element, kAXTitleAttribute),
            placeholder: Self.attribute(element, kAXPlaceholderValueAttribute),
            elementDescription: Self.attribute(element, kAXDescriptionAttribute),
            isFocused: true,
            isEditable: true,
            axElement: element
        )
        let contentIdentity = TargetContentSnapshot(
            textValue: value,
            prefix: prefix,
            after: after,
            selectedRange: selection,
            caretRect: caretRect,
            isSecureField: (Self.attribute(element, kAXSubroleAttribute) as String?) == "AXSecureTextField" || Self.looksCredentialRelated(element),
            hasMarkedText: Self.hasMarkedText(element)
        )
        let candidate = TargetCandidate(element: elementIdentity, content: contentIdentity, isReplyTarget: true)
        let resolved = TargetResolver.resolveTarget(
            from: [candidate],
            app: appIdentity,
            window: windowIdentity,
            allowlist: allowlistConfig,
            tinyVoiceBusy: tinyVoiceBusy()
        )
        guard case .resolved = resolved else {
            switch resolved {
            case .needsUserFocus(let reason), .ambiguous(_, let reason), .noTarget(let reason):
                status = reason
            case .denied(let denial):
                switch denial {
                case .accessibilityNotGranted: status = "Потрібен доступ Accessibility"
                case .appNotAllowed(let id): status = "Програма '\(id)' не дозволена"
                case .sensitiveAppExcluded(let reason): status = reason
                case .secureField, .secureEventInputActive: status = "Пауза: захищене поле"
                case .activeIMEComposition: status = "Пауза: активний метод введення"
                case .browserPrivacyUnknown, .privateBrowserWindow, .browserURLInvalidOrSecret:
                    status = "Браузер у приватному режимі або неперевірена URL"
                case .tinyVoiceActive: status = "Пауза: tinyVoice записує звук"
                }
            case .resolved:
                break
            }
            return nil
        }

        return Snapshot(
            element: element,
            pid: pid,
            bundleID: bundleID,
            windowID: windowID,
            windowTitle: windowTitle,
            browserURL: browserURL,
            isPrivateWindow: isPrivateWindow,
            privateWindowKnown: privateWindowKnown,
            selection: selection,
            fullValue: value,
            prefix: prefix,
            after: after,
            caretRect: caretRect
        )
    }

    private func sameContext(_ expected: Snapshot, _ current: Snapshot) -> Bool {
        expected.pid == current.pid
            && expected.bundleID == current.bundleID
            && expected.windowID == current.windowID
            && expected.windowTitle == current.windowTitle
            && expected.browserURL == current.browserURL
            && expected.isPrivateWindow == current.isPrivateWindow
            && expected.privateWindowKnown == current.privateWindowKnown
            && expected.selection.location == current.selection.location
            && expected.selection.length == current.selection.length
            && expected.fullValue == current.fullValue
            && expected.prefix == current.prefix
            && expected.after == current.after
            && expected.caretRect == current.caretRect
            && CFEqual(expected.element, current.element)
    }

    static func sameAutomaticPreviewTarget(expected: TargetSnapshot, current: TargetSnapshot) -> Bool {
        expected.app == current.app
            && expected.window == current.window
            && expected.element == current.element
            && expected.content == current.content
            && TargetSafetyValidator.validateForInsertion(expected: expected, current: current) == .valid
    }

    static func canPromoteAutomaticSuggestion(
        expected: TargetSnapshot,
        current: TargetSnapshot,
        localSuggestion: CompletionSuggestion,
        activeSuggestion: CompletionSuggestion,
        activeRemaining: String
    ) -> Bool {
        sameAutomaticPreviewTarget(expected: expected, current: current)
            && activeSuggestion == localSuggestion
            && activeRemaining == localSuggestion.text
    }

    private func invalidateSuggestion(keepStatus: Bool = false) {
        clearShortcutFeedback()
        let cancelledAutomatic = automaticTask != nil || automaticRequestPending || active?.isAutomatic == true
        requestID += 1
        automaticTask?.cancel()
        automaticTask = nil
        automaticRequestPending = false
        pendingSnapshot = nil
        requestTask?.cancel()
        requestTask = nil
        insertionTask?.cancel()
        insertionTask = nil
        active = nil
        lastSuggestion = ""
        overlay.hide()
        if cancelledAutomatic {
            automaticPreviewState = automaticEnabled ? .cancelled : .idle
        }
        if enabled, !keepStatus { status = "Автодоповнення увімкнено" }
    }

    private func postDelete(count: Int) {
        guard count > 0 else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        for _ in 0..<count {
            for down in [true, false] {
                guard let event = CGEvent(
                    keyboardEventSource: source,
                    virtualKey: 0x33,
                    keyDown: down
                ) else { continue }
                event.flags = []
                event.setIntegerValueField(.eventSourceUserData, value: Self.injectionTag)
                event.post(tap: .cghidEventTap)
            }
        }
    }
    func invalidateContext() {
        refreshTask?.cancel()
        invalidateSuggestion()
    }

    private func postText(_ text: String, chunkSize: Int = 16) {
        guard !text.isEmpty else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        for chunk in CompletionBlocks.utf16Chunks(Array(text.utf16), chunkSize: chunkSize) {
            for down in [true, false] {
                guard let event = CGEvent(
                    keyboardEventSource: source,
                    virtualKey: 0,
                    keyDown: down
                ) else { continue }
                chunk.withUnsafeBufferPointer {
                    event.keyboardSetUnicodeString(
                        stringLength: $0.count,
                        unicodeString: $0.baseAddress
                    )
                }
                event.flags = []
                event.setIntegerValueField(.eventSourceUserData, value: Self.injectionTag)
                event.post(tap: .cghidEventTap)
            }
        }
    }

    static func isNativeChatClient(_ bundleID:String) -> Bool {
        bundleID.caseInsensitiveCompare("com.openai.codex") == .orderedSame
    }

    private func selectedRange(_ element: AXUIElement) -> CFRange? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &ref
        ) == .success,
        let ref,
        CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        return AXValueGetValue(ref as! AXValue, .cfRange, &range) ? range : nil
    }

    private func caretRect(_ element: AXUIElement, selection: CFRange) -> CGRect? {
        preciseCaretRect(element,selection:selection) ?? fieldPreviewAnchor(element)
    }

    private func fieldPreviewAnchor(_ element:AXUIElement) -> CGRect? {
        var positionValue:CFTypeRef?, sizeValue:CFTypeRef?
        guard AXUIElementCopyAttributeValue(element,kAXPositionAttribute as CFString,&positionValue) == .success,
              AXUIElementCopyAttributeValue(element,kAXSizeAttribute as CFString,&sizeValue) == .success,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var position=CGPoint.zero, size=CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue,.cgPoint,&position),
              AXValueGetValue(sizeValue as! AXValue,.cgSize,&size) else { return nil }
        let primary=NSScreen.screens.first(where:{$0.frame.origin == .zero}) ?? NSScreen.main
        let bounds=CGRect(x:position.x,y:(primary?.frame.height ?? 0)-position.y-size.height,width:size.width,height:size.height)
        return NSScreen.screens.compactMap { Self.previewAnchor(fieldBounds:bounds,screenBounds:$0.visibleFrame) }.first
    }

    static func previewAnchor(fieldBounds:CGRect,screenBounds:CGRect) -> CGRect? {
        guard !fieldBounds.isNull, !fieldBounds.isInfinite,
              fieldBounds.width >= 8, fieldBounds.height >= 4,
              screenBounds.contains(CGPoint(x:fieldBounds.midX,y:fieldBounds.midY)) else { return nil }
        let visible=fieldBounds.intersection(screenBounds)
        guard visible.width >= 8, visible.height >= 4 else { return nil }
        return CGRect(x:visible.maxX-4,y:visible.minY+2,width:1,height:min(18,visible.height-2))
    }

    private func preciseCaretRect(_ element: AXUIElement, selection: CFRange) -> CGRect? {
        var range = selection
        guard let rangeValue = AXValueCreate(.cfRange, &range) else { return nil }
        var rectRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeValue,
            &rectRef
        ) == .success,
        let rectRef,
        CFGetTypeID(rectRef) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(rectRef as! AXValue, .cgRect, &rect),
              rect.height >= 4, rect.height < 200 else { return nil }
        let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main
        rect.origin.y = (primary?.frame.height ?? 0) - rect.origin.y - rect.height
        rect.size.width = min(max(rect.width, 1), 2)
        return NSScreen.screens.contains(where: {
            $0.frame.insetBy(dx: -40, dy: -40).contains(CGPoint(x: rect.midX, y: rect.midY))
        }) ? rect : nil
    }

    private static func hasMarkedText(_ element: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            "AXTextInputMarkedRange" as CFString,
            &ref
        ) == .success,
        let ref,
        CFGetTypeID(ref) == AXValueGetTypeID() else { return false }
        var range = CFRange()
        return AXValueGetValue(ref as! AXValue, .cfRange, &range) && range.length > 0
    }

    private static func composingInputSourceIsActive() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let typeRef = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else {
            return false
        }
        let type = Unmanaged<CFString>.fromOpaque(typeRef).takeUnretainedValue() as String
        guard type == kTISTypeKeyboardInputMode as String else { return false }
        let mode = TISGetInputSourceProperty(source, kTISPropertyInputModeID).map {
            Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String
        }
        return mode != "com.apple.inputmethod.Roman"
    }

    private static func modifiersAreActive(_ flags: CGEventFlags) -> Bool {
        !flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]).isEmpty
    }

    private static func looksCredentialRelated(_ element: AXUIElement) -> Bool {
        let markers = [
            "password", "passcode", "passphrase", "credential", "пароль", "пін-код",
            "one-time code", "verification code", "код підтвердження"
        ]
        let labels = [
            attribute(element, kAXTitleAttribute) as String?,
            attribute(element, kAXDescriptionAttribute) as String?,
            attribute(element, kAXPlaceholderValueAttribute) as String?
        ].compactMap { $0?.lowercased() }.joined(separator: " ")
        return markers.contains(where: labels.contains)
    }

    private static func looksMasked(_ text: String) -> Bool {
        let tail = text.suffix(32)
        return tail.count >= 3 && tail.allSatisfy { "•●∙*".contains($0) }
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &ref) == .success else { return nil }
        return ref as? T
    }

    /// Resolves the genuine CGWindowID for an application and its AX window using public CGWindowList APIs.
    /// Never uses private ABI shims like _AXUIElementGetWindow. Fails closed (returns nil) if unresolvable or ambiguous.
    static func resolveWindowID(pid: pid_t, axWindow: AXUIElement?) -> UInt32? {
        guard let windowInfoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        let pidWindows = windowInfoList.filter { info in
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t else { return false }
            return ownerPID == pid
        }

        guard !pidWindows.isEmpty else { return nil }

        // If axWindow is available, attempt to match using window frame/bounds
        if let axWindow {
            var posValue: CFTypeRef?
            var sizeValue: CFTypeRef?
            let hasPos = AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &posValue) == .success
            let hasSize = AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeValue) == .success

            if hasPos, hasSize, let posValue, let sizeValue,
               CFGetTypeID(posValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() {
                var origin = CGPoint.zero
                var size = CGSize.zero
                if AXValueGetValue(posValue as! AXValue, .cgPoint, &origin) &&
                   AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) {
                    let axRect = CGRect(origin: origin, size: size)

                    // Find window matching bounds within a small tolerance for shadows/borders
                    let matches = pidWindows.filter { info in
                        guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                              let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                            return false
                        }
                        let dx = abs(cgRect.origin.x - axRect.origin.x)
                        let dy = abs(cgRect.origin.y - axRect.origin.y)
                        let dw = abs(cgRect.width - axRect.width)
                        let dh = abs(cgRect.height - axRect.height)
                        return dx <= 25 && dy <= 25 && dw <= 25 && dh <= 25
                    }

                    if matches.count == 1, let winNum = matches[0][kCGWindowNumber as String] as? UInt32 {
                        return winNum
                    }
                    // Valid AX bounds were present but did not match exactly one window:
                    // MUST fail closed! Do NOT fall back to title or another window if geometry was contradictory.
                    return nil
                }
            }

            // Also check window title if bounds were absent
            if let axTitle: String = attribute(axWindow, kAXTitleAttribute), !axTitle.isEmpty {
                let titleMatches = pidWindows.filter { info in
                    guard let name = info[kCGWindowName as String] as? String else { return false }
                    return name == axTitle
                }
                if titleMatches.count == 1, let winNum = titleMatches[0][kCGWindowNumber as String] as? UInt32 {
                    return winNum
                }
                return nil
            }
        }

        // If no axWindow was supplied and exactly one on-screen window exists for this process, use it
        if axWindow == nil, pidWindows.count == 1, let winNum = pidWindows[0][kCGWindowNumber as String] as? UInt32 {
            return winNum
        }

        // Multiple, zero, or ambiguous matching windows: fail closed to prevent ambiguous targeting
        return nil
    }

    private static func makeTargetSnapshot(from snapshot: Snapshot) -> TargetSnapshot {
        if let targetSnapshot = snapshot.targetSnapshotForTesting { return targetSnapshot }
        let isBrowser = BrowserMetadataHelper.isKnownBrowser(bundleID: snapshot.bundleID)
        let app = TargetAppIdentity(
            pid: snapshot.pid,
            bundleID: snapshot.bundleID,
            appName: NSRunningApplication(processIdentifier: snapshot.pid)?.localizedName ?? snapshot.bundleID
        )
        let window = TargetWindowIdentity(
            windowID: snapshot.windowID,
            windowTitle: snapshot.windowTitle,
            isFrontmost: true,
            isBrowser: isBrowser,
            browserURL: snapshot.browserURL,
            isPrivateWindow: snapshot.isPrivateWindow,
            privateWindowKnown: snapshot.privateWindowKnown
        )
        let role: String = Self.attribute(snapshot.element, kAXRoleAttribute) ?? "AXTextField"
        let subrole: String? = Self.attribute(snapshot.element, kAXSubroleAttribute)
        let title: String? = Self.attribute(snapshot.element, kAXTitleAttribute)
        let placeholder: String? = Self.attribute(snapshot.element, kAXPlaceholderValueAttribute)
        let desc: String? = Self.attribute(snapshot.element, kAXDescriptionAttribute)
        let element = TargetElementIdentity(
            role: role,
            subrole: subrole,
            identifier: nil,
            title: title,
            placeholder: placeholder,
            elementDescription: desc,
            elementFrame: .zero,
            isFocused: true,
            isEditable: true,
            axElement: snapshot.element
        )
        let content = TargetContentSnapshot(
            textValue: snapshot.fullValue,
            prefix: snapshot.prefix,
            after: snapshot.after,
            selectedRange: snapshot.selection,
            caretRect: snapshot.caretRect,
            isSecureField: subrole == "AXSecureTextField" || looksCredentialRelated(snapshot.element),
            hasMarkedText: hasMarkedText(snapshot.element)
        )
        return TargetSnapshot(
            app: app,
            window: window,
            element: element,
            content: content
        )
    }

    private func sessionEventFlags() -> CGEventFlags {
        eventFlagsForTesting ?? CGEventSource.flagsState(.combinedSessionState)
    }
}

@MainActor
private enum SuggestionOverlayMode: Equatable {
    case quick
    case deep
    case status(isFailure:Bool)
}

@MainActor
private final class SuggestionOverlay {
    private let panel: NSPanel
    private let label = NSTextField(labelWithString: "")
    private let card = NSVisualEffectView()
    var cardView: NSView { card }

    init() {
        panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.title = "tinyBrain — підказка"
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        label.font = .systemFont(ofSize: 13)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setAccessibilityElement(true)
        label.drawsBackground = false
        card.material = .popover
        card.blendingMode = .behindWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 11
        card.layer?.masksToBounds = true
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.separatorColor.cgColor
        card.addSubview(label)
        panel.contentView = card
    }

    func show(
        _ text: String,
        source: String,
        at caret: CGRect,
        mode: SuggestionOverlayMode,
        animate: Bool = true
    ) {
        let deep = mode == .deep
        let feedback:Bool
        let failure:Bool
        if case .status(let isFailure)=mode { feedback=true; failure=isFailure }
        else { feedback=false; failure=false }
        let multiline=deep || feedback
        let sourceName = source.isEmpty ? "Suggestion" : source
        label.stringValue = feedback ? "\(failure ? "⚠︎" : "◌")  \(text)" : deep
            ? "\(text)\n✦ \(sourceName) · Tab вставити · Esc сховати"
            : "\(text)   ⇥"
        label.setAccessibilityLabel(feedback ? "tinyBrain: \(text)" : deep
            ? "Full reply from \(sourceName): \(text). Press Tab to insert or Escape to dismiss."
            : "Quick suggestion from \(sourceName): \(text). Press Tab to accept a word, Shift-Tab to accept all, or Escape to dismiss.")
        label.font = .systemFont(ofSize: deep ? 14 : 13, weight: deep ? .medium : .regular)
        label.textColor = failure ? .systemOrange : .labelColor
        label.maximumNumberOfLines = deep ? 5 : (feedback ? 3 : 1)
        label.lineBreakMode = multiline ? .byWordWrapping : .byTruncatingTail
        label.cell?.wraps = multiline

        let inset = CGSize(width: 14, height: deep ? 12 : 8)
        let padding = CGSize(width: inset.width * 2 + 4, height: inset.height * 2)
        let widthLimit: CGFloat = deep ? 520 : 440
        let bounds = (label.stringValue as NSString).boundingRect(
            with: CGSize(width: widthLimit - padding.width, height: 220),
            options: multiline ? [.usesLineFragmentOrigin, .usesFontLeading] : [],
            attributes: [.font: label.font!]
        )
        let width = deep ? widthLimit : min(widthLimit, ceil(bounds.width + padding.width))
        let height = max(caret.height, ceil(bounds.height + padding.height))
        let origin = CGPoint(x:caret.minX,y:caret.maxY+5)
        let preferred = CGRect(origin: origin, size: CGSize(width: width, height: height))
        let screen=NSScreen.screens.first { $0.frame.contains(CGPoint(x:caret.midX,y:caret.midY)) } ?? NSScreen.main
        let frame=screen.map { AutocompleteController.constrainedPreviewFrame(preferred,visibleFrame:$0.visibleFrame) } ?? preferred
        label.frame = CGRect(x: inset.width, y: inset.height,
                             width: frame.width - inset.width * 2, height: frame.height - inset.height * 2)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let shouldAnimate = animate && PreviewMotionPolicy.shouldAnimate(reduceMotion: reduceMotion)
        panel.alphaValue = shouldAnimate ? 0 : 1
        panel.setFrame(shouldAnimate ? frame.offsetBy(dx: 0, dy: -3) : frame, display: true)
        guard AutocompleteController.shouldPresentPreviewOverlay(environment: ProcessInfo.processInfo.environment) else {
            return
        }
        panel.orderFrontRegardless()
        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                panel.animator().alphaValue = 1
                panel.animator().setFrame(frame, display: true)
            }
        }
    }

    func hide() {
        panel.orderOut(nil)
    }
}

extension AutocompleteController {
    /// The suggestion card laid out for an offscreen UI snapshot. Headless runs never order it on screen.
    static func overlayCardForSnapshot(text: String, source: String, deep: Bool, failure: Bool?) -> NSView {
        let overlay = SuggestionOverlay()
        overlay.show(text, source: source, at: CGRect(x: 200, y: 400, width: 1, height: 18),
                     mode: failure.map { .status(isFailure: $0) } ?? (deep ? .deep : .quick), animate: false)
        return overlay.cardView
    }
}

/// Appends one line per shown or refused suggestion to `latency.log` in the data folder.
enum LatencyLog {
    static let url: URL? = {
        let environment = ProcessInfo.processInfo.environment
        guard environment["TINYBRAIN_HEADLESS_TESTS"] == nil,
              environment["XCTestConfigurationFilePath"] == nil else { return nil }
        let root = environment["TINYBRAIN_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("tinyBrain", isDirectory: true)
        return root.appendingPathComponent("latency.log")
    }()

    static func append(_ line: String) {
        guard let url else { return }
        let data = Data((ISO8601DateFormatter().string(from: Date()) + " " + line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}
