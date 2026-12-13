#if canImport(AppKit)
import AppKit
#endif
import CryptoKit
import Foundation
import SQLite3

struct PortableStoreSnapshot {
    var counts: [String: Int]
    var ownedNotes: [PortableOwnedNoteSource]
}

struct PortableOwnedNoteSource {
    var filename: String
    var originalPath: String
    var data: Data
}

public struct TinyBrainSettings: Codable, Sendable, Equatable {
    public var localModel: String
    public var memoryModel: String?
    public var memoryRoute: String?
    public var memoryEffort: String?
    public var memoryFast: Bool?
    public var analysisModel: String
    public var shortRoute: String?
    public var replyRoute: String?
    public var codexRoute: String?
    public var autoSyncEnabled: Bool
    public var includeKnowledgeInWriting: Bool
    public var systemAutocompleteEnabled: Bool
    public var allowedBundleIDs: [String]
    public var screenMemoryEnabled: Bool
    public var assistantStyle: String
    public var assistantKnowledge: Bool
    public var allowVerifiedBrowsers: Bool

    public init(
        localModel: String = "gemma4:e2b-it-qat",
        memoryModel: String? = nil,
        memoryRoute: String? = nil,
        memoryEffort: String? = nil,
        memoryFast: Bool? = nil,
        analysisModel: String = "gemma4:12b-it-qat",
        shortRoute: String? = nil,
        replyRoute: String? = nil,
        codexRoute: String? = nil,
        autoSyncEnabled: Bool = true,
        includeKnowledgeInWriting: Bool = false,
        systemAutocompleteEnabled: Bool = false,
        allowedBundleIDs: [String] = ["com.apple.TextEdit", "com.apple.Notes", "com.apple.mail"],
        screenMemoryEnabled: Bool = false,
        assistantStyle: String = "natural",
        assistantKnowledge: Bool = true,
        allowVerifiedBrowsers: Bool = false
    ) {
        self.localModel = localModel
        self.memoryModel = memoryModel
        self.memoryRoute = memoryRoute
        self.memoryEffort = memoryEffort
        self.memoryFast = memoryFast
        self.analysisModel = analysisModel
        self.shortRoute = shortRoute
        self.replyRoute = replyRoute
        self.codexRoute = codexRoute
        self.autoSyncEnabled = autoSyncEnabled
        self.includeKnowledgeInWriting = includeKnowledgeInWriting
        self.systemAutocompleteEnabled = systemAutocompleteEnabled
        self.allowedBundleIDs = allowedBundleIDs
        self.screenMemoryEnabled = screenMemoryEnabled
        self.assistantStyle = assistantStyle
        self.assistantKnowledge = assistantKnowledge
        self.allowVerifiedBrowsers = allowVerifiedBrowsers
    }

    public static func current(from preferences: UserDefaults = .standard) -> TinyBrainSettings {
        TinyBrainSettings(
            localModel: preferences.string(forKey: "localModel") ?? "gemma4:e2b-it-qat",
            memoryModel: preferences.string(forKey: "memoryModel"),
            memoryRoute: preferences.string(forKey: "memoryRoute"),
            memoryEffort: preferences.string(forKey: "memoryEffort"),
            memoryFast: preferences.object(forKey: "memoryFast") as? Bool,
            analysisModel: preferences.string(forKey: "analysisModel") ?? "gemma4:12b-it-qat",
            shortRoute: preferences.string(forKey: "assistant.shortRoute"),
            replyRoute: preferences.string(forKey: "assistant.replyRoute"),
            codexRoute: preferences.string(forKey: "assistant.codexRoute"),
            autoSyncEnabled: preferences.object(forKey: "autoSyncEnabled") as? Bool ?? true,
            includeKnowledgeInWriting: preferences.bool(forKey: "includeKnowledgeInWriting"),
            systemAutocompleteEnabled: preferences.bool(forKey: "systemAutocompleteEnabled"),
            allowedBundleIDs: preferences.stringArray(forKey: "systemAutocompleteAllowedBundleIDs") ?? preferences.stringArray(forKey: "allowedBundleIDs") ?? ["com.apple.TextEdit", "com.apple.Notes", "com.apple.mail"],
            screenMemoryEnabled: preferences.object(forKey: "screenMemoryEnabled") as? Bool ?? false,
            assistantStyle: preferences.string(forKey: "assistant.style") ?? "natural",
            assistantKnowledge: preferences.object(forKey: "assistant.knowledge") as? Bool ?? true,
            allowVerifiedBrowsers: preferences.bool(forKey: "systemAutocompleteAllowVerifiedBrowsers")
        )
    }
}

