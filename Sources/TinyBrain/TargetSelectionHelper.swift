import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import Combine
import Foundation
import TinyBrainCore

// MARK: - 1. Allowlist Configuration

/// Inspect metadata only, never AXValue. A whole-window capture cannot safely
/// omit an embedded terminal, so an incomplete inspection also refuses capture.
enum TerminalWindowSafety {
    private static let editableRoles = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static func isTerminalContainer(role: String, labels: [String]) -> Bool {
        ["AXGroup", "AXScrollArea", "AXTextField", "AXTextArea", "AXWebArea", "AXWindow"].contains(role)
            && containsTerminalMetadata(labels)
    }
    static func containsTerminalMetadata(_ labels: [String]) -> Bool {
        labels.contains { label in
            let text = label.lowercased()
            return ["terminal", "термінал", "терминал", "xterm", "shell prompt"].contains(where: text.contains)
        }
    }

    static func isSensitiveContainer(role: String, labels: [String]) -> Bool {
        if role == "AXSecureTextField" || labels.contains("AXSecureTextField") { return true }
        if isTerminalContainer(role: role, labels: labels) { return true }
        guard editableRoles.contains(role) else { return false }
        return TargetResolver.looksCredentialRelated(
            TargetElementIdentity(role: role, elementDescription: labels.joined(separator: " "))
        )
    }

    static func acceptsMetadataResult(_ result: AXError, attribute: String, role: String, withinWebContent: Bool = false) -> Bool {
        [.success, .attributeUnsupported, .noValue].contains(result)
            // AppKit text views can report generic failure for an absent description.
            // Web containers, role/parent identity and IPC timeouts remain fail-closed.
            || (!withinWebContent && attribute == kAXDescriptionAttribute && result == .failure
                && ["AXTextArea", "AXTextField"].contains(role))
    }

    /// A permitted composer may share its window with a terminal. Only its own
    /// ancestor chain matters for field-only input; full-window capture uses isSafe.
    static func isFieldSafe(_ field:AXUIElement, window:AXUIElement?, rejectsWebContent:Bool=false) -> Bool {
        guard let window else { return false }
        if rejectsWebContent {
            var windowLabels:[String]=[]
            for name in [kAXTitleAttribute,kAXDescriptionAttribute,kAXIdentifierAttribute,kAXSubroleAttribute] {
                var value:CFTypeRef?
                let result=AXUIElementCopyAttributeValue(window,name as CFString,&value)
                if name == kAXTitleAttribute {
                    guard result == .success, let title=value as? String else { return false }
                    windowLabels.append(title)
                } else {
                    guard [.success,.attributeUnsupported,.noValue].contains(result) else { return false }
                    if let value=value as? String { windowLabels.append(value) }
                }
            }
            guard !isPrivateChatMetadata(windowLabels) else { return false }
        }
        var current=field
        var acceptedMissingDescription = false
        var withinWebContent = false
        // ponytail: bounded 64-ancestor RPC walk; batch metadata queries if IPC latency dominates.
        let deadline=ProcessInfo.processInfo.systemUptime+0.8
        for _ in 0..<64 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            if CFEqual(current,window) { return true }
            AXUIElementSetMessagingTimeout(current,0.05)
            var roleValue:CFTypeRef?
            guard AXUIElementCopyAttributeValue(current,kAXRoleAttribute as CFString,&roleValue) == .success,
                  let role=roleValue as? String else { return false }
            if role == "AXWebArea" {
                guard !acceptedMissingDescription else { return false }
                withinWebContent = true
            }
            if rejectsWebContent, role == "AXWebArea" { return false }
            var labels:[String]=[]
            let names=role == "AXWebArea" ? [kAXDescriptionAttribute,kAXIdentifierAttribute,kAXSubroleAttribute]
                : [kAXTitleAttribute,kAXDescriptionAttribute,kAXIdentifierAttribute,kAXSubroleAttribute]
            for name in names {
                var value:CFTypeRef?
                let result=AXUIElementCopyAttributeValue(current,name as CFString,&value)
                guard acceptsMetadataResult(result, attribute:name, role:role, withinWebContent:withinWebContent) else { return false }
                if result == .failure { acceptedMissingDescription = true }
                if let value=value as? String { labels.append(value) }
            }
            guard !isSensitiveContainer(role:role,labels:labels),
                  (!rejectsWebContent || !isPrivateChatMetadata(labels)) else { return false }
            var parent:CFTypeRef?
            guard AXUIElementCopyAttributeValue(current,kAXParentAttribute as CFString,&parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            current=parent as! AXUIElement
        }
        return false
    }

    static func isPrivateChatMetadata(_ labels:[String]) -> Bool {
        labels.contains { label in
            let normalized=label.lowercased().filter { $0.isLetter || $0.isNumber }
            return ["temporarychat","privatechat","incognito","тимчасовийчат","приватнийчат"].contains(where:normalized.contains)
        }
    }

