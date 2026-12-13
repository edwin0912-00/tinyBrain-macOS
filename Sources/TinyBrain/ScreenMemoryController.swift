import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import ScreenCaptureKit
import TinyBrainCore
import Vision

@MainActor
public final class ScreenMemoryController: NSObject, ObservableObject {
    @Published public private(set) var enabled: Bool
    @Published public private(set) var status: String
    @Published public var excludedBundleIDs: [String] {
        didSet {
            preferences.set(excludedBundleIDs, forKey: Keys.excludedBundleIDs)
            guard oldValue != excludedBundleIDs else { return }
            invalidateJob()
            clearRetainedObservation()
            refreshPermissionStatus()
        }
    }
    @Published public private(set) var captureCount = 0
    @Published public private(set) var lastObservation: ScreenObservation?
    @Published public private(set) var isCapturing = false

    public var onObservation: ((ScreenObservation) -> Void)?
    public var workloadBusy: (() -> Bool) = { false }
    public var storageReady: () -> Bool = { true }

    private enum Keys {
        static let enabled = "continuousScreenCaptureEnabled"
        static let status = "continuousScreenCaptureStatus"
        static let excludedBundleIDs = "continuousScreenExcludedBundleIDs"
    }
    private static let interval: TimeInterval = 5
    private static let maxTextCharacters = 12_000
    private static let maxTitleCharacters = 500
    private static let maxImageDimension: CGFloat = 2_048
    private static let maxImagePixels: CGFloat = 3_000_000

    private struct Context {
        var pid: pid_t
        var bundleID: String
        var appName: String
        var title: String
        var frame: CGRect
        var axWindow: AXUIElement
        var window: SCWindow
    }

    private let preferences: UserDefaults
    private var timer: Timer?
    private var captureTask: Task<Void, Never>?
    private var pendingJob = false
    private var generation: UInt64 = 0
    private var sessionActive = true

