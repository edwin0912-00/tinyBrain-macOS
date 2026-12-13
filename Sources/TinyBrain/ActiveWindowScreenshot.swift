import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import ScreenCaptureKit
import TinyBrainCore

public enum ActiveWindowScreenshot {
    public enum Failure: Error, Equatable, LocalizedError {
        case missingScreenRecordingPermission
        case missingAccessibilityPermission
        case noFrontmostApplication
        case applicationDenied(bundleID: String, reason: String)
        case noActiveWindowFound
        case secureWindowOrField
        case terminalWindowOrUnknown
        case knownSecretInWindowTitle
        case browserPrivacyDenied(ScreenContextDenialReason)
        case frontmostAppChanged
        case screenshotCaptureFailed(String)
        case screenshotEncodingFailed
        case unsafeStoragePath
        case storageFailed(String)

        public var errorDescription: String? {
            switch self {
            case .missingScreenRecordingPermission:
                return "Потрібен дозвіл «Запис екрана»"
            case .missingAccessibilityPermission:
                return "Потрібен дозвіл Accessibility для перевірки активного вікна"
            case .noFrontmostApplication:
                return "Немає активної програми для знімка"
            case .applicationDenied(let bundleID, let reason):
                return "Знімок \(bundleID) заблоковано: \(reason)"
            case .noActiveWindowFound:
                return "Активне видиме вікно не знайдено"
            case .secureWindowOrField:
                return "Знімок заблоковано для поля або вікна з паролем чи обліковими даними"
            case .terminalWindowOrUnknown:
                return "Знімок заблоковано: термінал у вікні або його приватність не перевірена"
            case .knownSecretInWindowTitle:
                return "Знімок заблоковано через чутливий заголовок вікна"
            case .browserPrivacyDenied(let reason):
                return "Знімок браузера заблоковано політикою приватності: \(reason.rawValue)"
            case .frontmostAppChanged:
                return "Активне вікно змінилося під час знімка"
            case .screenshotCaptureFailed(let reason):
                return "Не вдалося отримати знімок: \(reason)"
            case .screenshotEncodingFailed:
                return "Не вдалося закодувати знімок у PNG"
            case .unsafeStoragePath:
                return "Збереження знімка заблоковано через символічне посилання у шляху"
            case .storageFailed(let reason):
                return "Не вдалося зберегти знімок: \(reason)"
            }
        }
    }

    private struct FocusedTarget {
        let processID: pid_t
        let bundleID: String
        let windowID: UInt32
        let axWindow: AXUIElement
        let title: String
    }

    public static func permissionGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Call only from a deliberate user action.
    public static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    @MainActor
    public static func capture(allowlist: TargetAllowlistConfig) async throws -> URL {
        guard permissionGranted() else { throw Failure.missingScreenRecordingPermission }
        guard AXIsProcessTrusted() else { throw Failure.missingAccessibilityPermission }
        try Task.checkCancellation()

        let target = try focusedTarget(allowlist: allowlist)
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw Failure.noActiveWindowFound
        }

        try validateCurrentTarget(target, allowlist: allowlist)
        guard let window = content.windows.first(where: {
            $0.windowID == target.windowID &&
            $0.isOnScreen &&
            $0.owningApplication?.processID == target.processID
        }), window.frame.width > 0, window.frame.height > 0 else {
            throw Failure.noActiveWindowFound
        }

