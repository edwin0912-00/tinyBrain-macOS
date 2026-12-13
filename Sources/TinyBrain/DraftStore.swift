import Foundation
import TinyBrainCore

// MARK: - Draft Models

public struct WritingDraft: Codable, Equatable, Sendable {
    public var title: String
    public var text: String
    public var updatedAt: Date
    public var revision: String

    public init(
        title: String = "",
        text: String = "",
        updatedAt: Date = Date(),
        revision: String = UUID().uuidString
    ) {
        self.title = title
        self.text = text
        self.updatedAt = updatedAt
        self.revision = revision
    }

    public var isEmpty: Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public struct AssistantDraft: Codable, Equatable, Sendable {
    public var context: String
    public var text: String
    public var updatedAt: Date

    public init(
        context: String = "",
        text: String = "",
        updatedAt: Date = Date()
    ) {
        self.context = context
        self.text = text
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool {
        context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public struct DiscussionDraft: Codable, Equatable, Sendable {
    public var recordID: String
    public var text: String
    public var sourceRevision: String
    public var updatedAt: Date

    public init(
        recordID: String,
        text: String,
        sourceRevision: String,
        updatedAt: Date = Date()
    ) {
        self.recordID = recordID
        self.text = text
        self.sourceRevision = sourceRevision
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public struct DictionaryEditorDraft: Codable, Equatable, Sendable {
    public var entryID: String?
    public var originalTerm: String?
    public var term: String
    public var aliases: [String]
    public var meaning: String
    public var updatedAt: Date

    public init(
        entryID: String? = nil,
        originalTerm: String? = nil,
        term: String = "",
        aliases: [String] = [],
        meaning: String = "",
        updatedAt: Date = Date()
    ) {
        self.entryID = entryID
        self.originalTerm = originalTerm
        self.term = term
        self.aliases = aliases
        self.meaning = meaning
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool {
        term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        aliases.isEmpty &&
        meaning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public struct DraftSnapshot: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var writing: WritingDraft?
    public var assistant: AssistantDraft?
    public var discussions: [String: DiscussionDraft]
    public var dictionary: DictionaryEditorDraft?
    public var savedAt: Date

    public init(
        schemaVersion: Int = 1,
        writing: WritingDraft? = nil,
        assistant: AssistantDraft? = nil,
        discussions: [String: DiscussionDraft] = [:],
        dictionary: DictionaryEditorDraft? = nil,
        savedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.writing = writing
        self.assistant = assistant
        self.discussions = discussions
        self.dictionary = dictionary
        self.savedAt = savedAt
    }
}

// MARK: - DraftStore

/// Bounded, atomic, private draft store ensuring that Writing title/text,
/// assistant context/draft, per-record unsent discussion drafts, and dictionary
/// editor drafts survive application restarts.
///
/// Features:
/// - Atomic file writes via temporary file and atomic replace.
/// - Private POSIX permissions (0o600).
/// - Size bounds per field and LRU pruning for discussion drafts.
/// - Stale source revision detection and warning generation.
/// - Protection against restoring over newer user edits.
/// - Debounced autosave and dirty tracking to prevent infinite write loops.
@MainActor
public final class DraftStore: ObservableObject {
    public static let defaultFileName = "drafts.json"
    public static let maxTextLength = 100_000
    public static let maxTitleLength = 1_000
    public static let maxDiscussionDrafts = 100
    public static let maxFileSizeBytes = 5 * 1024 * 1024 // 5 MB
    public static let staleSourceWarningMessage = "Джерело оновилося. Чернетку збережено; перевірте її перед надсиланням."

    public let fileURL: URL

    @Published public private(set) var writing: WritingDraft?
    @Published public private(set) var assistant: AssistantDraft?
    @Published public private(set) var discussions: [String: DiscussionDraft] = [:]
    @Published public private(set) var dictionary: DictionaryEditorDraft?
    @Published public private(set) var isDirty: Bool = false {
        didSet { if isDirty { scheduleAutosave() } }
    }
    @Published public private(set) var lastSavedAt: Date?
    @Published public private(set) var loadError: String?
    @Published public private(set) var persistenceError: String?

    private var autosaveTask: Task<Void, Never>?
    private var lastSavedSnapshot: DraftSnapshot?

    // MARK: - Lifecycle

    public init(fileURL: URL, autoLoad: Bool = true) {
        self.fileURL = fileURL
        if autoLoad {
            load()
        }
    }

    public convenience init(dataRoot: URL, autoLoad: Bool = true) {
        let url = dataRoot.appendingPathComponent(Self.defaultFileName)
        self.init(fileURL: url, autoLoad: autoLoad)
    }

    public static func defaultStorageURL(dataRoot: URL? = nil) -> URL {
        if let dataRoot {
            return dataRoot.appendingPathComponent(defaultFileName)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("tinyBrain").appendingPathComponent(defaultFileName)
    }

    deinit {
        autosaveTask?.cancel()
    }

    // MARK: - Writing Drafts

    @discardableResult
    public func saveWritingDraft(title: String, text: String, revision: String? = nil) -> Bool {
        guard title.count <= Self.maxTitleLength else {
            persistenceError = "Заголовок перевищує ліміт \(Self.maxTitleLength) символів."
            return false
        }
        guard text.count <= Self.maxTextLength else {
            persistenceError = "Текст чернетки перевищує ліміт \(Self.maxTextLength) символів."
            return false
        }
        persistenceError = nil
        let draft = WritingDraft(
            title: title,
            text: text,
            updatedAt: Date(),
            revision: revision ?? UUID().uuidString
        )
        if draft.isEmpty {
            clearWritingDraft()
        } else {
            writing = draft
            isDirty = true
        }
        return true
    }

    public func clearWritingDraft() {
        if writing != nil {
            writing = nil
            isDirty = true
        }
    }

    /// Checks if a writing draft can be restored without overwriting newer edits.
    public func canSafelyRestoreWriting(currentText: String, currentTitle: String) -> Bool {
        guard let draft = writing, !draft.isEmpty else { return false }
        let trimmedText = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedText.isEmpty && trimmedTitle.isEmpty { return true }
        if currentText == draft.text && currentTitle == draft.title { return true }
        return false
    }

    // MARK: - Assistant Drafts

    @discardableResult
    public func saveAssistantDraft(context: String, text: String) -> Bool {
        guard context.count <= Self.maxTextLength else {
            persistenceError = "Контекст запиту перевищує ліміт \(Self.maxTextLength) символів."
            return false
        }
        guard text.count <= Self.maxTextLength else {
            persistenceError = "Текст чернетки перевищує ліміт \(Self.maxTextLength) символів."
            return false
        }
        persistenceError = nil
        let draft = AssistantDraft(
            context: context,
            text: text,
            updatedAt: Date()
        )
        if draft.isEmpty {
            clearAssistantDraft()
        } else {
            assistant = draft
            isDirty = true
        }
        return true
    }

    public func clearAssistantDraft() {
        if assistant != nil {
            assistant = nil
            isDirty = true
        }
    }

    // MARK: - Discussion Drafts

    @discardableResult
    public func saveDiscussionDraft(recordID: String, text: String, sourceRevision: String) -> Bool {
        let trimmedID = recordID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return false }
        guard text.count <= Self.maxTextLength else {
            persistenceError = "Текст чернетки обговорення перевищує ліміт \(Self.maxTextLength) символів."
            return false
        }
        if discussions.count >= Self.maxDiscussionDrafts && discussions[trimmedID] == nil {
            persistenceError = "Досягнуто ліміт \(Self.maxDiscussionDrafts) збережених чернеток обговорень. Надішліть або видаліть попередні чернетки."
            return false
        }
        persistenceError = nil
        let draft = DiscussionDraft(
            recordID: trimmedID,
            text: text,
            sourceRevision: sourceRevision,
            updatedAt: Date()
        )
        if draft.isEmpty {
            clearDiscussionDraft(for: trimmedID)
        } else {
            discussions[trimmedID] = draft
            isDirty = true
        }
        return true
    }

    public func discussionDraft(for recordID: String) -> DiscussionDraft? {
        discussions[recordID]
    }

    public func clearDiscussionDraft(for recordID: String) {
        if discussions.removeValue(forKey: recordID) != nil {
            isDirty = true
        }
    }

    /// Warns if the record has been updated since the discussion draft was created.
    public func isDiscussionDraftStale(for recordID: String, currentRevision: String) -> Bool {
        guard let draft = discussions[recordID] else { return false }
        guard !draft.sourceRevision.isEmpty, !currentRevision.isEmpty else { return false }
        return draft.sourceRevision != currentRevision
    }

    public func staleWarning(for recordID: String, currentRevision: String) -> String? {
        if isDiscussionDraftStale(for: recordID, currentRevision: currentRevision) {
            return Self.staleSourceWarningMessage
        }
        return nil
    }

    /// Guarantees that unsent discussion drafts do not overwrite newer in-memory edits.
    public func canSafelyRestoreDiscussionDraft(for recordID: String, currentInput: String) -> Bool {
        guard let draft = discussions[recordID], !draft.isEmpty else { return false }
        let trimmed = currentInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if currentInput == draft.text { return true }
        return false
    }

    // MARK: - Dictionary Drafts

    @discardableResult
    public func saveDictionaryDraft(
        entryID: String? = nil,
        originalTerm: String? = nil,
        term: String,
        aliases: [String] = [],
        meaning: String = ""
    ) -> Bool {
        guard term.count <= Self.maxTitleLength else {
            persistenceError = "Термін перевищує ліміт \(Self.maxTitleLength) символів."
            return false
        }
        guard meaning.count <= Self.maxTextLength else {
            persistenceError = "Значення перевищує ліміт \(Self.maxTextLength) символів."
            return false
        }
        for alias in aliases {
            guard alias.count <= Self.maxTitleLength else {
                persistenceError = "Псевдонім перевищує ліміт \(Self.maxTitleLength) символів."
                return false
            }
        }
        persistenceError = nil
        let draft = DictionaryEditorDraft(
            entryID: entryID,
            originalTerm: originalTerm,
            term: term,
            aliases: aliases,
            meaning: meaning,
            updatedAt: Date()
        )
        if draft.isEmpty {
            clearDictionaryDraft()
        } else {
            dictionary = draft
            isDirty = true
        }
        return true
    }

    @discardableResult
    public func saveDictionaryDraft(
        entryID: String? = nil,
        originalTerm: String? = nil,
        term: String,
        aliasesString: String,
        meaning: String
    ) -> Bool {
        let parsed = aliasesString
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return saveDictionaryDraft(
            entryID: entryID,
            originalTerm: originalTerm,
            term: term,
            aliases: parsed,
            meaning: meaning
        )
    }

    public func clearDictionaryDraft() {
        if dictionary != nil {
            dictionary = nil
            isDirty = true
        }
    }

    // MARK: - Views.DictionaryDraft integration bridge (internal to TinyBrain)

    func saveDictionaryDraft(_ draft: DictionaryDraft) {
        saveDictionaryDraft(
            entryID: draft.entry.id,
            originalTerm: draft.originalTerm,
            term: draft.term,
            aliasesString: draft.aliases,
            meaning: draft.meaning
        )
    }

    func restoreDictionaryDraft() -> DictionaryDraft? {
        guard let d = dictionary, !d.isEmpty else { return nil }
        let entry = DictionaryEntry(
            id: d.entryID ?? UUID().uuidString,
            term: d.term,
            aliases: d.aliases,
            meaning: d.meaning,
            source: "tinyBrain"
        )
        return DictionaryDraft(entry: entry, originalTerm: d.originalTerm)
    }

    // MARK: - Bulk Operations

    public func clearAll() {
        writing = nil
        assistant = nil
        discussions.removeAll()
        dictionary = nil
        isDirty = true
    }

    // MARK: - Persistence & Autosave

    public func load() {
        cancelAutosave()

        // Hardening 1: Symlink protection - refuse to read through symlinks (even broken symlinks)
        if Self.isSymbolicLink(at: fileURL) {
            loadError = "Відмовлено у читанні: файл чернеток є символьним посиланням."
            return
        }

        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue {
                loadError = "Шлях до файлу чернеток є каталогом: \(fileURL.path)"
                return
            }
        } else {
            writing = nil
            assistant = nil
            discussions = [:]
            dictionary = nil
            lastSavedSnapshot = nil
            isDirty = false
            loadError = nil
            return
        }

        do {
            let resValues = try fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey])
            if resValues.isSymbolicLink == true {
                loadError = "Відмовлено у читанні: файл чернеток є символьним посиланням."
                return
            }

            // Hardening 2: File size bound check BEFORE reading into memory
            if let fileSize = resValues.fileSize, fileSize > Self.maxFileSizeBytes {
                loadError = "Файл чернеток перевищує максимальний дозволений розмір \(Self.maxFileSizeBytes) байт."
                return
            }

            let data = try Data(contentsOf: fileURL)
            guard !data.isEmpty else {
                writing = nil
                assistant = nil
                discussions = [:]
                dictionary = nil
                lastSavedSnapshot = nil
                isDirty = false
                loadError = nil
                return
            }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let snapshot = try decoder.decode(DraftSnapshot.self, from: data)

            // Hardening 3: Validate schema version
            guard snapshot.schemaVersion == 1 else {
                loadError = "Непідтримувана версія схеми чернеток: \(snapshot.schemaVersion)."
                return
            }

            self.writing = snapshot.writing
            self.assistant = snapshot.assistant
            self.discussions = snapshot.discussions
            self.dictionary = snapshot.dictionary
            self.lastSavedSnapshot = snapshot
            self.lastSavedAt = snapshot.savedAt
            self.isDirty = false
            self.loadError = nil
        } catch {
            // Hardening 4: Corrupted file preserves bad file and records error; do NOT overwrite!
            self.loadError = "Помилка завантаження чернеток: \(error.localizedDescription)"
        }
    }

    @discardableResult
    public func save() -> Bool {
        cancelAutosave()
        // If there was a load error, block overwrite to prevent destroying recovery evidence
        guard loadError == nil else {
            persistenceError = "Збереження заблоковано через помилку завантаження файлу чернеток: \(loadError ?? "")"
            return false
        }

        // Hardening: Refuse to write to or through a symbolic link
        if Self.isSymbolicLink(at: fileURL) {
            persistenceError = "Відмовлено у записі: файл чернеток є символьним посиланням."
            return false
        }

        let now = Date()
        let snapshot = DraftSnapshot(
            schemaVersion: 1,
            writing: writing,
            assistant: assistant,
            discussions: discussions,
            dictionary: dictionary,
            savedAt: now
        )

        // Avoid infinite autosave or unnecessary writes if nothing changed
        if let last = lastSavedSnapshot,
           last.writing == snapshot.writing,
           last.assistant == snapshot.assistant,
           last.discussions == snapshot.discussions,
           last.dictionary == snapshot.dictionary {
            isDirty = false
            return true
        }

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)

            guard data.count <= Self.maxFileSizeBytes else {
                persistenceError = "Розмір закодованих чернеток перевищує ліміт."
                return false
            }

            try Self.atomicWritePrivate(data: data, to: fileURL)
            lastSavedSnapshot = snapshot
            lastSavedAt = now
            isDirty = false
            persistenceError = nil
            return true
        } catch {
            persistenceError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func saveIfDirty() -> Bool {
        guard isDirty else { return false }
        return save()
    }

    public func scheduleAutosave(delay: TimeInterval = 0.5) {
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self = self else { return }
            self.saveIfDirty()
        }
    }

    public func cancelAutosave() {
        autosaveTask?.cancel()
        autosaveTask = nil
    }

    // MARK: - Atomic Private Storage Helper

    public static func isSymbolicLink(at url: URL) -> Bool {
        var statBuf = stat()
        if lstat(url.path, &statBuf) == 0 {
            return (statBuf.st_mode & S_IFMT) == S_IFLNK
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let type = attrs[.type] as? FileAttributeType,
           type == .typeSymbolicLink {
            return true
        }
        return false
    }

    private static func atomicWritePrivate(data: Data, to destinationURL: URL) throws {
        if isSymbolicLink(at: destinationURL) {
            throw CocoaError(.fileWriteNoPermission)
        }

        let parentDir = destinationURL.deletingLastPathComponent()
        if isSymbolicLink(at: parentDir) {
            throw CocoaError(.fileWriteNoPermission)
        }

        try FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )

        let tempURL = parentDir.appendingPathComponent(".\(destinationURL.lastPathComponent).tmp.\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        // Write raw data with 0o600 permissions at creation time
        let created = FileManager.default.createFile(
            atPath: tempURL.path,
            contents: data,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o600))]
        )
        guard created else {
            throw CocoaError(.fileWriteUnknown)
        }

        // Atomic swap
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        }

        // Ensure final destination preserves 0o600
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))],
            ofItemAtPath: destinationURL.path
        )
    }
}
