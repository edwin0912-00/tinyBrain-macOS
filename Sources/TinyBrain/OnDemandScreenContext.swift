import AppKit
import Carbon
import ApplicationServices
import CoreGraphics
import CoreText
import Foundation
import ScreenCaptureKit
import TinyBrainCore
import Vision

// MARK: - Failure Reasons

public enum ScreenCaptureFailureReason: Error, Equatable, Sendable, CustomStringConvertible {
    case missingScreenCapturePermission
    case missingAccessibilityPermission
    case systemBusy(String)
    case sessionInactive(String)
    case noFrontmostApplication
    case appNotAllowed(bundleID: String)
    case sensitiveAppDenied(bundleID: String)
    case noActiveWindowFound
    case ambiguousActiveWindow(count: Int)
    case secureWindowOrField
    case terminalWindowOrUnknown
    case knownSecretDetected(marker: String)
    case browserPrivacyPolicyDenied(ScreenContextDenialReason)
    case browserAutomationPermissionRequired(String)
    case windowOffscreenOrMinimized
    case emptyCapturedText
    case ocrRecognitionFailed(String)
    case unsupportedLanguage(String)
    case frontmostAppChanged
    case cancelled

    public var description: String {
        switch self {
        case .missingScreenCapturePermission:
            return "Потрібен дозвіл «Запис екрана» (Screen Recording)"
        case .missingAccessibilityPermission:
            return "Потрібен дозвіл Accessibility (Універсальний доступ)"
        case .systemBusy(let reason):
            return "Система зайнята: \(reason)"
        case .sessionInactive(let reason):
            return "Сеанс неактивний: \(reason)"
        case .noFrontmostApplication:
            return "Немає активної програми"
        case .appNotAllowed(let bundleID):
            return "Програма \(bundleID) не в списку дозволених"
        case .sensitiveAppDenied(let bundleID):
            return "Захищена програма відхилена політикою приватності: \(bundleID)"
        case .noActiveWindowFound:
            return "Активне вікно не знайдено"
        case .ambiguousActiveWindow(let count):
            return "Знайдено кілька (\(count)) відповідних вікон — неоднозначність"
        case .secureWindowOrField:
            return "Поле або вікно містить пароль чи конфіденційні дані"
        case .terminalWindowOrUnknown:
            return "Термінал у вікні або його приватність не перевірена"
        case .knownSecretDetected(let marker):
            return "Виявлено маркер секрету: \(marker)"
        case .browserPrivacyPolicyDenied(let denial):
            return "Браузерна політика приватності: \(denial.rawValue)"
        case .browserAutomationPermissionRequired(let id):
            return "Потрібен окремий дозвіл Автоматизація для \(id). tinyBrain → Налаштування → Підказки → Програми та винятки."
        case .windowOffscreenOrMinimized:
            return "Вікно згорнуте або за межами екрана"
        case .emptyCapturedText:
            return "Не вдалося отримати текст з вікна"
        case .ocrRecognitionFailed(let msg):
            return "Помилка оптичного розпізнавання (OCR): \(msg)"
        case .unsupportedLanguage(let lang):
            return "Непідтримувана мова розпізнавання: \(lang)"
        case .frontmostAppChanged:
            return "Активна програма змінилася під час захоплення"
        case .cancelled:
            return "Операцію скасовано"
        }
    }
}

// MARK: - Provenance and Structured Conversation Models

public struct MessageProvenance: Codable, Equatable, Sendable {
    public var sourceMethod: ScreenCaptureMethod
    public var lineRange: ClosedRange<Int>?
    public var citationQuote: String
    public var confidence: Float?

    public init(
        sourceMethod: ScreenCaptureMethod,
        lineRange: ClosedRange<Int>? = nil,
        citationQuote: String,
        confidence: Float? = nil
    ) {
        self.sourceMethod = sourceMethod
        self.lineRange = lineRange
        self.citationQuote = citationQuote
        self.confidence = confidence
    }
}

public struct ObservedMessage: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    /// Optical or accessibility observation of a speaker label (e.g. "@creator", "Alice").
    /// Invariant: This is an observed UI label, NOT a verified cryptographic or user identity.
    public var speakerObservation: String?
    public var text: String
    public var timestampObservation: String?
    public var isDraft: Bool
    public var provenance: MessageProvenance

    public init(
        id: String = UUID().uuidString,
        speakerObservation: String? = nil,
        text: String,
        timestampObservation: String? = nil,
        isDraft: Bool = false,
        provenance: MessageProvenance
    ) {
        self.id = id
        self.speakerObservation = speakerObservation
        self.text = text
        self.timestampObservation = timestampObservation
        self.isDraft = isDraft
        self.provenance = provenance
    }
}

public struct EditableDraftContext: Codable, Equatable, Sendable {
    public var text: String
    public var placeholder: String?
    public var isMultiline: Bool
    public var elementRole: String?
    public var elementFrame: CGRect?

    public init(
        text: String,
        placeholder: String? = nil,
        isMultiline: Bool = false,
        elementRole: String? = nil,
        elementFrame: CGRect? = nil
    ) {
        self.text = text
        self.placeholder = placeholder
        self.isMultiline = isMultiline
        self.elementRole = elementRole
        self.elementFrame = elementFrame
    }
}

public struct ScreenContextProvenance: Codable, Equatable, Sendable {
    public var bundleID: String
    public var appName: String
    public var windowID: UInt32
    public var windowTitle: String
    public var windowFrame: CGRect
    public var browserURL: URL?
    public var browserPrivateWindowKnown: Bool?
    public var isBrowserPrivateWindow: Bool?
    public var method: ScreenCaptureMethod
    public var observedAt: Date
    public var contentHash: String
    public var isTruncated: Bool
    public var characterCount: Int
    public var citations: [String]