    static func isSafe(_ window: AXUIElement?) -> Bool {
        guard let window else { return false }
        var pending: [(element: AXUIElement, withinWebContent: Bool)] = [(window, false)]
        var visited = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 0.2
        while let (element, webAncestor) = pending.popLast() {
            visited += 1
            guard visited <= 1024, ProcessInfo.processInfo.systemUptime < deadline else { return false }
            AXUIElementSetMessagingTimeout(element, 0.05)
            var roleValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element,kAXRoleAttribute as CFString,&roleValue) == .success,
                  let role = roleValue as? String else { return false }
            let withinWebContent = webAncestor || role == "AXWebArea"
            var labels: [String] = []
            let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, kAXSubroleAttribute]
                + (editableRoles.contains(role) ? [kAXPlaceholderValueAttribute] : [])
            for name in names {
                var value: CFTypeRef?
                let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
                guard acceptsMetadataResult(result, attribute:name, role:role, withinWebContent:withinWebContent) else { return false }
                if let label = value as? String { labels.append(label) }
            }
            guard !isSensitiveContainer(role:role,labels:labels) else { return false }
            var children: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
            switch result {
            case .success:
                guard let descendants = children as? [AXUIElement] else { return false }
                pending.append(contentsOf: descendants.map { ($0, withinWebContent) })
            case .attributeUnsupported, .noValue:
                guard ["AXButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXStaticText", "AXImage", "AXScrollBar", "AXRulerMarker", "AXValueIndicator", "AXTextField", "AXTextArea", "AXMenuItem"].contains(role) else { return false }
            default: return false
            }
        }
        return ProcessInfo.processInfo.systemUptime < deadline
    }
}

/// Configuration for application allowlist/blocklist.
/// Supports visible opt-in configuration for permitted apps while hard-excluding
/// sensitive applications (password managers, terminals, audio recorders).
public struct TargetAllowlistConfig: Equatable, Sendable {
    public var enabled: Bool
    public var allowedBundleIDs: Set<String>
    public var excludedBundleIDs: Set<String>
    public var allowVerifiedBrowsers: Bool
    public var allowAllNonSensitiveApps:Bool

    public static let defaultAllowedBundleIDs: Set<String> = [
        "com.apple.TextEdit",
        "com.apple.Notes",
        "com.apple.mail",
        "com.apple.safari",
        "com.google.chrome",
        "org.mozilla.firefox",
        "com.brave.browser",
        "company.thebrowser.browser",
        "com.microsoft.edgemac"
    ]

    public static let hardExcludedBundleFragments: [String] = [
        "tinybrain", "tinyvoice", "com.aed.whisper",
        "1password", "agilebits", "bitwarden", "lastpass", "dashlane",
        "keychainaccess", "com.apple.passwords",
        "com.apple.terminal", "iterm", "warp", "wezterm", "alacritty",
        "com.apple.screensharing", "rustdesk", "teamviewer", "anydesk", "remotedesktop",
        "com.apple.loginwindow", "com.apple.securityagent"
    ]

    public init(
        enabled: Bool = true,
        allowedBundleIDs: Set<String> = TargetAllowlistConfig.defaultAllowedBundleIDs,
        excludedBundleIDs: Set<String> = Set(TargetAllowlistConfig.hardExcludedBundleFragments),
        allowVerifiedBrowsers: Bool = false,
        allowAllNonSensitiveApps:Bool = false
    ) {
        self.enabled = enabled
        self.allowedBundleIDs = allowedBundleIDs
        self.excludedBundleIDs = excludedBundleIDs
        self.allowVerifiedBrowsers = allowVerifiedBrowsers
        self.allowAllNonSensitiveApps=allowAllNonSensitiveApps
    }

    public func isAllowed(bundleID: String, appName: String = "") -> TargetAllowlistVerdict {
        guard enabled else { return .deniedDisabled }
        let trimmedID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return .deniedEmptyBundleID }

        let combined = (trimmedID + " " + appName).lowercased()
        for fragment in excludedBundleIDs.union(Self.hardExcludedBundleFragments) {
            if combined.contains(fragment.lowercased()) {
                return .deniedExcluded(reason: "Application '\(appName.isEmpty ? trimmedID : appName)' is in the excluded/sensitive list")
            }
        }

        let isExplicitlyAllowed = allowedBundleIDs.contains {
            $0.caseInsensitiveCompare(trimmedID) == .orderedSame
        }
        guard allowAllNonSensitiveApps || isExplicitlyAllowed else {
            return .deniedNotInAllowlist(bundleID: trimmedID)
        }

        let isBrowser = BrowserMetadataHelper.isKnownBrowser(bundleID: trimmedID)
        if isBrowser && !allowVerifiedBrowsers {
            return .deniedExcluded(reason: "Browser automation is disabled in settings. Enable verified browser automation to allow.")
        }

        return .allowed
    }

    public mutating func add(bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        allowedBundleIDs.insert(trimmed)
        excludedBundleIDs=excludedBundleIDs.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
    }

    public mutating func remove(bundleID: String) {
        allowedBundleIDs = allowedBundleIDs.filter { $0.caseInsensitiveCompare(bundleID) != .orderedSame }
        let trimmed=bundleID.trimmingCharacters(in:.whitespacesAndNewlines)
        if !trimmed.isEmpty { excludedBundleIDs.insert(trimmed) }
    }

    public mutating func resetToDefaults() {
        allowedBundleIDs = Self.defaultAllowedBundleIDs
        excludedBundleIDs = Set(Self.hardExcludedBundleFragments)
        allowVerifiedBrowsers = false
        allowAllNonSensitiveApps=false
    }

    public static func load(
        from preferences: UserDefaults,
        key: String = "systemAutocompleteAllowedBundleIDs"
    ) -> TargetAllowlistConfig {
        let saved = preferences.stringArray(forKey: key)
        let list = saved != nil ? Set(saved!) : defaultAllowedBundleIDs
        let allowBrowsers = preferences.object(forKey: "systemAutocompleteAllowVerifiedBrowsers") as? Bool ?? false
        return TargetAllowlistConfig(
            enabled: preferences.object(forKey: "systemAutocompleteEnabled") as? Bool ?? true,
            allowedBundleIDs: list,
            excludedBundleIDs:Set(preferences.stringArray(forKey:"systemAutocompleteExcludedBundleIDs") ?? Array(hardExcludedBundleFragments)),
            allowVerifiedBrowsers: allowBrowsers,
            allowAllNonSensitiveApps:preferences.bool(forKey:"systemAutocompleteAllowAllNonSensitiveApps")
        )
    }

    public func save(
        to preferences: UserDefaults,
        key: String = "systemAutocompleteAllowedBundleIDs"
    ) {
        preferences.set(Array(allowedBundleIDs).sorted(), forKey: key)
        preferences.set(enabled, forKey: "systemAutocompleteEnabled")
        preferences.set(allowVerifiedBrowsers, forKey: "systemAutocompleteAllowVerifiedBrowsers")
        preferences.set(allowAllNonSensitiveApps,forKey:"systemAutocompleteAllowAllNonSensitiveApps")
        preferences.set(Array(excludedBundleIDs).sorted(),forKey:"systemAutocompleteExcludedBundleIDs")
    }
}