    public init(preferences: UserDefaults = .standard, autoStart: Bool = true) {
        self.preferences = preferences
        enabled = preferences.object(forKey: Keys.enabled) as? Bool ?? false
        status = preferences.string(forKey: Keys.status) ?? "Екранна пам’ять вимкнена"
        excludedBundleIDs = preferences.stringArray(forKey: Keys.excludedBundleIDs) ?? []
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(sessionPaused), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(sessionPaused), name: NSWorkspace.screensDidSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(sessionResumed), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(sessionResumed), name: NSWorkspace.screensDidWakeNotification, object: nil)
        if autoStart { refreshPermissionStatus() }
    }

    public func setEnabled(_ value: Bool) {
        guard enabled != value else { refreshPermissionStatus(); return }
        enabled = value
        preferences.set(value, forKey: Keys.enabled)
        invalidateJob()
        if !value { clearRetainedObservation() }
        refreshPermissionStatus()
    }

    /// Call only from an explicit user action; automatic paths use preflight checks only.
    public func requestScreenPermission() {
        _ = CGRequestScreenCaptureAccess()
        refreshPermissionStatus()
    }

    public func refreshPermissionStatus() {
        guard enabled else {
            stopTimer(); clearRetainedObservation(); setStatus("Екранна пам’ять вимкнена"); return
        }
        guard storageReady() else {
            stopAndInvalidate("Зашифроване сховище недоступне; збір зупинено"); return
        }
        guard sessionActive else {
            stopAndInvalidate("Пауза: сеанс заблоковано або екран спить"); return
        }
        guard CGPreflightScreenCaptureAccess() else {
            stopAndInvalidate("Потрібен дозвіл «Запис екрана». Запит не відкривається автоматично."); return
        }
        guard AXIsProcessTrusted() else {
            stopAndInvalidate("Потрібен дозвіл Accessibility. Запит не відкривається автоматично."); return
        }
        startTimer()
        setStatus("Увімкнено; очікування допустимого активного вікна")
    }

    @objc private func sessionPaused() {
        sessionActive = false
        guard enabled else { return }
        stopAndInvalidate("Пауза: сеанс заблоковано або екран спить")
    }

    @objc private func sessionResumed() { sessionActive = true; refreshPermissionStatus() }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.enqueueCapture() }
        }
        timer?.tolerance = 1
        isCapturing = true
    }

    private func stopTimer() { timer?.invalidate(); timer = nil; isCapturing = false }

    private func stopAndInvalidate(_ message: String) {
        stopTimer(); invalidateJob(); clearRetainedObservation(); setStatus(message)
    }

    private func invalidateJob() {
        generation &+= 1
        pendingJob = false
        captureTask?.cancel()
    }

    private func setStatus(_ value: String) {
        guard status != value else { return }
        status = value
        preferences.set(value, forKey: Keys.status)
    }

    private func clearRetainedObservation() { lastObservation = nil }

    private func enqueueCapture() {
        guard enabled, sessionActive, storageReady(), CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
            refreshPermissionStatus(); return
        }
        guard !workloadBusy() else { setStatus("Пауза: основне навантаження активне"); return }
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical: setStatus("Пауза: високе теплове навантаження"); return
        default: break
        }
        guard captureTask == nil else { pendingJob = true; return }
        let expectedGeneration = generation
        captureTask = Task { [weak self] in
            guard let self else { return }
            await self.captureOnce(expectedGeneration: expectedGeneration)
            self.captureFinished()
        }
    }

    private func captureFinished() {
        captureTask = nil
        guard pendingJob else { return }
        pendingJob = false
        enqueueCapture()
    }

    private func captureOnce(expectedGeneration: UInt64) async {
        guard let initial = await resolveContext(),
              let focused = revalidatedFocusedElement(for: initial, expectedGeneration: expectedGeneration),
              !Task.isCancelled else { return }
        let extracted: (text: String, method: ScreenCaptureMethod, truncated: Bool)?
        if let visible = visibleAXText(from: focused, pid: initial.pid) {
            extracted = (visible.text, .ax, visible.truncated)
        } else {
            extracted = await ocrText(from: initial, expectedGeneration: expectedGeneration)
        }
        guard let extracted, !extracted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              KnownSecretFilter.check(initial.title) == .allow,
              KnownSecretFilter.check(extracted.text) == .allow,
              !Task.isCancelled, expectedGeneration == generation,
              enabled, !workloadBusy(), ProcessInfo.processInfo.thermalState != .serious,
              ProcessInfo.processInfo.thermalState != .critical,
              let current = await resolveContext(), sameWindow(initial, current),
              revalidatedFocusedElement(for: current, expectedGeneration: expectedGeneration) != nil,
              expectedGeneration == generation, !Task.isCancelled else {
            if expectedGeneration == generation { setStatus("Пропущено: контекст змінився або текст небезпечний") }
            return
        }

        let title = bounded(initial.title, limit: Self.maxTitleCharacters)
        let observation = ScreenObservation(
            bundleID: initial.bundleID, appName: initial.appName, windowID: initial.window.windowID,
            windowTitle: title.text, text: extracted.text, method: extracted.method,
            generation: expectedGeneration, isTruncated: extracted.truncated || title.truncated
        )
        guard lastObservation?.isDuplicate(of: observation) != true else {
            setStatus("Без змін у поточному вікні"); return
        }
        lastObservation = observation
        captureCount += 1
        setStatus("Отримано локальне спостереження: \(extracted.method.rawValue.uppercased())")
        onObservation?(observation)
    }

    private func resolveContext() async -> Context? {
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
            stopAndInvalidate("Дозвіл відкликано; спостереження зупинено"); return nil
        }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let bundleID = app.bundleIdentifier, !bundleID.isEmpty else {
            setStatus("Пропущено: tinyBrain або невідома програма активна"); return nil
        }
        guard !BrowserMetadataHelper.isUnverifiedBrowser(bundleID: bundleID, bundleURL: app.bundleURL) else {
            setStatus("Пропущено: неперевірений браузер"); return nil
        }
        let allowed = Self.isAppAllowed(
            bundleID, appName: app.localizedName ?? bundleID,
            allowlist: TargetAllowlistConfig.load(from: preferences),
            excludedBundleIDs: excludedBundleIDs
        )
        guard allowed else { setStatus("Пропущено: програма не дозволена для екранної пам’яті"); return nil }

        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.2)
        guard let axWindow = axElement(application, kAXFocusedWindowAttribute),
              let frame = axFrame(axWindow),
              let rawTitle: String = attribute(axWindow, kAXTitleAttribute),
              !rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              KnownSecretFilter.check(rawTitle) == .allow else {
            setStatus("Пропущено: активне вікно не вдалося надійно визначити"); return nil
        }
        guard let focused = focusedElement(pid: app.processIdentifier),
              let secureField = credentialState(focused) else {
            setStatus("Пропущено: приватність фокусованого AX-елемента невідома"); return nil
        }
        guard TerminalWindowSafety.isSafe(axWindow) else {
            setStatus("Пропущено: термінал у вікні або його приватність не перевірена"); return nil
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches = content.windows.filter {
                $0.owningApplication?.processID == app.processIdentifier && $0.isOnScreen
                    && ($0.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") == title
                    && framesMatch($0.frame, frame)
            }
            guard matches.count == 1, let window = matches.first else {
                setStatus("Пропущено: неоднозначне зіставлення активного вікна"); return nil
            }
            let tinyVoice = bundleID.lowercased().contains("tinyvoice") || bundleID.lowercased().contains("com.aed.whisper")
            guard case .success(var metadata) = BrowserMetadataHelper.inspectBrowser(
                bundleID: bundleID, windowTitle: title, axWindow: axWindow,
                appAllowed: allowed && !tinyVoice, windowID: window.windowID
            ) else {
                setStatus("Пропущено: приватність браузера не підтверджено"); return nil
            }
            metadata.secureField = secureField
            guard ScreenContextPolicy.eligibility(for: metadata) == .allow else {
                setStatus("Пропущено політикою приватності"); return nil
            }
            return Context(pid: app.processIdentifier, bundleID: bundleID,
                           appName: app.localizedName ?? bundleID, title: title,
                           frame: frame, axWindow: axWindow, window: window)
        } catch {
            setStatus("Пропущено: список доступних вікон недоступний"); return nil
        }
    }

    private func visibleAXText(from element: AXUIElement?, pid: pid_t) -> (text: String, truncated: Bool)? {
        guard let element else { return nil }
        var elementPID: pid_t = 0
        guard AXUIElementGetPid(element, &elementPID) == .success, elementPID == pid,
              let role: String = attribute(element, kAXRoleAttribute),
              [kAXTextAreaRole as String, kAXTextFieldRole as String].contains(role),
              credentialState(element) == false,
              let value = attributeValue(element, kAXVisibleCharacterRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var visibleRange = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &visibleRange),
              visibleRange.location >= 0, visibleRange.length > 0 else { return nil }
        let requestedLength = min(visibleRange.length, Self.maxTextCharacters + 1)
        var requestedRange = CFRange(location: visibleRange.location, length: requestedLength)
        guard let rangeValue = AXValueCreate(.cfRange, &requestedRange) else { return nil }
        var textRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &textRef
        ) == .success, let text = textRef as? String else { return nil }
        let result = bounded(text, limit: Self.maxTextCharacters)
        return (result.text, result.truncated || visibleRange.length > Self.maxTextCharacters)
    }

    private func ocrText(from context: Context, expectedGeneration: UInt64) async -> (text: String, method: ScreenCaptureMethod, truncated: Bool)? {
        guard revalidatedFocusedElement(for: context, expectedGeneration: expectedGeneration) != nil,
              !Task.isCancelled else { return nil }

        let window = context.window
        let width = max(1, window.frame.width), height = max(1, window.frame.height)
        let scale = min(1, Self.maxImageDimension / max(width, height), sqrt(Self.maxImagePixels / (width * height)))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(width * scale))
        configuration.height = max(1, Int(height * scale))
        configuration.showsCursor = false
        configuration.capturesAudio = false
        do {
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration
            )
            let text = try await Task.detached(priority: .utility) { try Self.recognizeText(in: image) }.value
            let result = bounded(text, limit: Self.maxTextCharacters)
            return (result.text, .ocr, result.truncated)
        } catch {
            setStatus("Пропущено: OCR не завершено"); return nil
        }
    }

    nonisolated private static func recognizeText(in image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).sorted {
            abs($0.boundingBox.maxY - $1.boundingBox.maxY) > 0.02
                ? $0.boundingBox.maxY > $1.boundingBox.maxY : $0.boundingBox.minX < $1.boundingBox.minX
        }.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    private func focusedElement(pid: pid_t) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        guard let element = axElement(system, kAXFocusedUIElementAttribute) else { return nil }
        var elementPID: pid_t = 0
        return AXUIElementGetPid(element, &elementPID) == .success && elementPID == pid ? element : nil
    }

    private func credentialState(_ element: AXUIElement) -> Bool? {
        guard let role: String = attribute(element, kAXRoleAttribute) else { return nil }
        let subrole: String? = attribute(element, kAXSubroleAttribute)
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return true }
        let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
            .compactMap { attribute(element, $0) as String? }.joined(separator: " ").lowercased()
        return ["password", "passcode", "passphrase", "credential", "пароль", "пін-код",
                "one-time code", "verification code", "код підтвердження"].contains(where: labels.contains)
    }

    private func axElement(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attributeValue(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func axFrame(_ element: AXUIElement) -> CGRect? {
        guard let positionValue = attributeValue(element, kAXPositionAttribute),
              let sizeValue = attributeValue(element, kAXSizeAttribute),
              CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }

    private func attributeValue(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private func attribute<T>(_ element: AXUIElement, _ name: String) -> T? { attributeValue(element, name) as? T }

    private func framesMatch(_ first: CGRect, _ second: CGRect) -> Bool {
        abs(first.minX - second.minX) <= 3 && abs(first.minY - second.minY) <= 3
            && abs(first.width - second.width) <= 3 && abs(first.height - second.height) <= 3
    }

    private func sameWindow(_ first: Context, _ second: Context) -> Bool {
        first.pid == second.pid && first.bundleID == second.bundleID && first.title == second.title
            && first.window.windowID == second.window.windowID
    }

    private func revalidatedFocusedElement(for context: Context, expectedGeneration: UInt64) -> AXUIElement? {
        guard enabled, sessionActive, expectedGeneration == generation, !Task.isCancelled,
              CGPreflightScreenCaptureAccess(), AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == context.pid,
              app.bundleIdentifier == context.bundleID else { return nil }
        let application = AXUIElementCreateApplication(context.pid)
        AXUIElementSetMessagingTimeout(application, 0.2)
        guard let window = axElement(application, kAXFocusedWindowAttribute),
              CFEqual(window, context.axWindow), let frame = axFrame(window), framesMatch(frame, context.frame),
              let title: String = attribute(window, kAXTitleAttribute),
              title.trimmingCharacters(in: .whitespacesAndNewlines) == context.title,
              let focused = focusedElement(pid: context.pid), credentialState(focused) == false else { return nil }
        guard TerminalWindowSafety.isSafe(window) else { return nil }
        return focused
    }

    private func bounded(_ text: String, limit: Int) -> (text: String, truncated: Bool) {
        (String(text.prefix(limit)), text.count > limit)
    }

    static func isAppAllowed(
        _ bundleID: String, appName: String = "", allowlist: TargetAllowlistConfig,
        excludedBundleIDs: [String]
    ) -> Bool {
        var captureAllowlist = allowlist
        captureAllowlist.enabled = true // Capture has its own switch; only the app list is shared.
        return captureAllowlist.isAllowed(bundleID: bundleID, appName: appName) == .allowed &&
            !excludedBundleIDs.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }
}