    public init(
        bundleID: String,
        appName: String,
        windowID: UInt32,
        windowTitle: String,
        windowFrame: CGRect,
        browserURL: URL? = nil,
        browserPrivateWindowKnown: Bool? = nil,
        isBrowserPrivateWindow: Bool? = nil,
        method: ScreenCaptureMethod,
        observedAt: Date = Date(),
        contentHash: String,
        isTruncated: Bool = false,
        characterCount: Int,
        citations: [String] = []
    ) {
        self.bundleID = bundleID
        self.appName = appName
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.windowFrame = windowFrame
        self.browserURL = browserURL
        self.browserPrivateWindowKnown = browserPrivateWindowKnown
        self.isBrowserPrivateWindow = isBrowserPrivateWindow
        self.method = method
        self.observedAt = observedAt
        self.contentHash = contentHash
        self.isTruncated = isTruncated
        self.characterCount = characterCount
        self.citations = citations
    }
}

public struct StructuredConversationContext: Codable, Equatable, Sendable {
    public var topicOrTitle: String?
    public var messages: [ObservedMessage]
    public var editableDraft: EditableDraftContext?
    public var provenance: ScreenContextProvenance

    public var surroundingMessages: [ObservedMessage] {
        messages.filter { !$0.isDraft }
    }

    public init(
        topicOrTitle: String? = nil,
        messages: [ObservedMessage],
        editableDraft: EditableDraftContext? = nil,
        provenance: ScreenContextProvenance
    ) {
        self.topicOrTitle = topicOrTitle
        self.messages = messages
        self.editableDraft = editableDraft
        self.provenance = provenance
    }
}

public struct OnDemandScreenResult: Equatable, Sendable {
    public var rawObservation: ScreenObservation
    public var conversationContext: StructuredConversationContext
    public var provenance: ScreenContextProvenance

    public init(
        rawObservation: ScreenObservation,
        conversationContext: StructuredConversationContext,
        provenance: ScreenContextProvenance
    ) {
        self.rawObservation = rawObservation
        self.conversationContext = conversationContext
        self.provenance = provenance
    }
}

// MARK: - Synthetic Fixtures for Deterministic & Negative Testing

public struct SyntheticElementFixture: Sendable, Equatable {
    public var role: String
    public var subrole: String?
    public var value: String?
    public var placeholder: String?
    public var frame: CGRect
    public var title: String?
    public var isSecure: Bool
    public var children: [SyntheticElementFixture]

    public init(
        role: String,
        subrole: String? = nil,
        value: String? = nil,
        placeholder: String? = nil,
        frame: CGRect = .zero,
        title: String? = nil,
        isSecure: Bool = false,
        children: [SyntheticElementFixture] = []
    ) {
        self.role = role
        self.subrole = subrole
        self.value = value
        self.placeholder = placeholder
        self.frame = frame
        self.title = title
        self.isSecure = isSecure
        self.children = children
    }
}

public struct SyntheticWindowFixture: Sendable, Equatable {
    public var bundleID: String
    public var appName: String
    public var windowID: UInt32
    public var windowTitle: String
    public var frame: CGRect
    public var isOnScreen: Bool
    public var browserURL: URL?
    public var privateWindowKnown: Bool?
    public var isPrivateWindow: Bool?
    public var rootElement: SyntheticElementFixture?
    public var rawScreenText: String?
    public var ocrImage: CGImage?
    public var ocrLanguages: [String]

    public init(
        bundleID: String,
        appName: String,
        windowID: UInt32 = 101,
        windowTitle: String,
        frame: CGRect = CGRect(x: 0, y: 0, width: 1200, height: 800),
        isOnScreen: Bool = true,
        browserURL: URL? = nil,
        privateWindowKnown: Bool? = nil,
        isPrivateWindow: Bool? = nil,
        rootElement: SyntheticElementFixture? = nil,
        rawScreenText: String? = nil,
        ocrImage: CGImage? = nil,
        ocrLanguages: [String] = ["en-US", "uk-UA"]
    ) {
        self.bundleID = bundleID
        self.appName = appName
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.frame = frame
        self.isOnScreen = isOnScreen
        self.browserURL = browserURL
        self.privateWindowKnown = privateWindowKnown
        self.isPrivateWindow = isPrivateWindow
        self.rootElement = rootElement
        self.rawScreenText = rawScreenText
        self.ocrImage = ocrImage
        self.ocrLanguages = ocrLanguages
    }
}

// MARK: - Browser Metadata Helper

public enum BrowserMetadataHelper {
    public static let knownBrowserBundleFragments: [String] = [
        "com.apple.safari", "com.google.chrome", "org.mozilla.firefox", "com.microsoft.edgemac",
        "com.brave.browser", "company.thebrowser.browser", "com.operasoftware.opera",
        "com.vivaldi.vivaldi", "com.duckduckgo.macos.browser", "com.kagi.kagimacos"
    ]

    public static func isKnownBrowser(bundleID: String) -> Bool {
        let lower = bundleID.lowercased()
        return knownBrowserBundleFragments.contains { lower.contains($0) }
    }