public enum TargetAllowlistVerdict: Equatable, Sendable {
    case allowed
    case deniedDisabled
    case deniedExcluded(reason: String)
    case deniedNotInAllowlist(bundleID: String)
    case deniedEmptyBundleID
}

@MainActor
public final class TargetAllowlistManager: ObservableObject {
    @Published public var config: TargetAllowlistConfig
    private let preferences: UserDefaults
    private let storageKey: String

    public init(
        preferences: UserDefaults = .standard,
        storageKey: String = "systemAutocompleteAllowedBundleIDs"
    ) {
        self.preferences = preferences
        self.storageKey = storageKey
        self.config = TargetAllowlistConfig.load(from: preferences, key: storageKey)
    }

    public func updateAllowedBundleIDs(_ list: Set<String>) {
        config.allowedBundleIDs = list
        config.save(to: preferences, key: storageKey)
    }

    public func add(_ bundleID: String) {
        config.add(bundleID: bundleID)
        config.save(to: preferences, key: storageKey)
    }

    public func remove(_ bundleID: String) {
        config.remove(bundleID: bundleID)
        config.save(to: preferences, key: storageKey)
    }

    public func setEnabled(_ value: Bool) {
        config.enabled = value
        config.save(to: preferences, key: storageKey)
    }

    public func setAllowVerifiedBrowsers(_ value: Bool) {
        config.allowVerifiedBrowsers = value
        config.save(to: preferences, key: storageKey)
    }

    public func setAllowAllNonSensitiveApps(_ value:Bool) {
        config.allowAllNonSensitiveApps=value
        config.save(to:preferences,key:storageKey)
    }
}

// MARK: - 2. Target Identity & Snapshotting

public struct TargetAppIdentity: Equatable, Hashable, Sendable {
    public let pid: pid_t
    public let bundleID: String
    public let appName: String

    public init(pid: pid_t, bundleID: String, appName: String) {
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
    }
}

struct AutomaticTargetContext: Equatable, Sendable {
    let bundleID: String
    let windowID: UInt32
    let windowTitle: String?
    let browserURL: URL?

    init(bundleID: String, windowID: UInt32, windowTitle: String? = nil, browserURL: URL? = nil) {
        self.bundleID = bundleID; self.windowID = windowID
        self.windowTitle = windowTitle; self.browserURL = browserURL
    }
}

enum AutomaticPreviewState: Equatable, Sendable {
    case idle
    case preparing
    case ready
    case cancelled
    case blocked

    var accessibilityLabel: String {
        switch self {
        case .idle: return "Автоматичний перегляд очікує"
        case .preparing: return "Готується підказка"
        case .ready: return "Підказка готова. Tab приймає слово, Shift-Tab — усе, Escape — приховує"
        case .cancelled: return "Підказку скасовано: ціль змінилася"
        case .blocked: return "Автоматичний перегляд заблоковано для цього поля або локального джерела"
        }
    }
}

enum AutocompleteInputPolicy {
    static func shouldScheduleTypingPreview(keyCode: Int64, flags: CGEventFlags, unicode: String) -> Bool {
        guard flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn]).isEmpty else {
            return false
        }
        guard ![Int64(kVK_Return), Int64(kVK_ANSI_KeypadEnter), Int64(kVK_Tab), Int64(kVK_Escape)].contains(keyCode) else {
            return false
        }
        if keyCode == Int64(kVK_Delete) || keyCode == Int64(kVK_ForwardDelete) { return true }
        return unicode.unicodeScalars.contains { !CharacterSet.controlCharacters.contains($0) }
    }

    static func shouldRepeatExplicitCompletion(armed: Bool, settingEnabled: Bool) -> Bool {
        armed && settingEnabled
    }
}

enum PreviewMotionPolicy {
    static func shouldAnimate(reduceMotion: Bool) -> Bool { !reduceMotion }
}

public struct TargetWindowIdentity: Equatable, Hashable, Sendable {
    public let windowID: UInt32
    public let windowTitle: String
    public let windowFrame: CGRect
    public let isFrontmost: Bool
    public let isBrowser: Bool
    public let browserURL: URL?
    public let isPrivateWindow: Bool?
    public let privateWindowKnown: Bool?

    public init(
        windowID: UInt32,
        windowTitle: String,
        windowFrame: CGRect = .zero,
        isFrontmost: Bool = true,
        isBrowser: Bool = false,
        browserURL: URL? = nil,
        isPrivateWindow: Bool? = nil,
        privateWindowKnown: Bool? = nil
    ) {
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.windowFrame = windowFrame
        self.isFrontmost = isFrontmost
        self.isBrowser = isBrowser
        self.browserURL = browserURL
        self.isPrivateWindow = isPrivateWindow
        self.privateWindowKnown = privateWindowKnown
    }
}