public struct TinyBrainDraftsSnapshot: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var writingTitle: String?
    public var writingText: String?
    public var assistantPrompt: String?
    public var discussionDrafts: [String: String]?
    public var dictionaryDraft: DictionaryEntry?

    public init(
        schemaVersion: Int = 1,
        writingTitle: String? = nil,
        writingText: String? = nil,
        assistantPrompt: String? = nil,
        discussionDrafts: [String: String]? = nil,
        dictionaryDraft: DictionaryEntry? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.writingTitle = writingTitle
        self.writingText = writingText
        self.assistantPrompt = assistantPrompt
        self.discussionDrafts = discussionDrafts
        self.dictionaryDraft = dictionaryDraft
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case writingTitle
        case writingText
        case assistantPrompt
        case discussionDrafts
        case dictionaryDraft
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.writingTitle = try container.decodeIfPresent(String.self, forKey: .writingTitle)
        self.writingText = try container.decodeIfPresent(String.self, forKey: .writingText)
        self.assistantPrompt = try container.decodeIfPresent(String.self, forKey: .assistantPrompt)
        self.discussionDrafts = try container.decodeIfPresent([String: String].self, forKey: .discussionDrafts)
        self.dictionaryDraft = try container.decodeIfPresent(DictionaryEntry.self, forKey: .dictionaryDraft)
    }
}

#if canImport(AppKit)
@MainActor
public enum AsyncFolderPicker {
    /// Pluggable handler for automated UI tests, headless environments, or custom sheet presentation.
    public static var customPicker: (@MainActor @Sendable (_ message: String, _ canCreateDirectories: Bool) async -> URL?)?

    /// Async, non-blocking folder selection.
    /// Uses sheet modal attached to window if available, or async begin() continuation.
    /// Never invokes blocking runModal() on the main run loop.
    public static func pickFolder(
        message: String,
        prompt: String = "Вибрати",
        canCreateDirectories: Bool = true,
        window: NSWindow? = nil
    ) async -> URL? {
        if let custom = customPicker {
            return await custom(message, canCreateDirectories)
        }
        guard let app = NSApp else { return nil }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = canCreateDirectories
        panel.message = message
        panel.prompt = prompt

        let targetWindow = window ?? app.keyWindow ?? app.windows.first(where: { $0.isVisible })

        return await withCheckedContinuation { continuation in
            if let targetWindow {
                panel.beginSheetModal(for: targetWindow) { response in
                    continuation.resume(returning: response == .OK ? panel.url : nil)
                }
            } else {
                panel.begin { response in
                    continuation.resume(returning: response == .OK ? panel.url : nil)
                }
            }
        }
    }
}
#endif

public enum PortableArchive {
    public static let ownedNotesByteLimit = 64 * 1024 * 1024
    public static let settingsByteLimit = 1 * 1024 * 1024 // 1 MB
    public static let draftsByteLimit = 5 * 1024 * 1024 // 5 MB
    public static let settingsFileName = "settings.json"
    public static let draftsFileName = "drafts.json"
    private static let formatVersion = 1
    private static let manifestName = "manifest.json"
    private static let databasePath = "memory.sqlite"
    private static let directoryPermissions = 0o700
    private static let filePermissions = 0o600

    public static let standardExclusions: [String] = [
        "External meeting recordings, audio assets, and non-owned media files",
        "Independent tinyVoice knowledge database (managed by companion tinyVoice app)",
        "Ephemeral UI state, window coordinates, and volatile autocomplete candidate cache",
        "Separate observations database (observations.sqlite: ephemeral raw screen captures excluded; only approved derived knowledge in memory.sqlite is archived)",
        "macOS system TCC permissions and accessibility security grants"
    ]

