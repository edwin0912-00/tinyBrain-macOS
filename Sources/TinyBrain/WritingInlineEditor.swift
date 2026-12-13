import AppKit
import SwiftUI
import TinyBrainCore

// MARK: - WritingInlineTextView

/// Native NSTextView subclass providing inline ghost preview rendering at the caret,
/// responder-aware key event routing (Tab, Shift-Tab, Esc), and complete preservation
/// of native manual typing, text selection, and undo/redo stacks.
public final class WritingInlineTextView: NSTextView, NSTextViewDelegate {
    public var suggestion: String = "" {
        didSet {
            if oldValue != suggestion {
                needsDisplay = true
            }
        }
    }

    public var placeholder: String = "" {
        didSet {
            if oldValue != placeholder {
                needsDisplay = true
            }
        }
    }

    public var onAcceptWord: (() -> Void)?
    public var onAcceptAll: (() -> Void)?
    public var onDismissSuggestion: (() -> Void)?
    public var onTextChange: ((String) -> Void)?
    public var onSelectionChange: ((NSRange) -> Void)?
    public var onFnAction: ((AssistantAction) -> Void)?
    public var onCancelInFlight: (() -> Void)?
    public private(set) var isGesturePending: Bool = false {
        didSet {
            if oldValue != isGesturePending {
                needsDisplay = true
            }
        }
    }

    public var isProgrammaticUpdate: Bool = false
    public var isAudioRecordingBusyCheck: () -> Bool = { TinyVoiceActivity.isRecording() }

    private var gesture = AssistantShortcutGesture()
    var shortcutBinding: () -> AssistantShortcut = { AssistantShortcut.load() }
    private var timer: Task<Void, Never>?

    weak var coordinator: WritingInlineEditor.Coordinator?

    public convenience init() {
        self.init(frame: .zero)
    }

    public override convenience init(frame frameRect: NSRect) {
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(containerSize: NSSize(width: frameRect.width > 0 ? frameRect.width : 0, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)
        self.init(frame: frameRect, textContainer: textContainer)
    }

    public override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        isRichText = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        font = .systemFont(ofSize: 15)
        textColor = .labelColor
        backgroundColor = .clear
        drawsBackground = false
        textContainerInset = NSSize(width: 12, height: 12)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        textContainer?.widthTracksTextView = true
        setAccessibilityLabel("Редактор письма з інлайн-підказками")
    }

    // MARK: - Key & Gesture Event Interception

    public override func keyDown(with event: NSEvent) {
        if handleShortcut(with:event) { return }
        cancelGesture()

        // Do not intercept keystrokes during active input method (IME) composition
        if !hasMarkedText(), event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            // Escape (keyCode 53): cancel/dismiss active suggestion
            if event.keyCode == 53, !suggestion.isEmpty {
                dismissActiveSuggestion()
                return
            }

            // Tab (keyCode 48): accept word (Tab) or all (Shift-Tab)
            if event.keyCode == 48, !suggestion.isEmpty {
                let isShift = event.modifierFlags.contains(.shift)
                if isShift {
                    handleAcceptAll()
                } else {
                    handleAcceptWord()
                }
                return
            }
        }