public struct TargetElementIdentity: Equatable, @unchecked Sendable {
    public let role: String
    public let subrole: String?
    public let identifier: String?
    public let title: String?
    public let placeholder: String?
    public let elementDescription: String?
    public let elementFrame: CGRect
    public let isFocused: Bool
    public let isEditable: Bool
    public let axElement: AXUIElement?

    public init(
        role: String = "AXTextField",
        subrole: String? = nil,
        identifier: String? = nil,
        title: String? = nil,
        placeholder: String? = nil,
        elementDescription: String? = nil,
        elementFrame: CGRect = .zero,
        isFocused: Bool = true,
        isEditable: Bool = true,
        axElement: AXUIElement? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.placeholder = placeholder
        self.elementDescription = elementDescription
        self.elementFrame = elementFrame
        self.isFocused = isFocused
        self.isEditable = isEditable
        self.axElement = axElement
    }

    public static func == (lhs: TargetElementIdentity, rhs: TargetElementIdentity) -> Bool {
        guard lhs.role == rhs.role,
              lhs.subrole == rhs.subrole,
              lhs.identifier == rhs.identifier,
              lhs.title == rhs.title,
              lhs.placeholder == rhs.placeholder,
              lhs.elementDescription == rhs.elementDescription,
              lhs.elementFrame == rhs.elementFrame,
              lhs.isFocused == rhs.isFocused,
              lhs.isEditable == rhs.isEditable else {
            return false
        }
        if let ax1 = lhs.axElement, let ax2 = rhs.axElement {
            return CFEqual(ax1, ax2)
        }
        return lhs.axElement == nil && rhs.axElement == nil
    }
}

public struct TargetContentSnapshot: Equatable, Sendable {
    public let textValue: String
    public let prefix: String
    public let after: String
    public let selectedRange: CFRange
    public let caretRect: CGRect
    public let isSecureField: Bool
    public let hasMarkedText: Bool

    public init(
        textValue: String,
        prefix: String,
        after: String,
        selectedRange: CFRange,
        caretRect: CGRect,
        isSecureField: Bool = false,
        hasMarkedText: Bool = false
    ) {
        self.textValue = textValue
        self.prefix = prefix
        self.after = after
        self.selectedRange = selectedRange
        self.caretRect = caretRect
        self.isSecureField = isSecureField
        self.hasMarkedText = hasMarkedText
    }

    public static func == (lhs: TargetContentSnapshot, rhs: TargetContentSnapshot) -> Bool {
        lhs.textValue == rhs.textValue
            && lhs.prefix == rhs.prefix
            && lhs.after == rhs.after
            && lhs.selectedRange.location == rhs.selectedRange.location
            && lhs.selectedRange.length == rhs.selectedRange.length
            && lhs.caretRect == rhs.caretRect
            && lhs.isSecureField == rhs.isSecureField
            && lhs.hasMarkedText == rhs.hasMarkedText
    }
}

public struct TargetSnapshot: Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let generationID: UInt64
    public let app: TargetAppIdentity
    public let window: TargetWindowIdentity
    public let element: TargetElementIdentity
    public let content: TargetContentSnapshot

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        generationID: UInt64 = 1,
        app: TargetAppIdentity,
        window: TargetWindowIdentity,
        element: TargetElementIdentity,
        content: TargetContentSnapshot
    ) {
        self.id = id
        self.timestamp = timestamp
        self.generationID = generationID
        self.app = app
        self.window = window
        self.element = element
        self.content = content
    }
}

// MARK: - 3. Target Resolution & Ambiguity Engine

public struct TargetCandidate: Equatable, Sendable {
    public let element: TargetElementIdentity
    public let content: TargetContentSnapshot
    public let isReplyTarget: Bool

    public init(
        element: TargetElementIdentity,
        content: TargetContentSnapshot,
        isReplyTarget: Bool = false
    ) {
        self.element = element
        self.content = content
        self.isReplyTarget = isReplyTarget
    }
}

public enum TargetResolutionResult: Equatable, Sendable {
    case resolved(TargetSnapshot)
    case needsUserFocus(reason: String)
    case ambiguous(candidatesCount: Int, reason: String)
    case denied(TargetDenialReason)
    case noTarget(reason: String)
}

public enum TargetDenialReason: Equatable, Sendable {
    case accessibilityNotGranted
    case appNotAllowed(bundleID: String)
    case sensitiveAppExcluded(bundleID: String)
    case secureField
    case secureEventInputActive
    case activeIMEComposition
    case browserPrivacyUnknown
    case privateBrowserWindow
    case browserURLInvalidOrSecret
    case tinyVoiceActive(reason: String)
}