    /// Unknown apps that advertise web URL handling cannot be treated as text editors:
    /// no adapter can prove whether their active window is private.
    public static func isUnverifiedBrowser(bundleID: String, bundleURL: URL?) -> Bool {
        guard !isKnownBrowser(bundleID: bundleID) else { return false }
        let lower = bundleID.lowercased()
        if lower.contains("browser") || lower.contains("firefox") || lower.contains("chromium") { return true }
        guard let bundleURL, let types = Bundle(url: bundleURL)?.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] else {
            return false
        }
        return types.contains { type in
            let schemes = type["CFBundleURLSchemes"] as? [String] ?? []
            return schemes.contains { ["http", "https"].contains($0.lowercased()) }
        }
    }

    /// Evaluates browser context according to strict fail-closed privacy policy.
    /// Unverifiable or private windows are explicitly denied.
    public static func inspectBrowser(
        bundleID: String,
        windowTitle: String,
        axWindow: AXUIElement?,
        appAllowed: Bool,
        windowID: UInt32
    ) -> Result<ScreenContextMetadata, ScreenCaptureFailureReason> {
        let isBrowser = isKnownBrowser(bundleID: bundleID)
        guard isBrowser else {
            // Non-browser app metadata
            let meta = ScreenContextMetadata(
                bundleID: bundleID,
                windowID: windowID,
                secureField: false,
                appAllowed: appAllowed
            )
            return evaluateMetadata(meta)
        }

        var privateKnown: Bool?
        var isPrivate: Bool?
        var detectedURL: URL?

        if let targetID = browserModeQueryTarget(bundleID) {
            guard browserAutomationPermissionGranted(targetID) else {
                return .failure(.browserAutomationPermissionRequired(targetID))
            }
            // Both installed Chrome and Arc dictionaries expose mode and active-tab URL.
            if let result = queryBrowserModeAndURL(targetID) {
                if result.mode == "normal" {
                    privateKnown = true
                    isPrivate = false
                    detectedURL = result.url
                } else if result.mode == "incognito" {
                    privateKnown = true
                    isPrivate = true
                    detectedURL = result.url
                } else {
                    // Unknown mode string: fail closed!
                    privateKnown = false
                    isPrivate = nil
                }
            } else {
                // Automation permission denied, scripting error, or unverifiable browser mode
                privateKnown = false
                isPrivate = nil
            }
        } else {
            // Generic or unsupported browser where mode cannot be verified via supported API:
            // Fail closed as required by ACCEPTANCE, ROOT-REVIEW-1, and ROOT-CAPTURE-FOLLOWUP. Window title absence does NOT prove normal mode!
            privateKnown = false
            isPrivate = nil
        }

        let metadata = ScreenContextMetadata(
            bundleID: bundleID,
            windowID: windowID,
            browserURL: detectedURL,
            privateWindowKnown: privateKnown,
            isPrivateWindow: isPrivate,
            secureField: false,
            appAllowed: appAllowed
        )

        return evaluateMetadata(metadata)
    }

    /// Evaluates synthetic browser window fixture
    public static func inspectSyntheticBrowser(
        fixture: SyntheticWindowFixture,
        appAllowed: Bool
    ) -> Result<ScreenContextMetadata, ScreenCaptureFailureReason> {
        let isBrowser = isKnownBrowser(bundleID: fixture.bundleID)
            || fixture.browserURL != nil
            || fixture.privateWindowKnown != nil
            || fixture.isPrivateWindow != nil

        guard isBrowser else {
            let meta = ScreenContextMetadata(
                bundleID: fixture.bundleID,
                windowID: fixture.windowID,
                secureField: fixture.rootElement?.isSecure ?? false,
                appAllowed: appAllowed
            )
            return evaluateMetadata(meta)
        }

        let metadata = ScreenContextMetadata(
            bundleID: fixture.bundleID,
            windowID: fixture.windowID,
            browserURL: fixture.browserURL,
            privateWindowKnown: fixture.privateWindowKnown,
            isPrivateWindow: fixture.isPrivateWindow,
            secureField: fixture.rootElement?.isSecure ?? false,
            appAllowed: appAllowed
        )
        return evaluateMetadata(metadata)
    }

    private static func evaluateMetadata(_ metadata: ScreenContextMetadata) -> Result<ScreenContextMetadata, ScreenCaptureFailureReason> {
        let decision = ScreenContextPolicy.eligibility(for: metadata)
        switch decision {
        case .allow:
            return .success(metadata)
        case .deny(let reason):
            return .failure(.browserPrivacyPolicyDenied(reason))
        }
    }

    private static func extractURLFromAX(window: AXUIElement) -> URL? {
        // Look for address bar in toolbar
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, "AXURL" as CFString, &value) == .success,
           let urlString = value as? String, let url = URL(string: urlString) {
            return url
        }
        // Breadth-first search for text field with http/https value
        var queue = [window]
        var visited = 0
        while !queue.isEmpty && visited < 40 {
            let current = queue.removeFirst()
            visited += 1
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(current, kAXRoleAttribute as CFString, &roleRef) == .success,
               let role = roleRef as? String,
               role == (kAXTextFieldRole as String) || role == "AXComboBox" {
                var valRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(current, kAXValueAttribute as CFString, &valRef) == .success,
                   let text = valRef as? String {
                    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleaned.hasPrefix("http://") || cleaned.hasPrefix("https://"), let url = URL(string: cleaned) {
                        return url
                    }
                    if cleaned.contains(".") && !cleaned.contains(" ") && !cleaned.contains("\n"),
                       let url = URL(string: "https://" + cleaned) {
                        return url
                    }
                }
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(current, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                queue.append(contentsOf: children.prefix(10))
            }
        }
        return nil
    }

    static func browserModeQueryTarget(_ id:String) -> String? {
        ["com.google.Chrome","company.thebrowser.Browser"].first { $0.caseInsensitiveCompare(id) == .orderedSame }
    }

    static func browserAutomationPermissionGranted(_ id:String) -> Bool {
        guard let id=browserModeQueryTarget(id) else { return false }
        let target=NSAppleEventDescriptor(bundleIdentifier:id)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc,typeWildCard,typeWildCard,false) == noErr
    }

    /// Explicit UI action only. Never called by background capture or suggestions.
    static func requestBrowserAutomationPermission(_ id:String) -> Bool {
        guard let id=browserModeQueryTarget(id) else { return false }
        let target=NSAppleEventDescriptor(bundleIdentifier:id)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc,typeWildCard,typeWildCard,true) == noErr
    }

    private static func queryBrowserModeAndURL(_ id:String) -> (mode: String, url: URL?)? {
        guard let id=browserModeQueryTarget(id), browserAutomationPermissionGranted(id) else { return nil }
        let delimiter = "___TBRN_CHROME_DELIMITER___"
        let scriptSource = """
        tell application id "\(id)"
            if not (exists front window) then return "error:no_window"
            set wMode to mode of front window
            if wMode is not "normal" then return wMode & "\(delimiter)"
            set tUrl to URL of active tab of front window
            return wMode & "\(delimiter)" & tUrl
        end tell
        """
        guard let appleScript = NSAppleScript(source: scriptSource) else { return nil }
        var errorDict: NSDictionary?
        let descriptor = appleScript.executeAndReturnError(&errorDict)
        guard errorDict == nil, let stringValue = descriptor.stringValue else { return nil }
        guard let range = stringValue.range(of: delimiter) else { return nil }
        let mode = String(stringValue[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let urlStr = String(stringValue[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (mode: mode, url: URL(string: urlStr))
    }
}

// MARK: - Conversation Context Parser

public enum ConversationContextParser {
    public static let maxMessages = 50
    public static let maxMessageCharacters = 2_000
    public static let maxTotalCharacters = 12_000
    public static let maxCitations = 20

    /// Parses raw OCR or AX text into structured conversation messages and reply draft.
    public static func parse(
        rawText: String,
        provenance: ScreenContextProvenance,
        focusedDraft: EditableDraftContext? = nil
    ) -> StructuredConversationContext {
        let lines = rawText.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        var parsedMessages: [ObservedMessage] = []
        var detectedDraft: EditableDraftContext? = focusedDraft
        var citations: [String] = []
        var topic: String?
        var totalLength = 0
        var isTruncated = false

        let replyPlaceholders = [
            "add comment", "reply to", "add a reply", "напишіть коментар", "введіть відповідь",
            "leave a comment", "send a message", "type a message", "write a reply"
        ]

        var currentSpeaker: String?
        var currentBodyLines: [String] = []
        var currentTimestamp: String?
        var currentStartLine = 0

        func flushCurrentMessage(endLine: Int) {
            let bodyText = currentBodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bodyText.isEmpty else {
                currentSpeaker = nil
                currentBodyLines.removeAll()
                currentTimestamp = nil
                return
            }

            let boundedBody = String(bodyText.prefix(maxMessageCharacters))
            if bodyText.count > maxMessageCharacters {
                isTruncated = true
            }

            totalLength += boundedBody.count
            if totalLength > maxTotalCharacters {
                isTruncated = true
                return
            }

            let citationQuote = String(boundedBody.prefix(120))
            if citations.count < maxCitations {
                citations.append(citationQuote)
            }

            let message = ObservedMessage(
                id: UUID().uuidString,
                speakerObservation: currentSpeaker,
                text: boundedBody,
                timestampObservation: currentTimestamp,
                isDraft: false,
                provenance: MessageProvenance(
                    sourceMethod: provenance.method,
                    lineRange: currentStartLine...max(currentStartLine, endLine),
                    citationQuote: citationQuote,
                    confidence: 0.95
                )
            )
            parsedMessages.append(message)

            currentSpeaker = nil
            currentBodyLines.removeAll()
            currentTimestamp = nil
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.isEmpty {
                i += 1
                continue
            }

            let lower = line.lowercased()

            // Check if this line indicates an editable reply box placeholder
            if replyPlaceholders.contains(where: { lower.contains($0) }) {
                flushCurrentMessage(endLine: i)
                // Look ahead for user typed draft text
                var draftLines: [String] = []
                var j = i + 1
                while j < lines.count {
                    let dLine = lines[j]
                    if !dLine.isEmpty && !replyPlaceholders.contains(where: { dLine.lowercased().contains($0) }) {
                        draftLines.append(dLine)
                    }
                    j += 1
                }
                let draftText = draftLines.joined(separator: "\n")
                if detectedDraft == nil {
                    detectedDraft = EditableDraftContext(
                        text: draftText,
                        placeholder: line,
                        isMultiline: draftLines.count > 1,
                        elementRole: "AXTextField"
                    )
                }
                break
            }

            // Detect observed speaker label
            // Pattern 1: Starts with @ (e.g. @username or @username:)
            // Pattern 2: "User Name:" or "Speaker:"
            let isAtSpeaker = line.hasPrefix("@") && line.count < 60 && !line.contains(" ")
            let isColonSpeaker = line.contains(":") && line.split(separator: ":").first?.count ?? 100 < 40 && !line.hasPrefix("http")

            if isAtSpeaker {
                flushCurrentMessage(endLine: i - 1)
                currentSpeaker = line
                currentStartLine = i
            } else if isColonSpeaker, let colonIdx = line.firstIndex(of: ":") {
                flushCurrentMessage(endLine: i - 1)
                currentSpeaker = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                currentStartLine = i
                let afterColon = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                if !afterColon.isEmpty {
                    currentBodyLines.append(afterColon)
                }
            } else if lower.contains("ago") || lower.contains("reply") || lower.contains("likes") || lower.contains("yesterday") {
                // Timestamp or engagement metadata line
                currentTimestamp = line
            } else {
                if topic == nil && currentSpeaker == nil && parsedMessages.isEmpty {
                    topic = line
                } else {
                    currentBodyLines.append(line)
                }
            }

            i += 1
        }
        flushCurrentMessage(endLine: lines.count - 1)

        // Keep at most maxMessages
        if parsedMessages.count > maxMessages {
            parsedMessages = Array(parsedMessages.prefix(maxMessages))
            isTruncated = true
        }

        var updatedProvenance = provenance
        updatedProvenance.isTruncated = isTruncated || provenance.isTruncated
        updatedProvenance.citations = citations
        updatedProvenance.characterCount = totalLength

        return StructuredConversationContext(
            topicOrTitle: topic ?? provenance.windowTitle,
            messages: parsedMessages,
            editableDraft: detectedDraft,
            provenance: updatedProvenance
        )
    }

    /// Parses synthetic AX element tree into StructuredConversationContext
    public static func parseSyntheticTree(
        root: SyntheticElementFixture,
        provenance: ScreenContextProvenance
    ) -> StructuredConversationContext {
        var messages: [ObservedMessage] = []
        var draft: EditableDraftContext?
        var citations: [String] = []
        var isTruncated = false

        func walk(_ element: SyntheticElementFixture) {
            let role = element.role
            let lowerPlaceholder = (element.placeholder ?? "").lowercased()

            if role == "AXTextField" || role == "AXTextArea" || lowerPlaceholder.contains("comment") || lowerPlaceholder.contains("reply") {
                if draft == nil {
                    draft = EditableDraftContext(
                        text: element.value ?? "",
                        placeholder: element.placeholder,
                        isMultiline: role == "AXTextArea",
                        elementRole: role,
                        elementFrame: element.frame
                    )
                }
            } else if let val = element.value, !val.isEmpty {
                let quote = String(val.prefix(120))
                if citations.count < maxCitations {
                    citations.append(quote)
                }
                let msg = ObservedMessage(
                    id: UUID().uuidString,
                    speakerObservation: element.title,
                    text: String(val.prefix(maxMessageCharacters)),
                    timestampObservation: nil,
                    isDraft: false,
                    provenance: MessageProvenance(
                        sourceMethod: provenance.method,
                        citationQuote: quote,
                        confidence: 1.0
                    )
                )
                messages.append(msg)
                if val.count > maxMessageCharacters {
                    isTruncated = true
                }
            }

            for child in element.children {
                walk(child)
            }
        }

        walk(root)

        var updatedProvenance = provenance
        updatedProvenance.citations = citations
        updatedProvenance.isTruncated = isTruncated || provenance.isTruncated

        return StructuredConversationContext(
            topicOrTitle: provenance.windowTitle,
            messages: messages,
            editableDraft: draft,
            provenance: updatedProvenance
        )
    }
}

// MARK: - Main On-Demand Screen Context Controller

@MainActor
public final class OnDemandScreenContext: NSObject, ObservableObject {
    @Published public private(set) var lastResult: OnDemandScreenResult?
    @Published public private(set) var lastFailureReason: ScreenCaptureFailureReason?
    @Published public private(set) var status: String = "Готово до запиту"

    public var workloadBusy: () -> Bool = { false }

    private static let hardDeniedBundleFragments = [
        "1password", "agilebits", "bitwarden", "lastpass", "dashlane", "keychainaccess",
        "com.apple.passwords", "com.apple.terminal", "iterm", "warp", "wezterm", "alacritty",
        "tinyvoice", "com.aed.whisper"
    ]

    private var sessionActive = true
    private var captureGeneration: UInt64 = 0

    public override init() {
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(sessionPaused), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(sessionPaused), name: NSWorkspace.screensDidSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(sessionResumed), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(sessionResumed), name: NSWorkspace.screensDidWakeNotification, object: nil)
    }

    @objc private func sessionPaused() {
        sessionActive = false
        status = "Пауза: сеанс заблоковано"
    }

    @objc private func sessionResumed() {
        sessionActive = true
        status = "Готово до запиту"
    }

    // MARK: - Live On-Demand Capture API

    /// Captures active visible window on demand for global reply.
    /// Does NOT run persistent background capture.
    public func captureActiveVisibleWindow(
        allowedBundleIDs: Set<String>,
        allowlist:TargetAllowlistConfig? = nil,
        requestedLanguages: [String] = ["en-US", "uk-UA"]
    ) async -> Result<OnDemandScreenResult, ScreenCaptureFailureReason> {
        // 1. Permission checks
        guard CGPreflightScreenCaptureAccess() else {
            let failure = ScreenCaptureFailureReason.missingScreenCapturePermission
            lastFailureReason = failure
            status = failure.description
            return .failure(failure)
        }
        guard AXIsProcessTrusted() else {
            let failure = ScreenCaptureFailureReason.missingAccessibilityPermission
            lastFailureReason = failure
            status = failure.description
            return .failure(failure)
        }

        // 2. Session and workload guards
        guard sessionActive else {
            let failure = ScreenCaptureFailureReason.sessionInactive("екран заблоковано")
            lastFailureReason = failure
            return .failure(failure)
        }
        guard !workloadBusy() else {
            let failure = ScreenCaptureFailureReason.systemBusy("основне навантаження активне")
            lastFailureReason = failure
            return .failure(failure)
        }
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            let failure = ScreenCaptureFailureReason.systemBusy("високе теплове навантаження")
            lastFailureReason = failure
            return .failure(failure)
        default:
            break
        }

        // 3. Frontmost application inspection
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let bundleID = app.bundleIdentifier, !bundleID.isEmpty else {
            let failure = ScreenCaptureFailureReason.noFrontmostApplication
            lastFailureReason = failure
            return .failure(failure)
        }

        let lowerBundle = bundleID.lowercased()
        if BrowserMetadataHelper.isUnverifiedBrowser(bundleID: bundleID, bundleURL: app.bundleURL) {
            let failure = ScreenCaptureFailureReason.browserPrivacyPolicyDenied(.browserPrivacyUnknown)
            lastFailureReason = failure
            return .failure(failure)
        }
        if Self.hardDeniedBundleFragments.contains(where: lowerBundle.contains) {
            let failure = ScreenCaptureFailureReason.sensitiveAppDenied(bundleID: bundleID)
            lastFailureReason = failure
            return .failure(failure)
        }

        let isAllowed = allowlist.map { $0.isAllowed(bundleID:bundleID,appName:app.localizedName ?? bundleID) == .allowed }
            ?? allowedBundleIDs.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
        guard isAllowed else {
            let failure = ScreenCaptureFailureReason.appNotAllowed(bundleID: bundleID)
            lastFailureReason = failure
            return .failure(failure)
        }

        // 4. AX Window inspection
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.25)
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
              let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() else {
            let failure = ScreenCaptureFailureReason.noActiveWindowFound
            lastFailureReason = failure
            return .failure(failure)
        }
        let axWindow = windowRef as! AXUIElement
        guard TerminalWindowSafety.isSafe(axWindow) else {
            lastFailureReason = .terminalWindowOrUnknown
            return .failure(.terminalWindowOrUnknown)
        }

        var titleRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef)
        let rawTitle = (titleRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if KnownSecretFilter.check(rawTitle) != .allow {
            let failure = ScreenCaptureFailureReason.knownSecretDetected(marker: "Заголовок вікна")
            lastFailureReason = failure
            return .failure(failure)
        }

        // Check for secure / credential elements in focus
        if isFocusedElementSecure(pid: app.processIdentifier) {
            let failure = ScreenCaptureFailureReason.secureWindowOrField
            lastFailureReason = failure
            return .failure(failure)
        }

        // 5. ScreenCaptureKit window match & real windowID
        captureGeneration &+= 1
        let currentCaptureGen = captureGeneration

        guard let resolvedWindowID = AutocompleteController.resolveWindowID(pid: app.processIdentifier, axWindow: axWindow) else {
            let failure = ScreenCaptureFailureReason.noActiveWindowFound
            lastFailureReason = failure
            return .failure(failure)
        }

        let shareableContent: SCShareableContent
        do {
            try Task.checkCancellation()
            shareableContent = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch is CancellationError {
            let failure = ScreenCaptureFailureReason.cancelled
            lastFailureReason = failure
            return .failure(failure)
        } catch {
            let failure = ScreenCaptureFailureReason.noActiveWindowFound
            lastFailureReason = failure
            return .failure(failure)
        }

        // Revalidate frontmost app after await
        guard let currentApp = NSWorkspace.shared.frontmostApplication,
              currentApp.processIdentifier == app.processIdentifier else {
            let failure = ScreenCaptureFailureReason.frontmostAppChanged
            lastFailureReason = failure
            return .failure(failure)
        }

        guard let scWindow = shareableContent.windows.first(where: {
            $0.windowID == resolvedWindowID && $0.isOnScreen && $0.owningApplication?.processID == app.processIdentifier
        }) else {
            let failure = ScreenCaptureFailureReason.noActiveWindowFound
            lastFailureReason = failure
            return .failure(failure)
        }

        // 6. Browser privacy gate with real scWindow.windowID
        let browserEval = BrowserMetadataHelper.inspectBrowser(
            bundleID: bundleID,
            windowTitle: rawTitle,
            axWindow: axWindow,
            appAllowed: isAllowed,
            windowID: scWindow.windowID
        )
        guard case .success(let browserMeta) = browserEval else {
            if case .failure(let failure) = browserEval {
                lastFailureReason = failure
                return .failure(failure)
            }
            return .failure(.browserPrivacyPolicyDenied(.browserPrivacyUnknown))
        }

        // 7. Window screenshot capture
        let width = max(1, scWindow.frame.width)
        let height = max(1, scWindow.frame.height)
        let scale = min(1.0, 2048.0 / max(width, height))
        let config = SCStreamConfiguration()
        config.width = max(1, Int(width * scale))
        config.height = max(1, Int(height * scale))
        config.showsCursor = false
        config.capturesAudio = false

        let image: CGImage
        do {
            try Task.checkCancellation()
            image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: scWindow),
                configuration: config
            )
        } catch is CancellationError {
            let failure = ScreenCaptureFailureReason.cancelled
            lastFailureReason = failure
            return .failure(failure)
        } catch {
            let failure = ScreenCaptureFailureReason.ocrRecognitionFailed(error.localizedDescription)
            lastFailureReason = failure
            return .failure(failure)
        }

        // Revalidate frontmost app and window identity after screenshot capture await
        guard let postCaptureApp = NSWorkspace.shared.frontmostApplication,
              postCaptureApp.processIdentifier == app.processIdentifier else {
            let failure = ScreenCaptureFailureReason.frontmostAppChanged
            lastFailureReason = failure
            return .failure(failure)
        }

        var postCaptureWindowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &postCaptureWindowRef) == .success,
              let postCaptureWindowRef, CFGetTypeID(postCaptureWindowRef) == AXUIElementGetTypeID() else {
            let failure = ScreenCaptureFailureReason.frontmostAppChanged
            lastFailureReason = failure
            return .failure(failure)
        }
        let postCaptureAXWindow = postCaptureWindowRef as! AXUIElement
        guard TerminalWindowSafety.isSafe(postCaptureAXWindow) else {
            lastFailureReason = .terminalWindowOrUnknown
            return .failure(.terminalWindowOrUnknown)
        }
        guard let postCaptureWinID = AutocompleteController.resolveWindowID(pid: app.processIdentifier, axWindow: postCaptureAXWindow),
              postCaptureWinID == scWindow.windowID else {
            let failure = ScreenCaptureFailureReason.frontmostAppChanged
            lastFailureReason = failure
            return .failure(failure)
        }

        // 8. Vision OCR off MainActor
        let ocrResult: (text: String, lines: [(text: String, bounds: CGRect, confidence: Float)])
        do {
            ocrResult = try await Task.detached(priority: .userInitiated) {
                try Self.performOCR(on: image, languages: requestedLanguages)
            }.value
        } catch let failure as ScreenCaptureFailureReason {
            lastFailureReason = failure
            return .failure(failure)
        } catch {
            let failure = ScreenCaptureFailureReason.ocrRecognitionFailed(error.localizedDescription)
            lastFailureReason = failure
            return .failure(failure)
        }

        // Revalidate frontmost application, active window, and browser mode after OCR
        guard let postOCRApp = NSWorkspace.shared.frontmostApplication,
              postOCRApp.processIdentifier == app.processIdentifier else {
            let failure = ScreenCaptureFailureReason.frontmostAppChanged
            lastFailureReason = failure
            return .failure(failure)
        }

        var postOCRWindowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &postOCRWindowRef) == .success,
              let postOCRWindowRef, CFGetTypeID(postOCRWindowRef) == AXUIElementGetTypeID() else {
            let failure = ScreenCaptureFailureReason.noActiveWindowFound
            lastFailureReason = failure
            return .failure(failure)
        }
        let postOCRAXWindow = postOCRWindowRef as! AXUIElement
        guard TerminalWindowSafety.isSafe(postOCRAXWindow) else {
            lastFailureReason = .terminalWindowOrUnknown
            return .failure(.terminalWindowOrUnknown)
        }
        guard let postOCRWinID = AutocompleteController.resolveWindowID(pid: app.processIdentifier, axWindow: postOCRAXWindow),
              postOCRWinID == scWindow.windowID else {
            let failure = ScreenCaptureFailureReason.frontmostAppChanged
            lastFailureReason = failure
            return .failure(failure)
        }
        var postOCRTitleRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(postOCRAXWindow, kAXTitleAttribute as CFString, &postOCRTitleRef)
        let postOCRTitle = (postOCRTitleRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !rawTitle.isEmpty && !postOCRTitle.isEmpty && postOCRTitle != rawTitle {
            let failure = ScreenCaptureFailureReason.frontmostAppChanged
            lastFailureReason = failure
            return .failure(failure)
        }

        let postOCREval = BrowserMetadataHelper.inspectBrowser(
            bundleID: bundleID,
            windowTitle: postOCRTitle,
            axWindow: postOCRAXWindow,
            appAllowed: isAllowed,
            windowID: scWindow.windowID
        )
        guard case .success(let postOCRBrowserMeta) = postOCREval else {
            let failure = ScreenCaptureFailureReason.browserPrivacyPolicyDenied(.browserPrivacyUnknown)
            lastFailureReason = failure
            return .failure(failure)
        }
        if browserMeta.browserURL != postOCRBrowserMeta.browserURL ||
            browserMeta.isPrivateWindow != postOCRBrowserMeta.isPrivateWindow ||
            browserMeta.privateWindowKnown != postOCRBrowserMeta.privateWindowKnown {
            let failure = ScreenCaptureFailureReason.frontmostAppChanged
            lastFailureReason = failure
            return .failure(failure)
        }

        if KnownSecretFilter.check(ocrResult.text) != .allow {
            let failure = ScreenCaptureFailureReason.knownSecretDetected(marker: "Текст розпізнавання")
            lastFailureReason = failure
            return .failure(failure)
        }

        guard !ocrResult.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let failure = ScreenCaptureFailureReason.emptyCapturedText
            lastFailureReason = failure
            return .failure(failure)
        }

        // 9. Structured conversation context construction
        let contentHash = ScreenObservation.hash(ocrResult.text)
        let provenance = ScreenContextProvenance(
            bundleID: bundleID,
            appName: app.localizedName ?? bundleID,
            windowID: scWindow.windowID,
            windowTitle: rawTitle,
            windowFrame: scWindow.frame,
            browserURL: browserMeta.browserURL,
            browserPrivateWindowKnown: browserMeta.privateWindowKnown,
            isBrowserPrivateWindow: browserMeta.isPrivateWindow,
            method: .ocr,
            observedAt: Date(),
            contentHash: contentHash,
            characterCount: ocrResult.text.count
        )

        let conversation = ConversationContextParser.parse(
            rawText: ocrResult.text,
            provenance: provenance
        )

        let observation = ScreenObservation(
            bundleID: bundleID,
            appName: app.localizedName ?? bundleID,
            windowID: scWindow.windowID,
            windowTitle: rawTitle,
            text: ocrResult.text,
            method: .ocr,
            generation: currentCaptureGen,
            isTruncated: conversation.provenance.isTruncated
        )

        let result = OnDemandScreenResult(
            rawObservation: observation,
            conversationContext: conversation,
            provenance: conversation.provenance
        )

        self.lastResult = result
        self.lastFailureReason = nil
        self.status = "Розпізнано \(conversation.surroundingMessages.count) повідомлень"
        return .success(result)
    }

    // MARK: - Synthetic Fixture Capture API (for Tests & Isolated Environments)

    /// Captures and extracts conversation context from a synthetic fixture.
    /// Fully evaluates all privacy policies, secret filters, bounds, and OCR.
    public func captureContext(
        from fixture: SyntheticWindowFixture,
        allowedBundleIDs: Set<String>,
        allowlist:TargetAllowlistConfig? = nil,
        requestedLanguages: [String] = ["en-US", "uk-UA"]
    ) -> Result<OnDemandScreenResult, ScreenCaptureFailureReason> {
        let lowerBundle = fixture.bundleID.lowercased()

        // 1. Sensitive app guard
        if Self.hardDeniedBundleFragments.contains(where: lowerBundle.contains) {
            let failure = ScreenCaptureFailureReason.sensitiveAppDenied(bundleID: fixture.bundleID)
            lastFailureReason = failure
            return .failure(failure)
        }

        // 2. Allowlist guard
        let isAllowed = allowlist.map { $0.isAllowed(bundleID:fixture.bundleID) == .allowed }
            ?? allowedBundleIDs.contains { $0.caseInsensitiveCompare(fixture.bundleID) == .orderedSame }
        guard isAllowed else {
            let failure = ScreenCaptureFailureReason.appNotAllowed(bundleID: fixture.bundleID)
            lastFailureReason = failure
            return .failure(failure)
        }

        // 3. Secret markers in title
        if KnownSecretFilter.check(fixture.windowTitle) != .allow {
            let failure = ScreenCaptureFailureReason.knownSecretDetected(marker: "Заголовок")
            lastFailureReason = failure
            return .failure(failure)
        }

        // 4. Whole-window security check: a permitted composer can share its
        // window with a credential field that the OCR image would also include.
        if Self.containsSensitiveSyntheticElement(fixture.rootElement) {
            let failure = ScreenCaptureFailureReason.secureWindowOrField
            lastFailureReason = failure
            return .failure(failure)
        }

        // 5. Browser privacy evaluation
        let browserResult = BrowserMetadataHelper.inspectSyntheticBrowser(
            fixture: fixture,
            appAllowed: isAllowed
        )
        guard case .success(let browserMeta) = browserResult else {
            if case .failure(let failure) = browserResult {
                lastFailureReason = failure
                return .failure(failure)
            }
            return .failure(.browserPrivacyPolicyDenied(.browserPrivacyUnknown))
        }

        // 6. On-screen check
        guard fixture.isOnScreen else {
            let failure = ScreenCaptureFailureReason.windowOffscreenOrMinimized
            lastFailureReason = failure
            return .failure(failure)
        }

        // 7. Text extraction: Vision OCR if image provided, or raw text fixture
        var extractedText = fixture.rawScreenText ?? ""
        var method: ScreenCaptureMethod = .ocr

        if let image = fixture.ocrImage {
            do {
                let ocr = try Self.performOCR(on: image, languages: requestedLanguages)
                extractedText = ocr.text
            } catch let failure as ScreenCaptureFailureReason {
                lastFailureReason = failure
                return .failure(failure)
            } catch {
                let failure = ScreenCaptureFailureReason.ocrRecognitionFailed(error.localizedDescription)
                lastFailureReason = failure
                return .failure(failure)
            }
        } else if fixture.rootElement != nil {
            method = .ax
        }

        // 8. Secret filter on captured text
        if KnownSecretFilter.check(extractedText) != .allow {
            let failure = ScreenCaptureFailureReason.knownSecretDetected(marker: "Текст")
            lastFailureReason = failure
            return .failure(failure)
        }

        // 9. Empty text check
        if extractedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && fixture.rootElement == nil {
            let failure = ScreenCaptureFailureReason.emptyCapturedText
            lastFailureReason = failure
            return .failure(failure)
        }

        // 10. Structured conversation parsing
        let contentHash = ScreenObservation.hash(extractedText)
        let provenance = ScreenContextProvenance(
            bundleID: fixture.bundleID,
            appName: fixture.appName,
            windowID: fixture.windowID,
            windowTitle: fixture.windowTitle,
            windowFrame: fixture.frame,
            browserURL: browserMeta.browserURL,
            browserPrivateWindowKnown: browserMeta.privateWindowKnown,
            isBrowserPrivateWindow: browserMeta.isPrivateWindow,
            method: method,
            observedAt: Date(),
            contentHash: contentHash,
            characterCount: extractedText.count
        )

        let conversation: StructuredConversationContext
        if let root = fixture.rootElement {
            conversation = ConversationContextParser.parseSyntheticTree(root: root, provenance: provenance)
        } else {
            conversation = ConversationContextParser.parse(rawText: extractedText, provenance: provenance)
        }

        let observation = ScreenObservation(
            bundleID: fixture.bundleID,
            appName: fixture.appName,
            windowID: fixture.windowID,
            windowTitle: fixture.windowTitle,
            text: extractedText,
            method: method,
            generation: 1,
            isTruncated: conversation.provenance.isTruncated
        )

        let result = OnDemandScreenResult(
            rawObservation: observation,
            conversationContext: conversation,
            provenance: conversation.provenance
        )

        self.lastResult = result
        self.lastFailureReason = nil
        self.status = "Успішно отримано \(conversation.surroundingMessages.count) повідомлень"
        return .success(result)
    }

    private static func containsSensitiveSyntheticElement(_ element: SyntheticElementFixture?) -> Bool {
        guard let element else { return false }
        let labels = [element.subrole, element.title, element.placeholder].compactMap { $0 }
        return element.isSecure
            || TerminalWindowSafety.isSensitiveContainer(role: element.role, labels: labels)
            || element.children.contains { containsSensitiveSyntheticElement($0) }
    }

    // MARK: - Native Vision OCR Engine

    nonisolated public static func performOCR(
        on image: CGImage,
        languages: [String] = ["en-US", "uk-UA"]
    ) throws -> (text: String, lines: [(text: String, bounds: CGRect, confidence: Float)]) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true

        let supported: [String]
        do {
            supported = try request.supportedRecognitionLanguages()
        } catch {
            throw ScreenCaptureFailureReason.ocrRecognitionFailed("Не вдалося отримати підтримувані мови OCR: \(error.localizedDescription)")
        }

        for lang in languages {
            let targetBase = lang.split(separator: "-").first.map(String.init)?.lowercased() ?? lang.lowercased()
            let isLangSupported = supported.contains { sup in
                if sup.caseInsensitiveCompare(lang) == .orderedSame {
                    return true
                }
                let supBase = sup.split(separator: "-").first.map(String.init)?.lowercased() ?? sup.lowercased()
                // Match if both specify the same base language subtag and neither is empty
                return !targetBase.isEmpty && supBase == targetBase
            }
            guard isLangSupported else {
                throw ScreenCaptureFailureReason.unsupportedLanguage(lang)
            }
        }
        request.recognitionLanguages = languages

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])

        guard let results = request.results else {
            return ("", [])
        }

        let sorted = results.sorted {
            abs($0.boundingBox.maxY - $1.boundingBox.maxY) > 0.02
                ? $0.boundingBox.maxY > $1.boundingBox.maxY
                : $0.boundingBox.minX < $1.boundingBox.minX
        }

        var lines: [(text: String, bounds: CGRect, confidence: Float)] = []
        for obs in sorted {
            if let candidate = obs.topCandidates(1).first {
                lines.append((text: candidate.string, bounds: obs.boundingBox, confidence: candidate.confidence))
            }
        }

        let joinedText = lines.map(\.text).joined(separator: "\n")
        return (joinedText, lines)
    }

    // MARK: - Private Accessibility Helpers

    private func isFocusedElementSecure(pid: pid_t) -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var focusedRef: CFTypeRef?
        let axStatus = AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard axStatus == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            // Fail closed: if AX query fails, treat as secure / disallowed
            return true
        }
        let element = focusedRef as! AXUIElement
        var elPID: pid_t = 0
        guard AXUIElementGetPid(element, &elPID) == .success, elPID == pid else {
            // Fail closed: PID mismatch or untrusted element, treat as secure / disallowed
            return true
        }

        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String {
            if role == "AXSecureTextField" { return true }
        }
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String {
            if subrole == "AXSecureTextField" { return true }
        }

        let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute].compactMap { attr -> String? in
            var val: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attr as CFString, &val) == .success ? val as? String : nil
        }.joined(separator: " ").lowercased()

        return ["password", "passcode", "passphrase", "credential", "пароль", "пін-код",
                "one-time code", "verification code", "код підтвердження"].contains { labels.contains($0) }
    }
}