        super.keyDown(with: event)
    }

    public override func flagsChanged(with event: NSEvent) {
        if !handleShortcut(with:event) { super.flagsChanged(with:event) }
    }


    public override func keyUp(with event:NSEvent) {
        if !handleShortcut(with:event) { super.keyUp(with:event) }
    }

    func handleShortcut(with event:NSEvent) -> Bool {
        let binding = shortcutBinding()
        guard Int64(event.keyCode) == binding.keyCode else { return false }
        guard !hasMarkedText(), !binding.conflictsWithTinyVoice(), !isAudioRecordingBusyCheck() else { cancelGesture(); return false }
        let type:CGEventType = event.type == .flagsChanged ? .flagsChanged : (event.type == .keyUp ? .keyUp : .keyDown)
        guard let observed = gesture.observe(type:type,keyCode:Int64(event.keyCode),flags:CGEventFlags(rawValue:UInt64(event.modifierFlags.rawValue)),at:event.timestamp,binding:binding) else { return false }
        switch observed {
        case .rejected: cancelGesture()
        case .pressed: isGesturePending = true
        case .released(let action):
            if let action {
                timer?.cancel()
                timer = nil
                isGesturePending = false
                dispatchFnAction(action)
            } else {
                timer?.cancel()
                timer = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(360))
                    guard !Task.isCancelled, let self else { return }
                    if let action = self.gesture.flush(at: ProcessInfo.processInfo.systemUptime) {
                        self.isGesturePending = false
                        self.dispatchFnAction(action)
                    } else {
                        self.isGesturePending = false
                    }
                }
            }
        }
        return true
    }

    public func cancelGesture() {
        gesture.cancel()
        timer?.cancel()
        timer = nil
        if isGesturePending {
            isGesturePending = false
        }
    }

    private func dispatchFnAction(_ action: AssistantAction) {
        guard !isAudioRecordingBusyCheck(), !hasMarkedText() else {
            cancelGesture()
            return
        }
        if let onFn = onFnAction ?? coordinator?.parent.onFnAction {
            onFn(action)
        }
    }

    public func dismissActiveSuggestion() {
        cancelGesture()
        fireCancelInFlight()
        guard !suggestion.isEmpty else { return }
        suggestion = ""
        coordinator?.parent.suggestion = ""
        if let onDismiss = onDismissSuggestion ?? coordinator?.parent.onDismissSuggestion {
            onDismiss()
        }
        needsDisplay = true
    }

    public func fireCancelInFlight() {
        if let onCancel = onCancelInFlight ?? coordinator?.parent.onCancelInFlight {
            onCancel()
        }
    }

    public func handleAcceptWord() {
        guard !suggestion.isEmpty else { return }
        if let onAccept = onAcceptWord ?? coordinator?.parent.onAcceptWord {
            onAccept()
        } else {
            acceptInlineWord()
        }
    }

    public func handleAcceptAll() {
        guard !suggestion.isEmpty else { return }
        if let onAccept = onAcceptAll ?? coordinator?.parent.onAcceptAll {
            onAccept()
        } else {
            acceptInlineAll()
        }
    }

    public func acceptInlineWord() {
        guard !suggestion.isEmpty else { return }
        let split = CompletionBlocks.nextWord(suggestion)
        let word = split.head
        let rest = split.rest

        insertInlineAcceptedText(word)

        suggestion = rest
        coordinator?.parent.text = string
        coordinator?.parent.suggestion = rest
        coordinator?.parent.onTextChange?(string)
        needsDisplay = true
    }

    public func acceptInlineAll() {
        guard !suggestion.isEmpty else { return }
        let all = suggestion

        insertInlineAcceptedText(all)

        suggestion = ""
        coordinator?.parent.text = string
        coordinator?.parent.suggestion = ""
        coordinator?.parent.onTextChange?(string)
        needsDisplay = true
    }

    /// Accepting a ghost is one explicit editor action, even when several
    /// accepts happen in the same run-loop turn. NSTextView otherwise folds
    /// adjacent programmatic inserts into a single automatic undo group.
    private func insertInlineAcceptedText(_ text: String) {
        let oldText = string
        let oldSelection = selectedRange()
        undoManager?.disableUndoRegistration()
        isProgrammaticUpdate = true
        insertText(text, replacementRange: oldSelection)
        isProgrammaticUpdate = false
        undoManager?.enableUndoRegistration()
        undoManager?.registerUndo(withTarget: self) { target in
            target.restoreInlineText(oldText, selection: oldSelection)
        }
        undoManager?.setActionName("Прийняти підказку")
    }

    private func restoreInlineText(_ text: String, selection: NSRange) {
        let inverseText = string
        let inverseSelection = selectedRange()
        undoManager?.disableUndoRegistration()
        isProgrammaticUpdate = true
        string = text
        setSelectedRange(selection)
        isProgrammaticUpdate = false
        undoManager?.enableUndoRegistration()
        undoManager?.registerUndo(withTarget: self) { target in
            target.restoreInlineText(inverseText, selection: inverseSelection)
        }
    }

    // MARK: - First Responder & Selection

    public override func setSelectedRange(_ charRange: NSRange, affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        if !isProgrammaticUpdate {
            cancelGesture()
            fireCancelInFlight()
        }
        super.setSelectedRange(charRange, affinity: affinity, stillSelecting: stillSelectingFlag)
    }

    public override func resignFirstResponder() -> Bool {
        if !isProgrammaticUpdate {
            dismissActiveSuggestion()
        }
        return super.resignFirstResponder()
    }

    // MARK: - Inline Ghost Drawing

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // 1. Draw placeholder if text is completely empty
        if string.isEmpty && !placeholder.isEmpty {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: 15),
                .foregroundColor: NSColor.placeholderTextColor
            ]
            let placeholderRect = NSRect(
                x: textContainerInset.width + 2,
                y: textContainerInset.height,
                width: bounds.width - (textContainerInset.width * 2),
                height: 24
            )
            (placeholder as NSString).draw(with: placeholderRect, options: [.usesLineFragmentOrigin], attributes: attributes)
        }

        // 2. Draw inline ghost suggestion next to caret
        if !suggestion.isEmpty,
           let window = window,
           selectedRange().length == 0,
           !hasMarkedText() {
            let screen = firstRect(forCharacterRange: selectedRange(), actualRange: nil)
            if screen.width > 0 || screen.height > 0 {
                let rect = convert(window.convertFromScreen(screen), from: nil)
                let nsString = string as NSString
                let loc = min(selectedRange().location, nsString.length)
                let remaining = nsString.substring(from: loc)
                let atEndOfLine = remaining.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                let y = atEndOfLine ? rect.minY : (rect.maxY + 3)
                let area = NSRect(
                    x: rect.minX + 2,
                    y: y,
                    width: max(30, bounds.width - rect.minX - 16),
                    height: max(20, bounds.height - y - 8)
                )

                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font ?? NSFont.systemFont(ofSize: 15),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
                (suggestion as NSString).draw(
                    with: area,
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: attributes
                )
            }
        }

        // 3. Draw visible gesture feedback indicator when Fn is armed/pending
        if isGesturePending,
           let window = window,
           selectedRange().length == 0,
           !hasMarkedText() {
            let screen = firstRect(forCharacterRange: selectedRange(), actualRange: nil)
            if screen.width > 0 || screen.height > 0 {
                let rect = convert(window.convertFromScreen(screen), from: nil)
                let badgeText = " [Fn…]"
                let badgeFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
                let badgeAttributes: [NSAttributedString.Key: Any] = [
                    .font: badgeFont,
                    .foregroundColor: NSColor.systemBlue
                ]
                let badgeArea = NSRect(
                    x: rect.minX + 2,
                    y: rect.minY - 2,
                    width: 60,
                    height: 16
                )
                (badgeText as NSString).draw(
                    with: badgeArea,
                    options: [.usesLineFragmentOrigin],
                    attributes: badgeAttributes
                )
            }
        }
    }
}