    public struct Manifest: Codable, Sendable {
        public var formatVersion: Int
        public var createdAt: Date
        public var sourceDataPath: String
        public var databasePath: String
        public var files: [FileEntry]
        public var ownedNotes: [OwnedNote]
        public var counts: [String: Int]
        public var settingsPath: String?
        public var draftsPath: String?
        public var exclusions: [String]?

        public init(
            formatVersion: Int,
            createdAt: Date,
            sourceDataPath: String,
            databasePath: String,
            files: [FileEntry],
            ownedNotes: [OwnedNote],
            counts: [String: Int],
            settingsPath: String? = nil,
            draftsPath: String? = nil,
            exclusions: [String]? = nil
        ) {
            self.formatVersion = formatVersion
            self.createdAt = createdAt
            self.sourceDataPath = sourceDataPath
            self.databasePath = databasePath
            self.files = files
            self.ownedNotes = ownedNotes
            self.counts = counts
            self.settingsPath = settingsPath
            self.draftsPath = draftsPath
            self.exclusions = exclusions
        }
    }

    public struct FileEntry: Codable, Sendable {
        public var path: String
        public var sha256: String
        public var byteCount: Int64

        public init(path: String, sha256: String, byteCount: Int64) {
            self.path = path
            self.sha256 = sha256
            self.byteCount = byteCount
        }
    }

    public struct OwnedNote: Codable, Sendable {
        public var path: String
        public var originalPath: String

        public init(path: String, originalPath: String) {
            self.path = path
            self.originalPath = originalPath
        }
    }

    public struct ValidatedArchive: Sendable {
        public var root: URL
        public var manifest: Manifest
    }

    public static func create(
        from store: BrainStore,
        in destinationParent: URL,
        settings: TinyBrainSettings? = nil,
        draftsData: Data? = nil,
        customExclusions: [String]? = nil
    ) throws -> URL {
        let parent = try existingDirectory(destinationParent, label: "Папка експорту")
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw BrainError.storage("Папка експорту захищена від запису.")
        }
        let sourceRoot = store.url.deletingLastPathComponent().standardizedFileURL
        guard !isInside(parent, sourceRoot) else {
            throw BrainError.storage("Архів не можна створити всередині папки даних tinyBrain.")
        }