public enum TargetResolver {
    /// Resolves target among candidates deterministically.
    /// Invariant: NEVER guesses when ambiguous. If multiple editable candidates exist
    /// without explicit focus or clear single reply target, asks user to focus.
    public static func resolveTarget(
        from candidates: [TargetCandidate],
        app: TargetAppIdentity,
        window: TargetWindowIdentity,
        allowlist: TargetAllowlistConfig,
        requireReplyTarget: Bool = false,
        generationID: UInt64 = 1,
        tinyVoiceBusy: Bool = false
    ) -> TargetResolutionResult {
        let verdict = allowlist.isAllowed(bundleID: app.bundleID, appName: app.appName)
        switch verdict {
        case .allowed:
            break
        case .deniedExcluded(let reason):
            return .denied(.sensitiveAppExcluded(bundleID: reason))
        case .deniedDisabled:
            return .denied(.appNotAllowed(bundleID: "Disabled"))
        case .deniedNotInAllowlist(let id):
            return .denied(.appNotAllowed(bundleID: id))
        case .deniedEmptyBundleID:
            return .denied(.appNotAllowed(bundleID: "Unknown"))
        }

        if tinyVoiceBusy {
            return .denied(.tinyVoiceActive(reason: "tinyVoice audio recording is active"))
        }

        if window.isBrowser {
            if window.privateWindowKnown == false || window.isPrivateWindow == nil {
                return .denied(.browserPrivacyUnknown)
            }
            if window.isPrivateWindow == true {
                return .denied(.privateBrowserWindow)
            }
            if let url = window.browserURL {
                let metadata = ScreenContextMetadata(
                    bundleID: app.bundleID,
                    windowID: window.windowID,
                    browserURL: url,
                    privateWindowKnown: window.privateWindowKnown,
                    isPrivateWindow: window.isPrivateWindow,
                    secureField: false,
                    appAllowed: true
                )
                if case .deny(let reason) = ScreenContextPolicy.eligibility(for: metadata) {
                    switch reason {
                    case .browserURLUnknown, .browserURLCredentials, .browserURLSecret:
                        return .denied(.browserURLInvalidOrSecret)
                    case .browserPrivacyUnknown:
                        return .denied(.browserPrivacyUnknown)
                    case .privateBrowserWindow:
                        return .denied(.privateBrowserWindow)
                    default:
                        return .denied(.browserURLInvalidOrSecret)
                    }
                }
            }
        }

        guard !candidates.isEmpty else {
            return .noTarget(reason: "No editable field found in active window")
        }

        var validCandidates: [TargetCandidate] = []
        var encounteredSecure = false
        var encounteredIME = false

        for candidate in candidates {
            if candidate.content.isSecureField || candidate.element.subrole == "AXSecureTextField" || looksCredentialRelated(candidate.element) {
                encounteredSecure = true
                continue
            }
            if candidate.content.hasMarkedText {
                encounteredIME = true
                continue
            }
            if candidate.element.isEditable {
                validCandidates.append(candidate)
            }
        }

        if validCandidates.isEmpty {
            if encounteredSecure {
                return .denied(.secureField)
            }
            if encounteredIME {
                return .denied(.activeIMEComposition)
            }
            return .noTarget(reason: "No valid editable non-secure field found")
        }

        let focusedCandidates = validCandidates.filter { $0.element.isFocused }
        if focusedCandidates.count == 1 {
            let candidate = focusedCandidates[0]
            let snapshot = TargetSnapshot(
                generationID: generationID,
                app: app,
                window: window,
                element: candidate.element,
                content: candidate.content
            )
            return .resolved(snapshot)
        } else if focusedCandidates.count > 1 {
            return .ambiguous(
                candidatesCount: focusedCandidates.count,
                reason: "Multiple editable fields claim active focus. Please focus your desired field."
            )
        }

        // None has active focus.
        if requireReplyTarget {
            let replyCandidates = validCandidates.filter { $0.isReplyTarget }
            if replyCandidates.count == 1 {
                let candidate = replyCandidates[0]
                let snapshot = TargetSnapshot(
                    generationID: generationID,
                    app: app,
                    window: window,
                    element: candidate.element,
                    content: candidate.content
                )
                return .resolved(snapshot)
            } else if replyCandidates.count > 1 {
                return .ambiguous(
                    candidatesCount: replyCandidates.count,
                    reason: "Multiple reply targets visible without active focus. Please click/focus your target."
                )
            }
        }

        if validCandidates.count == 1 {
            let candidate = validCandidates[0]
            let snapshot = TargetSnapshot(
                generationID: generationID,
                app: app,
                window: window,
                element: candidate.element,
                content: candidate.content
            )
            return .resolved(snapshot)
        }

        return .needsUserFocus(
            reason: "Multiple editable targets found (\(validCandidates.count)). Please click or focus your target field."
        )
    }

    public static func looksCredentialRelated(_ element: TargetElementIdentity) -> Bool {
        let markers = [
            "password", "passcode", "passphrase", "credential", "пароль", "пін-код",
            "one-time code", "verification code", "код підтвердження"
        ]
        let labels = [
            element.title,
            element.elementDescription,
            element.placeholder,
            element.identifier
        ].compactMap { $0?.lowercased() }.joined(separator: " ")
        return markers.contains(where: labels.contains)
    }
}

// MARK: - 4. Pre-insertion Recheck & Safety Validator

public enum InsertionValidationResult: Error, Equatable, Sendable {
    case valid
    case staleContent(expectedPrefix: String, actualPrefix: String)
    case staleSelection(expectedLocation: CFIndex, actualLocation: CFIndex)
    case focusChanged(reason: String)
    case appChanged(expectedPID: pid_t, actualPID: pid_t)
    case windowChanged(expectedWindowID: UInt32, actualWindowID: UInt32)
    case secureFieldDetected
    case activeIMECompositionDetected
    case tinyVoiceBusy
}