// MARK: - WritingInlineEditor (SwiftUI Representable)

/// Reusable editor component for WritingLab and AppModel integration.
///
/// Features:
/// - Inline ghost preview rendered at the active caret position in secondary label color.
/// - Responder-aware key routing: Tab accepts next word, Shift-Tab accepts all, Escape cancels.
/// - Retains native undo/redo stack, character insertion, and text selection.
/// - Zero unwanted document string corruption (ghost text is drawn, not inserted).
public struct WritingInlineEditor: NSViewRepresentable {
    @Binding public var text: String
    @Binding public var suggestion: String
    public var placeholder: String
    public var isEditable: Bool
    public var font: NSFont
    public var textColor: NSColor
    public var textContainerInset: NSSize
    public var minHeight: CGFloat
    public var onAcceptWord: (() -> Void)?
    public var onAcceptAll: (() -> Void)?
    public var onDismissSuggestion: (() -> Void)?
    public var onTextChange: ((String) -> Void)?
    public var onSelectionChange: ((NSRange) -> Void)?
    public var onFnAction: ((AssistantAction) -> Void)?
    public var onCancelInFlight: (() -> Void)?

    public init(
        text: Binding<String>,
        suggestion: Binding<String> = .constant(""),
        placeholder: String = "",
        isEditable: Bool = true,
        font: NSFont = .systemFont(ofSize: 15),
        textColor: NSColor = .labelColor,
        textContainerInset: NSSize = NSSize(width: 12, height: 12),
        minHeight: CGFloat = 180,
        onAcceptWord: (() -> Void)? = nil,
        onAcceptAll: (() -> Void)? = nil,
        onDismissSuggestion: (() -> Void)? = nil,
        onTextChange: ((String) -> Void)? = nil,
        onSelectionChange: ((NSRange) -> Void)? = nil,
        onFnAction: ((AssistantAction) -> Void)? = nil,
        onCancelInFlight: (() -> Void)? = nil
    ) {
        self._text = text
        self._suggestion = suggestion
        self.placeholder = placeholder
        self.isEditable = isEditable
        self.font = font
        self.textColor = textColor
        self.textContainerInset = textContainerInset
        self.minHeight = minHeight
        self.onAcceptWord = onAcceptWord
        self.onAcceptAll = onAcceptAll
        self.onDismissSuggestion = onDismissSuggestion
        self.onTextChange = onTextChange
        self.onSelectionChange = onSelectionChange
        self.onFnAction = onFnAction
        self.onCancelInFlight = onCancelInFlight
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let editor = WritingInlineTextView()
        editor.isEditable = isEditable
        editor.isSelectable = true
        editor.font = font
        editor.textColor = textColor
        editor.textContainerInset = textContainerInset
        editor.minSize = NSSize(width: 0, height: minHeight)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.string = text
        editor.suggestion = suggestion
        editor.placeholder = placeholder
        editor.onFnAction = onFnAction
        editor.onCancelInFlight = onCancelInFlight
        editor.onSelectionChange = onSelectionChange
        editor.coordinator = context.coordinator
        editor.delegate = context.coordinator
        context.coordinator.editor = editor

        scroll.documentView = editor
        return scroll
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let editor = nsView.documentView as? WritingInlineTextView else { return }

        editor.onFnAction = onFnAction
        editor.onCancelInFlight = onCancelInFlight
        editor.onSelectionChange = onSelectionChange

        if editor.string != text {
            editor.isProgrammaticUpdate = true
            let savedRange = editor.selectedRange()
            editor.string = text
            let currentLen = (text as NSString).length
            let safeLocation = min(savedRange.location, currentLen)
            editor.setSelectedRange(NSRange(location: safeLocation, length: 0))
            editor.isProgrammaticUpdate = false
        }

        if editor.suggestion != suggestion {
            editor.suggestion = suggestion
            editor.needsDisplay = true
        }

        if editor.placeholder != placeholder {
            editor.placeholder = placeholder
            editor.needsDisplay = true
        }

        if editor.isEditable != isEditable {
            editor.isEditable = isEditable
        }
    }