        let working = parent.appendingPathComponent(".tinyBrain-export-\(UUID().uuidString).tmp", isDirectory: true)
        let output = uniqueDirectory(in: parent, prefix: "tinyBrain-portable")
        try createFreshPrivateDirectory(working)
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: working) } }

        let database = working.appendingPathComponent(databasePath)
        var snapshot = try store.portableSnapshot(to: database)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: database.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) { try FileManager.default.removeItem(at: sidecar) }
        }
        try setPermissions(filePermissions, at: database)
        let notes = try copyOwnedNotes(snapshot.ownedNotes, to: working)
        snapshot.counts["notes"] = notes.count

        // 1. Snapshot settings (or active defaults)
        let activeSettings = settings ?? loadSettingsIfExists(at: sourceRoot.appendingPathComponent(settingsFileName)) ?? TinyBrainSettings.current()
        let settingsURL = working.appendingPathComponent(settingsFileName)
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let settingsEncoded = try jsonEncoder.encode(activeSettings)
        guard settingsEncoded.count <= settingsByteLimit else {
            throw BrainError.storage("Налаштування перевищують ліміт 1 МіБ.")
        }
        try settingsEncoded.write(to: settingsURL, options: .atomic)
        try setPermissions(filePermissions, at: settingsURL)
        let settingsPath = settingsFileName

        // 2. Snapshot owned drafts if present or passed
        var draftsPath: String? = nil
        let candidateDrafts = sourceRoot.appendingPathComponent(draftsFileName)
        let candidateDraftsDir = sourceRoot.appendingPathComponent("Drafts", isDirectory: true).appendingPathComponent(draftsFileName)

        if let draftsData {
            guard draftsData.count <= draftsByteLimit else {
                throw BrainError.storage("Чернетки перевищують ліміт 5 МіБ.")
            }
            let draftsURL = working.appendingPathComponent(draftsFileName)
            try draftsData.write(to: draftsURL, options: .atomic)
            try setPermissions(filePermissions, at: draftsURL)
            draftsPath = draftsFileName
        } else if FileManager.default.fileExists(atPath: candidateDrafts.path) {
            let values = try candidateDrafts.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            if values.isSymbolicLink != true && values.isRegularFile == true {
                guard (values.fileSize ?? 0) <= draftsByteLimit else {
                    throw BrainError.storage("Файл чернеток перевищує ліміт 5 МіБ.")
                }
                let draftsURL = working.appendingPathComponent(draftsFileName)
                try FileManager.default.copyItem(at: candidateDrafts, to: draftsURL)
                try setPermissions(filePermissions, at: draftsURL)
                draftsPath = draftsFileName
            }
        } else if FileManager.default.fileExists(atPath: candidateDraftsDir.path) {
            let values = try candidateDraftsDir.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            if values.isSymbolicLink != true && values.isRegularFile == true {
                guard (values.fileSize ?? 0) <= draftsByteLimit else {
                    throw BrainError.storage("Файл чернеток перевищує ліміт 5 МіБ.")
                }
                let draftsURL = working.appendingPathComponent(draftsFileName)
                try FileManager.default.copyItem(at: candidateDraftsDir, to: draftsURL)
                try setPermissions(filePermissions, at: draftsURL)
                draftsPath = draftsFileName
            }
        }

        // 3. Document explicit exclusions
        var exclusions = standardExclusions
        if draftsPath == nil {
            exclusions.append("Owned drafts: none present in active data directory at snapshot time (unsaved drafts remain ephemeral until saved)")
        }
        if let custom = customExclusions {
            exclusions.append(contentsOf: custom)
        }

        var paths = [databasePath] + notes.map(\.path)
        paths.append(settingsPath)
        if let draftsPath {
            paths.append(draftsPath)
        }

        let files = try paths.sorted().map { try fileEntry(for: $0, in: working) }
        let manifest = Manifest(
            formatVersion: formatVersion,
            createdAt: Date(),
            sourceDataPath: sourceRoot.path,
            databasePath: databasePath,
            files: files,
            ownedNotes: notes.sorted { $0.path < $1.path },
            counts: snapshot.counts,
            settingsPath: settingsPath,
            draftsPath: draftsPath,
            exclusions: exclusions
        )

        let manifestEncoder = JSONEncoder()
        manifestEncoder.dateEncodingStrategy = .iso8601
        manifestEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let manifestURL = working.appendingPathComponent(manifestName)
        try manifestEncoder.encode(manifest).write(to: manifestURL, options: .atomic)
        try setPermissions(filePermissions, at: manifestURL)

        try FileManager.default.moveItem(at: working, to: output)
        completed = true
        return output
    }

    public static func restore(from archive: URL, in destinationParent: URL, activeStoreURL: URL? = nil) throws -> URL {
        let validated = try validate(archive)
        let parent = try existingDirectory(destinationParent, label: "Папка відновлення")
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw BrainError.storage("Папка відновлення захищена від запису.")
        }
        guard !isInside(parent, validated.root) else {
            throw BrainError.storage("Відновлення не можна створити всередині архіву.")
        }
        let sourceRoot = URL(fileURLWithPath: validated.manifest.sourceDataPath, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        guard !isInside(parent, sourceRoot) else {
            throw BrainError.storage("Відновлення не можна створити всередині вихідної папки даних.")
        }
        if let activeStoreURL {
            let activeRoot = activeStoreURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            guard !isInside(parent, activeRoot) else {
                throw BrainError.storage("Відновлення не можна створити всередині активної папки даних.")
            }
        }

        let working = parent.appendingPathComponent(".tinyBrain-restore-\(UUID().uuidString).tmp", isDirectory: true)
        let output = uniqueDirectory(in: parent, prefix: "tinyBrain-restored")
        try createFreshPrivateDirectory(working)
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: working) } }

        for entry in validated.manifest.files {
            let destination = working.appendingPathComponent(entry.path)
            try createPrivateDirectory(destination.deletingLastPathComponent())
            try FileManager.default.copyItem(at: validated.root.appendingPathComponent(entry.path), to: destination)
            try requireRegularFile(destination)
            let copied = try fileEntry(for: entry.path, in: working)
            guard copied.byteCount == entry.byteCount, copied.sha256 == entry.sha256 else {
                throw BrainError.storage("Скопійований файл \(entry.path) не відповідає маніфесту.")
            }
            try setPermissions(filePermissions, at: destination)
        }

        let rebasedNotes = Dictionary(uniqueKeysWithValues: validated.manifest.ownedNotes.map { note in
            (URL(fileURLWithPath: note.originalPath).standardizedFileURL.path, output.appendingPathComponent(note.path).path)
        })
        let restoredDatabase = working.appendingPathComponent(validated.manifest.databasePath)
        try rebaseOwnedNotes(in: restoredDatabase, to: rebasedNotes)
        try integrityCheck(restoredDatabase)
        try setPermissions(filePermissions, at: restoredDatabase)

        try FileManager.default.moveItem(at: working, to: output)
        completed = true
        return output
    }

    public static func validate(_ archive: URL) throws -> ValidatedArchive {
        let root = try existingDirectory(archive, label: "Архів")
        let manifestURL = root.appendingPathComponent(manifestName)
        try requireRegularFile(manifestURL)
        let attributes = try FileManager.default.attributesOfItem(atPath: manifestURL.path)
        guard (attributes[.size] as? NSNumber)?.intValue ?? 0 <= 4 * 1024 * 1024 else {
            throw BrainError.storage("Маніфест архіву завеликий.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest: Manifest
        do { manifest = try decoder.decode(Manifest.self, from: Data(contentsOf: manifestURL)) }
        catch { throw BrainError.storage("Маніфест архіву пошкоджений.") }
        guard manifest.formatVersion == formatVersion else {
            throw BrainError.storage("Версія переносного архіву не підтримується.")
        }
        guard manifest.databasePath == databasePath,
              manifest.sourceDataPath.hasPrefix("/"),
              URL(fileURLWithPath: manifest.sourceDataPath, isDirectory: true).standardizedFileURL.path == manifest.sourceDataPath,
              manifest.counts.values.allSatisfy({ $0 >= 0 }) else {
            throw BrainError.storage("Маніфест архіву містить недопустимі дані.")
        }

        let filePaths = manifest.files.map(\.path)
        let notePaths = manifest.ownedNotes.map(\.path)
        var expectedPaths = Set([databasePath] + notePaths)
        if let s = manifest.settingsPath { expectedPaths.insert(s) }
        if let d = manifest.draftsPath { expectedPaths.insert(d) }

        guard Set(filePaths).count == filePaths.count,
              Set(notePaths).count == notePaths.count,
              Set(manifest.ownedNotes.map(\.originalPath)).count == manifest.ownedNotes.count,
              Set(filePaths) == expectedPaths else {
            throw BrainError.storage("Маніфест архіву містить дублікати або невідомі файли.")
        }
        for entry in manifest.files {
            try validateRelativePath(entry.path)
            guard entry.byteCount >= 0, entry.sha256.count == 64,
                  entry.sha256.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
                throw BrainError.storage("Маніфест архіву містить недопустиму контрольну суму.")
            }
            if entry.path == settingsFileName {
                guard entry.byteCount <= settingsByteLimit else {
                    throw BrainError.storage("Файл налаштувань перевищує ліміт 1 МіБ.")
                }
            } else if entry.path == draftsFileName {
                guard entry.byteCount <= draftsByteLimit else {
                    throw BrainError.storage("Файл чернеток перевищує ліміт 5 МіБ.")
                }
            }
        }
        let originalNotesRoot = URL(fileURLWithPath: manifest.sourceDataPath, isDirectory: true)
            .appendingPathComponent("Notes", isDirectory: true).standardizedFileURL
        for note in manifest.ownedNotes {
            try validateNotePath(note.path)
            let original = URL(fileURLWithPath: note.originalPath).standardizedFileURL
            guard note.originalPath.hasPrefix("/"),
                  original.path == note.originalPath,
                  original.deletingLastPathComponent() == originalNotesRoot,
                  original.lastPathComponent == URL(fileURLWithPath: note.path).lastPathComponent else {
                throw BrainError.storage("Маніфест містить недопустимий шлях нотатки.")
            }
        }
        try validateTree(root, manifest: manifest)

        for entry in manifest.files {
            let file = root.appendingPathComponent(entry.path)
            try requireRegularFile(file)
            let actual = try fileEntry(for: entry.path, in: root)
            guard actual.byteCount == entry.byteCount, actual.sha256 == entry.sha256 else {
                throw BrainError.storage("Контрольна сума \(entry.path) не збігається.")
            }
        }

        let database = root.appendingPathComponent(manifest.databasePath)
        try integrityCheck(database)
        var counts = try databaseCounts(database)
        counts["notes"] = manifest.ownedNotes.count
        guard counts == manifest.counts else {
            throw BrainError.storage("Лічильники архіву не відповідають базі даних.")
        }
        return ValidatedArchive(root: root, manifest: manifest)
    }

    private static func copyOwnedNotes(_ sources: [PortableOwnedNoteSource], to archiveRoot: URL) throws -> [OwnedNote] {
        var notes: [OwnedNote] = []
        for item in sources {
            let relative = "Notes/\(item.filename)"
            try validateNotePath(relative)
            let destination = archiveRoot.appendingPathComponent(relative)
            try createPrivateDirectory(destination.deletingLastPathComponent())
            try item.data.write(to: destination, options: .atomic)
            try setPermissions(filePermissions, at: destination)
            notes.append(OwnedNote(path: relative, originalPath: item.originalPath))
        }
        return notes
    }

    private static func validateTree(_ root: URL, manifest: Manifest) throws {
        let rootItems = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
        var expectedRoot: Set<String> = [manifestName, databasePath]
        if !manifest.ownedNotes.isEmpty { expectedRoot.insert("Notes") }
        if let s = manifest.settingsPath { expectedRoot.insert(s) }
        if let d = manifest.draftsPath { expectedRoot.insert(d) }

        guard Set(rootItems.map(\.lastPathComponent)) == expectedRoot else {
            throw BrainError.storage("Архів містить невідомі або відсутні файли.")
        }
        for item in rootItems {
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else { throw BrainError.storage("Архів не може містити символічні посилання.") }
            if item.lastPathComponent == "Notes" {
                guard values.isDirectory == true else { throw BrainError.storage("Notes в архіві пошкоджено.") }
                let files = try FileManager.default.contentsOfDirectory(at: item, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [])
                let expected = Set(manifest.ownedNotes.map { URL(fileURLWithPath: $0.path).lastPathComponent })
                guard Set(files.map(\.lastPathComponent)) == expected else { throw BrainError.storage("Архів містить невідомі нотатки.") }
                for file in files { try requireRegularFile(file) }
            }
        }
    }

    private static func validateRelativePath(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw BrainError.storage("Архів містить небезпечний відносний шлях.")
        }
    }

    private static func validateNotePath(_ path: String) throws {
        try validateRelativePath(path)
        let components = path.split(separator: "/")
        guard components.count == 2, components[0] == "Notes",
              URL(fileURLWithPath: String(components[1])).pathExtension.lowercased() == "md" else {
            throw BrainError.storage("Архів містить недопустимий шлях нотатки.")
        }
    }

    private static func existingDirectory(_ url: URL, label: String) throws -> URL {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw BrainError.storage("\(label) не існує або не є папкою.")
        }
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw BrainError.storage("\(label) не може бути символічним посиланням.") }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func requireRegularFile(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true else {
            throw BrainError.storage("Архів містить відсутній або небезпечний файл: \(url.lastPathComponent).")
        }
    }

    public static func isInside(_ candidate: URL, _ parent: URL) -> Bool {
        let child = candidate.standardizedFileURL.resolvingSymlinksInPath().path
        let root = parent.standardizedFileURL.resolvingSymlinksInPath().path
        return child == root || child.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    private static func uniqueDirectory(in parent: URL, prefix: String) -> URL {
        while true {
            let name = "\(prefix)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString)"
            let url = parent.appendingPathComponent(name, isDirectory: true)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
    }

    private static func createPrivateDirectory(_ url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: directoryPermissions])
        }
        try setPermissions(directoryPermissions, at: url)
    }

    private static func createFreshPrivateDirectory(_ url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw BrainError.storage("Тимчасова папка вже існує.")
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: directoryPermissions])
        try setPermissions(directoryPermissions, at: url)
    }

    private static func setPermissions(_ permissions: Int, at url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    private static func fileEntry(for path: String, in root: URL) throws -> FileEntry {
        let url = root.appendingPathComponent(path)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        return FileEntry(path: path, sha256: try sha256(url), byteCount: size)
    }

    private static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func databaseCounts(_ url: URL) throws -> [String: Int] {
        let tables = [
            "memories": "memories",
            "dictionary": "dictionary",
            "forgotten": "forgotten",
            "hiddenTerms": "hidden_terms",
            "manualTerms": "manual_terms",
            "recordWorkspaces": "record_workspaces"
        ]
        return try withDatabase(url, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX) { db in
            var counts: [String: Int] = [:]
            for (key, table) in tables {
                counts[key] = Int(try sqliteRows("SELECT count(*) FROM \(table)", db: db).first?.first ?? "0") ?? 0
            }
            return counts
        }
    }

    private static func integrityCheck(_ url: URL) throws {
        try withDatabase(url, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX) { db in
            let rows = try sqliteRows("PRAGMA integrity_check", db: db)
            guard rows.count == 1, rows[0].first == "ok" else {
                throw BrainError.storage("Перевірка цілісності бази не пройдена.")
            }
        }
    }

    private static func rebaseOwnedNotes(in url: URL, to paths: [String: String]) throws {
        try withDatabase(url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX) { db in
            try sqliteExecute("PRAGMA journal_mode=DELETE", db: db)
            let rows = try sqliteRows("SELECT id,payload FROM memories", db: db)
            let decoder = JSONDecoder()
            let encoder = JSONEncoder()
            try sqliteExecute("BEGIN IMMEDIATE", db: db)
            do {
                for row in rows where row.count == 2 {
                    var record = try decoder.decode(MemoryRecord.self, from: Data(row[1].utf8))
                    let oldPath = URL(fileURLWithPath: record.sourcePath).standardizedFileURL.path
                    guard let newPath = paths[oldPath] else { continue }
                    let originalSourcePath = record.sourcePath
                    record.sourcePath = newPath
                    if record.sourceID == originalSourcePath ||
                        (record.sourceID.hasPrefix("/") && URL(fileURLWithPath: record.sourceID).standardizedFileURL.path == oldPath) {
                        record.sourceID = newPath
                    }
                    let payload = String(decoding: try encoder.encode(record), as: UTF8.self)
                    try sqliteExecute("UPDATE memories SET payload=? WHERE id=?", values: [payload, row[0]], db: db)
                }
                try sqliteExecute("COMMIT", db: db)
            } catch {
                try? sqliteExecute("ROLLBACK", db: db)
                throw error
            }
        }
    }

    private static func withDatabase<T>(_ url: URL, flags: Int32, _ body: (OpaquePointer) throws -> T) throws -> T {
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(url.path, &pointer, flags, nil) == SQLITE_OK, let db = pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw BrainError.storage("Не вдалося відкрити базу архіву.")
        }
        defer { sqlite3_close(db) }
        return try body(db)
    }

    private static func sqliteExecute(_ sql: String, values: [String] = [], db: OpaquePointer) throws {
        let statement = try sqliteStatement(sql, values: values, db: db)
        defer { sqlite3_finalize(statement) }
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW { result = sqlite3_step(statement) }
        guard result == SQLITE_DONE else { throw BrainError.storage(String(cString: sqlite3_errmsg(db))) }
    }

    private static func sqliteRows(_ sql: String, values: [String] = [], db: OpaquePointer) throws -> [[String]] {
        let statement = try sqliteStatement(sql, values: values, db: db)
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
            })
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else { throw BrainError.storage(String(cString: sqlite3_errmsg(db))) }
        return rows
    }

    private static func sqliteStatement(_ sql: String, values: [String], db: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw BrainError.storage(String(cString: sqlite3_errmsg(db)))
        }
        for (index, value) in values.enumerated() {
            let result = value.withCString {
                sqlite3_bind_text(statement, Int32(index + 1), $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            if result != SQLITE_OK {
                sqlite3_finalize(statement)
                throw BrainError.storage(String(cString: sqlite3_errmsg(db)))
            }
        }
        return statement
    }

    private static func loadSettingsIfExists(at url: URL) -> TinyBrainSettings? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TinyBrainSettings.self, from: data)
    }
}