public enum TargetSafetyValidator {
    /// Strict pre-insertion verification: ensures same app, window, element, text, selection.
    /// If content is stale, IME active, field secure, or focus moved, insertion is REFUSED.
    public static func validateForInsertion(
        expected: TargetSnapshot,
        current: TargetSnapshot,
        tinyVoiceBusy: Bool = false
    ) -> InsertionValidationResult {
        if tinyVoiceBusy {
            return .tinyVoiceBusy
        }
        if current.content.isSecureField || current.element.subrole == "AXSecureTextField" {
            return .secureFieldDetected
        }
        if current.content.hasMarkedText {
            return .activeIMECompositionDetected
        }
        guard expected.app.pid == current.app.pid && expected.app.bundleID == current.app.bundleID else {
            return .appChanged(expectedPID: expected.app.pid, actualPID: current.app.pid)
        }
        guard expected.window.windowID == current.window.windowID else {
            return .windowChanged(expectedWindowID: expected.window.windowID, actualWindowID: current.window.windowID)
        }
        if expected.window.isBrowser || current.window.isBrowser {
            guard expected.window.isBrowser == current.window.isBrowser,
                  expected.window.browserURL != nil,
                  expected.window.browserURL == current.window.browserURL,
                  expected.window.privateWindowKnown == true,
                  current.window.privateWindowKnown == true,
                  expected.window.isPrivateWindow == false,
                  current.window.isPrivateWindow == false else {
                return .focusChanged(reason: "Browser context changed")
            }
        }
        guard expected.element.identifier == current.element.identifier else {
            return .focusChanged(reason: "Element identifier changed")
        }
        guard expected.element.role == current.element.role else {
            return .focusChanged(reason: "Element role changed from \(expected.element.role) to \(current.element.role)")
        }
        if let ax1 = expected.element.axElement, let ax2 = current.element.axElement, !CFEqual(ax1, ax2) {
            return .focusChanged(reason: "Active AXUIElement changed")
        }
        guard expected.content.textValue == current.content.textValue,
              expected.content.prefix == current.content.prefix,
              expected.content.after == current.content.after else {
            return .staleContent(expectedPrefix: expected.content.prefix, actualPrefix: current.content.prefix)
        }
        guard expected.content.selectedRange.location == current.content.selectedRange.location
                && expected.content.selectedRange.length == current.content.selectedRange.length else {
            return .staleSelection(
                expectedLocation: expected.content.selectedRange.location,
                actualLocation: current.content.selectedRange.location
            )
        }
        guard current.content.selectedRange.length == 0 else {
            return .staleSelection(
                expectedLocation: current.content.selectedRange.location,
                actualLocation: current.content.selectedRange.location + current.content.selectedRange.length
            )
        }
        return .valid
    }
}

public struct InsertionPlan: Equatable, Sendable {
    public let replaceCharacters: Int
    public let textToInsert: String
    public let utf16Chunks: [[UniChar]]
    public let resultingPrefix: String
    public let resultingSelection: CFRange

    public init(
        replaceCharacters: Int,
        textToInsert: String,
        utf16Chunks: [[UniChar]],
        resultingPrefix: String,
        resultingSelection: CFRange
    ) {
        self.replaceCharacters = replaceCharacters
        self.textToInsert = textToInsert
        self.utf16Chunks = utf16Chunks
        self.resultingPrefix = resultingPrefix
        self.resultingSelection = resultingSelection
    }

    public static func == (lhs: InsertionPlan, rhs: InsertionPlan) -> Bool {
        lhs.replaceCharacters == rhs.replaceCharacters
            && lhs.textToInsert == rhs.textToInsert
            && lhs.utf16Chunks == rhs.utf16Chunks
            && lhs.resultingPrefix == rhs.resultingPrefix
            && lhs.resultingSelection.location == rhs.resultingSelection.location
            && lhs.resultingSelection.length == rhs.resultingSelection.length
    }
}

public enum TargetInsertionPlanner {
    public static func planInsertion(
        expected: TargetSnapshot,
        current: TargetSnapshot,
        textToInsert: String,
        replaceCharacters: Int = 0,
        tinyVoiceBusy: Bool = false
    ) -> Result<InsertionPlan, InsertionValidationResult> {
        let validation = TargetSafetyValidator.validateForInsertion(
            expected: expected,
            current: current,
            tinyVoiceBusy: tinyVoiceBusy
        )
        guard validation == .valid else {
            return .failure(validation)
        }

        let clampedReplace = min(max(0, replaceCharacters), current.content.prefix.count)
        let removed = String(current.content.prefix.suffix(clampedReplace))
        let removedUTF16 = (removed as NSString).length
        let insertedUTF16 = (textToInsert as NSString).length

        let prefixBase = String(current.content.prefix.dropLast(clampedReplace))
        let resultingPrefix = prefixBase + textToInsert
        let newLocation = current.content.selectedRange.location - removedUTF16 + insertedUTF16
        let resultingSelection = CFRange(location: max(0, newLocation), length: 0)

        let chunks = CompletionBlocks.utf16Chunks(Array(textToInsert.utf16), chunkSize: 16)
        let plan = InsertionPlan(
            replaceCharacters: clampedReplace,
            textToInsert: textToInsert,
            utf16Chunks: chunks,
            resultingPrefix: resultingPrefix,
            resultingSelection: resultingSelection
        )
        return .success(plan)
    }

    /// Verifies that clipboard is NEVER corrupted during insertion planning or synthetic operations.
    public static func verifyClipboardSafety(
        pasteboard: NSPasteboard = .general,
        action: () throws -> Void
    ) rethrows -> Bool {
        let countBefore = pasteboard.changeCount
        try action()
        let countAfter = pasteboard.changeCount
        return countBefore == countAfter
    }
}

// MARK: - 5. Fn Gesture & Conflict Guard

public enum FnGuardStatus: Equatable, Sendable {
    case idle
    case pressing(downTime: TimeInterval)
    case pendingSecondTap(firstReleasedAt: TimeInterval)
    case disarmed(reason: String)
    case conflictTinyVoice(reason: String)
}

public enum FnGestureResult: Equatable, Sendable {
    case pressing
    case pendingSecondTap
    case trigger(AssistantAction)
    case cancelled(reason: String)
    case ignored
}

public struct FnConflictGuard {
    public private(set) var status: FnGuardStatus = .idle
    private var downTime: TimeInterval?
    private var pendingFirstRelease: TimeInterval?
    private let tapThreshold: TimeInterval
    private let doubleTapWindow: TimeInterval