    // MARK: - Coordinator

    public final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: WritingInlineEditor
        weak var editor: WritingInlineTextView?

        init(_ parent: WritingInlineEditor) {
            self.parent = parent
        }

        public func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? WritingInlineTextView else { return }
            if !editor.isProgrammaticUpdate {
                editor.cancelGesture()
            }
            let current = editor.string
            if parent.text != current {
                parent.text = current
                parent.onTextChange?(current)
            }
        }

        public func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor = notification.object as? WritingInlineTextView else { return }
            guard !editor.isProgrammaticUpdate else { return }
            editor.cancelGesture()
            let range = editor.selectedRange()
            parent.onSelectionChange?(range)
            // Any user caret or selection change dismisses active ghost suggestion and cancels in-flight work
            if !editor.suggestion.isEmpty {
                editor.dismissActiveSuggestion()
            }
        }
    }
}

// MARK: - Controller & State Hook for AppModel Integration

/// Observable state manager for Writing inline editor integration.
/// Gives AppModel or WritingLab an easy controller pattern with explicit actions.
@MainActor
public final class WritingInlineEditorController: ObservableObject {
    @Published public var text: String
    @Published public var suggestion: String
    @Published public var origin: String
    @Published public var status: String
    @Published public var lastFnAction: AssistantAction?
    public var onFnAction: ((AssistantAction) -> Void)?

    public init(text: String = "", suggestion: String = "", origin: String = "", status: String = "") {
        self.text = text
        self.suggestion = suggestion
        self.origin = origin
        self.status = status
    }

    public func handleFnAction(_ action: AssistantAction) {
        lastFnAction = action
        switch action {
        case .complete:
            status = "Fn: запит на доповнення…"
        case .reply:
            status = "Fn×2: створення чернетки відповіді…"
        }
        onFnAction?(action)
    }

    public func acceptWord() {
        guard !suggestion.isEmpty else { return }
        let split = CompletionBlocks.nextWord(suggestion)
        text += split.head
        suggestion = split.rest
        if split.rest.isEmpty {
            origin = ""
        }
    }

    public func acceptAll() {
        guard !suggestion.isEmpty else { return }
        text += suggestion
        suggestion = ""
        origin = ""
    }

    public func dismiss() {
        suggestion = ""
        origin = ""
    }
}