        let browserMetadata = try inspectBrowser(target, windowID: window.windowID)
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let pixelScale = CGFloat(filter.pointPixelScale)
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(window.frame.width * pixelScale))
        configuration.height = max(1, Int(window.frame.height * pixelScale))
        configuration.showsCursor = false
        configuration.capturesAudio = false

        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
        } catch {
            throw Failure.screenshotCaptureFailed(error.localizedDescription)
        }

        try Task.checkCancellation()
        let currentTarget = try focusedTarget(allowlist: allowlist)
        guard currentTarget.processID == target.processID,
              currentTarget.bundleID == target.bundleID,
              currentTarget.windowID == target.windowID else {
            throw Failure.frontmostAppChanged
        }
        guard try inspectBrowser(currentTarget, windowID: target.windowID) == browserMetadata else {
            throw Failure.frontmostAppChanged
        }

        guard let pngData = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw Failure.screenshotEncodingFailed
        }
        return try writePNGData(pngData, to: screenshotsDirectory())
    }

    static func validateApp(
        bundleID: String,
        appName: String,
        allowlist: TargetAllowlistConfig
    ) throws {
        switch allowlist.isAllowed(bundleID: bundleID, appName: appName) {
        case .allowed:
            return
        case .deniedExcluded(let reason):
            throw Failure.applicationDenied(bundleID: bundleID, reason: reason)
        case .deniedNotInAllowlist(let id):
            throw Failure.applicationDenied(bundleID: id, reason: "Програма відсутня у списку дозволених")
        case .deniedDisabled:
            throw Failure.applicationDenied(bundleID: bundleID, reason: "Список дозволених програм вимкнений")
        case .deniedEmptyBundleID:
            throw Failure.applicationDenied(bundleID: bundleID, reason: "Не вдалося перевірити ідентифікатор програми")
        }
    }

    @MainActor
    private static func focusedTarget(allowlist: TargetAllowlistConfig) throws -> FocusedTarget {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundleID = app.bundleIdentifier, !bundleID.isEmpty else {
            throw Failure.noFrontmostApplication
        }
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            throw Failure.applicationDenied(bundleID:bundleID,reason:"Активна сама tinyBrain. Перейдіть до дозволеного вікна іншої програми й повторіть тап.")
        }
        let appName = app.localizedName ?? bundleID
        guard !BrowserMetadataHelper.isUnverifiedBrowser(bundleID: bundleID, bundleURL: app.bundleURL) else {
            throw Failure.browserPrivacyDenied(.browserPrivacyUnknown)
        }
        try validateApp(bundleID: bundleID, appName: appName, allowlist: allowlist)

        let axWindow = try focusedWindow(processID: app.processIdentifier)
        guard TerminalWindowSafety.isSafe(axWindow) else { throw Failure.terminalWindowOrUnknown }
        var titleRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef)
        let title = (titleRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard KnownSecretFilter.check(title) == .allow else { throw Failure.knownSecretInWindowTitle }
        guard focusedElementIsSafe(processID: app.processIdentifier) else { throw Failure.secureWindowOrField }
        guard let windowID = AutocompleteController.resolveWindowID(pid: app.processIdentifier, axWindow: axWindow) else {
            throw Failure.noActiveWindowFound
        }

        return FocusedTarget(
            processID: app.processIdentifier,
            bundleID: bundleID,
            windowID: windowID,
            axWindow: axWindow,
            title: title
        )
    }

    @MainActor
    private static func validateCurrentTarget(_ target: FocusedTarget, allowlist: TargetAllowlistConfig) throws {
        let current = try focusedTarget(allowlist: allowlist)
        guard current.processID == target.processID,
              current.bundleID == target.bundleID,
              current.windowID == target.windowID else {
            throw Failure.frontmostAppChanged
        }
    }

    private static func focusedWindow(processID: pid_t) throws -> AXUIElement {
        let application = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(application, 0.25)
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
              let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() else {
            throw Failure.noActiveWindowFound
        }
        return windowRef as! AXUIElement
    }

    private static func focusedElementIsSafe(processID: pid_t) -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return false
        }
        let element = focusedRef as! AXUIElement
        var elementProcessID: pid_t = 0
        guard AXUIElementGetPid(element, &elementProcessID) == .success, elementProcessID == processID else {
            return false
        }

        for attribute in [kAXRoleAttribute, kAXSubroleAttribute] {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
               let role = value as? String, role == "AXSecureTextField" {
                return false
            }
        }

        let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
            .compactMap { attribute -> String? in
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
                return value as? String
            }
            .joined(separator: " ")
            .lowercased()
        return ![
            "password", "passcode", "passphrase", "credential", "пароль", "пін-код",
            "one-time code", "verification code", "код підтвердження"
        ].contains(where: labels.contains)
    }

    private static func inspectBrowser(_ target: FocusedTarget, windowID: UInt32) throws -> ScreenContextMetadata {
        switch BrowserMetadataHelper.inspectBrowser(
            bundleID: target.bundleID,
            windowTitle: target.title,
            axWindow: target.axWindow,
            appAllowed: true,
            windowID: windowID
        ) {
        case .success(let metadata):
            return metadata
        case .failure(.browserPrivacyPolicyDenied(let reason)):
            throw Failure.browserPrivacyDenied(reason)
        case .failure:
            throw Failure.browserPrivacyDenied(.browserPrivacyUnknown)
        }
    }

    private static func screenshotsDirectory() throws -> URL {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw Failure.storageFailed("Application Support directory is unavailable")
        }
        let appDirectory = appSupport.appendingPathComponent("tinyBrain", isDirectory: true)
        let directory = appDirectory.appendingPathComponent("ActiveWindowScreenshots", isDirectory: true)
        try rejectSymlink(at: appSupport)
        try rejectSymlink(at: appDirectory)
        try rejectSymlink(at: directory)
        return directory
    }

    static func writePNGData(_ data: Data, to directory: URL) throws -> URL {
        let fileManager = FileManager.default
        try rejectSymlink(at: directory.deletingLastPathComponent())
        try rejectSymlink(at: directory)
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
            try fileManager.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: directory.path)
        } catch {
            throw Failure.storageFailed(error.localizedDescription)
        }

        let destination = directory.appendingPathComponent("ActiveWindow-\(UUID().uuidString).png")
        let temporary = directory.appendingPathComponent(".\(destination.lastPathComponent).tmp")
        defer { try? fileManager.removeItem(at: temporary) }
        guard fileManager.createFile(
            atPath: temporary.path,
            contents: data,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o600))]
        ) else {
            throw Failure.storageFailed("Could not create the private PNG file")
        }
        do {
            try fileManager.moveItem(at: temporary, to: destination)
            try fileManager.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: destination.path)
        } catch {
            try? fileManager.removeItem(at: destination)
            throw Failure.storageFailed(error.localizedDescription)
        }
        return destination
    }

    private static func rejectSymlink(at url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw Failure.storageFailed(String(cString: strerror(errno)))
        }
        guard (info.st_mode & S_IFMT) != S_IFLNK else { throw Failure.unsafeStoragePath }
    }
}