    public init(
        tapThreshold: TimeInterval = 0.30,
        doubleTapWindow: TimeInterval = 0.35
    ) {
        self.tapThreshold = tapThreshold
        self.doubleTapWindow = doubleTapWindow
    }

    public static func tinyVoiceUsesFn(
        preferences: UserDefaults? = UserDefaults(suiteName: "com.aed.whisper")
    ) -> Bool {
        guard let voice = preferences else { return false }
        let key = voice.string(forKey: "trigger.key") ?? "fn"
        if key == "fn" { return true }
        if key == "custom" && voice.integer(forKey: "trigger.custom.keyCode") == 63 { return true }
        return false
    }

    public mutating func handleFlagsChanged(
        keyCode: Int64,
        flags: CGEventFlags,
        time: TimeInterval,
        tinyVoiceUsesFn: Bool,
        tinyVoiceBusy: Bool = false
    ) -> FnGestureResult {
        guard keyCode == 63 else {
            let nonShift = flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn])
            if !nonShift.isEmpty {
                cancel(reason: "Non-Fn modifiers active: \(nonShift.rawValue)")
                return .cancelled(reason: "Non-Fn modifiers active")
            }
            return .ignored
        }

        if tinyVoiceUsesFn {
            status = .conflictTinyVoice(reason: "Fn is configured for tinyVoice. tinyBrain yields to prevent shortcut collision.")
            cancel(reason: "Fn occupied by tinyVoice")
            return .cancelled(reason: "Fn occupied by tinyVoice")
        }

        if tinyVoiceBusy {
            status = .conflictTinyVoice(reason: "tinyVoice is actively recording. tinyBrain Fn is paused.")
            cancel(reason: "tinyVoice actively recording")
            return .cancelled(reason: "tinyVoice actively recording")
        }

        let modifiers = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        guard modifiers.isEmpty else {
            cancel(reason: "Fn pressed with macOS modifier combination")
            return .cancelled(reason: "macOS modifier combination active")
        }

        if flags.contains(.maskSecondaryFn) {
            if downTime == nil {
                downTime = time
                status = .pressing(downTime: time)
            }
            return .pressing
        } else {
            guard let start = downTime else {
                return .ignored
            }
            downTime = nil
            let heldDuration = time - start
            guard heldDuration >= 0, heldDuration < tapThreshold else {
                cancel(reason: "Fn held longer than \(tapThreshold)s (shortcut/modifier hold)")
                return .cancelled(reason: "Fn held (hold mode)")
            }

            if let prev = pendingFirstRelease, time - prev <= doubleTapWindow {
                pendingFirstRelease = nil
                status = .idle
                return .trigger(.reply)
            }

            pendingFirstRelease = time
            status = .pendingSecondTap(firstReleasedAt: time)
            return .pendingSecondTap
        }
    }

    public mutating func handleKeyDown(
        keyCode: Int64,
        flags: CGEventFlags = [],
        time: TimeInterval
    ) -> FnGestureResult {
        cancel(reason: "Intervening key down (keyCode \(keyCode))")
        return .cancelled(reason: "Intervening key down")
    }

    public mutating func flush(at time: TimeInterval) -> AssistantAction? {
        guard downTime == nil, let pending = pendingFirstRelease, time - pending >= doubleTapWindow else {
            return nil
        }
        pendingFirstRelease = nil
        status = .idle
        return .complete
    }

    public mutating func cancel(reason: String) {
        downTime = nil
        pendingFirstRelease = nil
        status = .disarmed(reason: reason)
    }

    public mutating func reset() {
        downTime = nil
        pendingFirstRelease = nil
        status = .idle
    }
}

// MARK: - 6. Explicit Acceptance Key Interpreter

public enum GhostKeyAction: Equatable, Sendable {
    case acceptWord(accepted: String, remainder: String)
    case acceptFull(accepted: String)
    case cancel(reason: String)
    case passThrough(reason: String)
    case dismiss(reason: String)
    case none
}

public enum GhostKeyInterpreter {
    /// Explicit acceptance rules:
    /// - Tab (keyCode 48, no Shift): accepts next word.
    /// - Shift+Tab (keyCode 48, Shift): accepts full suggestion.
    /// - Escape (keyCode 53): cancels suggestion.
    /// - Enter / Return (keyCode 36, 76): NEVER accepts. Passed through and dismisses suggestion.
    public static func interpret(
        keyCode: Int64,
        flags: CGEventFlags,
        suggestion: String?
    ) -> GhostKeyAction {
        guard let suggestion, !suggestion.isEmpty else {
            return .none
        }

        if keyCode == 53 {
            return .cancel(reason: "User pressed Escape")
        }

        if keyCode == 48 {
            let disallowed = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn])
            guard disallowed.isEmpty else { return .none }

            if flags.contains(.maskShift) {
                return .acceptFull(accepted: suggestion)
            } else {
                let split = CompletionBlocks.nextWord(suggestion)
                guard !split.head.isEmpty else {
                    return .cancel(reason: "No word to accept")
                }
                return .acceptWord(accepted: split.head, remainder: split.rest)
            }
        }

        if keyCode == 36 || keyCode == 76 {
            return .passThrough(reason: "Enter does not accept suggestion; dismisses ghost without insertion")
        }

        return .dismiss(reason: "Typing or navigation key dismissed ghost")
    }
}

// MARK: - 7. Multi-line Floating Ghost Preview Panel

@MainActor
public final class GhostPreviewController: ObservableObject {
    @Published public private(set) var isVisible: Bool = false
    @Published public private(set) var currentText: String = ""
    @Published public private(set) var lineCount: Int = 0
    @Published public private(set) var currentFrame: CGRect = .zero

    public let panel: NSPanel
    private let label: NSTextField

    public init() {
        self.panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.panel.level = .floating
        self.panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.panel.isOpaque = false
        self.panel.backgroundColor = .clear
        self.panel.hasShadow = true
        self.panel.ignoresMouseEvents = true
        self.panel.hidesOnDeactivate = false

        self.label = NSTextField(wrappingLabelWithString: "")
        self.label.isEditable = false
        self.label.isSelectable = false
        self.label.maximumNumberOfLines = 0
        self.label.lineBreakMode = .byWordWrapping
        self.label.usesSingleLineMode = false
        self.label.font = .systemFont(ofSize: 13, weight: .regular)
        self.label.textColor = .secondaryLabelColor
        self.label.wantsLayer = true
        self.label.layer?.cornerRadius = 8
        self.label.layer?.masksToBounds = true

        self.panel.contentView = label
    }

    public func show(
        text: String,
        caretRect: CGRect,
        fieldRect: CGRect? = nil,
        screenBounds: CGRect? = nil,
        asPill: Bool = true
    ) {
        let trimmed = text.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else {
            hide()
            return
        }

        self.currentText = trimmed
        let lines = trimmed.components(separatedBy: .newlines)
        self.lineCount = lines.count

        label.stringValue = trimmed
        label.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.95)
        label.drawsBackground = true

        let frame = Self.calculateFrame(
            text: trimmed,
            caretRect: caretRect,
            fieldRect: fieldRect,
            screenBounds: screenBounds ?? NSScreen.main?.visibleFrame,
            asPill: asPill || lineCount > 1
        )
        self.currentFrame = frame

        label.frame = CGRect(origin: .zero, size: frame.size)
        panel.setFrame(frame, display: true)
        if ProcessInfo.processInfo.environment["TINYBRAIN_HEADLESS_TESTS"] != "1" {
            panel.orderFrontRegardless()
        }
        isVisible = true
    }

    public func update(remainingText: String, caretRect: CGRect) {
        if remainingText.isEmpty {
            hide()
        } else {
            show(text: remainingText, caretRect: caretRect)
        }
    }

    public func hide() {
        panel.orderOut(nil)
        isVisible = false
        currentText = ""
        lineCount = 0
        currentFrame = .zero
    }

    public static func calculateFrame(
        text: String,
        caretRect: CGRect,
        fieldRect: CGRect? = nil,
        screenBounds: CGRect? = nil,
        asPill: Bool = true,
        maxWidth: CGFloat = 460
    ) -> CGRect {
        let dummy = NSTextField(wrappingLabelWithString: text)
        dummy.font = .systemFont(ofSize: 13, weight: .regular)
        dummy.maximumNumberOfLines = 0
        dummy.lineBreakMode = .byWordWrapping

        let horizontalPadding: CGFloat = 16
        let verticalPadding: CGFloat = 10
        let targetWidth = min(maxWidth, max(120, dummy.intrinsicContentSize.width + horizontalPadding))

        let fittingSize = dummy.sizeThatFits(NSSize(width: targetWidth - horizontalPadding, height: CGFloat.greatestFiniteMagnitude))
        let width = min(maxWidth, max(targetWidth, fittingSize.width + horizontalPadding))
        let height = max(max(caretRect.height, 22), fittingSize.height + verticalPadding)

        let originX: CGFloat
        let originY: CGFloat

        if asPill {
            originX = caretRect.minX
            originY = caretRect.maxY + 4
        } else {
            originX = caretRect.maxX + 2
            originY = caretRect.minY
        }

        var frame = CGRect(x: originX, y: originY, width: width, height: height)

        if let screen = screenBounds {
            if frame.maxX > screen.maxX {
                frame.origin.x = max(screen.minX, screen.maxX - frame.width - 4)
            }
            if frame.minX < screen.minX {
                frame.origin.x = screen.minX + 4
            }
            if frame.maxY > screen.maxY {
                frame.origin.y = max(screen.minY, caretRect.minY - frame.height - 4)
            }
            if frame.minY < screen.minY {
                frame.origin.y = screen.minY + 4
            }
        }

        return frame
    }
}

// MARK: - 8. Browser & TikTok Reply Target Helper

public enum BrowserTargetHelper {
    public static func resolveBrowserReplyTarget(
        candidates: [TargetCandidate],
        app: TargetAppIdentity,
        window: TargetWindowIdentity,
        allowlist: TargetAllowlistConfig,
        generationID: UInt64 = 1,
        tinyVoiceBusy: Bool = false
    ) -> TargetResolutionResult {
        guard window.isBrowser else {
            return TargetResolver.resolveTarget(
                from: candidates,
                app: app,
                window: window,
                allowlist: allowlist,
                requireReplyTarget: false,
                generationID: generationID,
                tinyVoiceBusy: tinyVoiceBusy
            )
        }

        return TargetResolver.resolveTarget(
            from: candidates,
            app: app,
            window: window,
            allowlist: allowlist,
            requireReplyTarget: true,
            generationID: generationID,
            tinyVoiceBusy: tinyVoiceBusy
        )
    }

    public static func isLikelyReplyField(
        role: String,
        title: String?,
        placeholder: String?,
        description: String?,
        identifier: String?
    ) -> Bool {
        guard ["AXTextField", "AXTextArea", "AXWebArea"].contains(role) else { return false }
        let combined = [title, placeholder, description, identifier]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        let replyMarkers = [
            "reply", "comment", "leave a comment", "add comment", "write a reply",
            "відповідь", "коментар", "залишити коментар", "додати коментар", "повідомлення",
            "message", "chat", "say something", "post"
        ]
        return replyMarkers.contains { combined.contains($0) }
    }
}
