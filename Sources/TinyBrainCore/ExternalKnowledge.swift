import Foundation
import SQLite3

public enum ExternalKnowledgeKind: String, Codable, CaseIterable, Hashable, Sendable {
    case person
    case project
    case claim
    case task
}

public struct ExternalKnowledgeCitation: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case segment
        case chunk
    }

    public let id: String
    public let text: String
    public let kind: Kind
    public let meetingID: String?
    public let speakerLabel: String?
    public let startMs: Int?

    public init(
        id: String,
        text: String,
        kind: Kind,
        meetingID: String? = nil,
        speakerLabel: String? = nil,
        startMs: Int? = nil
    ) {
        self.id = id
        self.text = text
        self.kind = kind
        self.meetingID = meetingID
        self.speakerLabel = speakerLabel
        self.startMs = startMs
    }
}

public struct ExternalKnowledgeSnapshot: Codable, Equatable, Sendable {
    public let sourceURL: URL
    public let schemaVersion: Int
    public let entries: [ExternalKnowledgeEntry]

    public init(sourceURL: URL, schemaVersion: Int, entries: [ExternalKnowledgeEntry]) {
        self.sourceURL = sourceURL
        self.schemaVersion = schemaVersion
        self.entries = entries
    }

    public var isEmpty: Bool { entries.isEmpty }
}

public struct ExternalKnowledgeEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let sourceID: String
    public let kind: ExternalKnowledgeKind
    public let title: String
    public let body: String
    public let status: String?
    /// Canonical tinyVoice segment and document-chunk IDs, unchanged.
    public let sourceIDs: [String]
    /// Stable, type-prefixed IDs such as `person:...`, `meeting:...`, and `claim:...`.
    public let relatedIDs: [String]
    public let citations: [ExternalKnowledgeCitation]
    public let createdAt: Date?
    public let updatedAt: Date?
    public let startedAt: Date?
    public let dueAt: Date?
    public let extractedAt: Date?

    public init(
        sourceID: String,
        kind: ExternalKnowledgeKind,
        title: String,
        body: String,
        status: String? = nil,
        sourceIDs: [String] = [],
        relatedIDs: [String] = [],
        citations: [ExternalKnowledgeCitation] = [],
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        startedAt: Date? = nil,
        dueAt: Date? = nil,
        extractedAt: Date? = nil
    ) {
        self.id = "\(kind.rawValue):\(sourceID)"
        self.sourceID = sourceID
        self.kind = kind
        self.title = title
        self.body = body
        self.status = status
        self.sourceIDs = Array(Set(sourceIDs)).sorted()
        self.relatedIDs = Array(Set(relatedIDs)).sorted()
        self.citations = citations
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.startedAt = startedAt
        self.dueAt = dueAt
        self.extractedAt = extractedAt
    }
}

public enum ExternalKnowledgeError: Error, Equatable, LocalizedError, Sendable {
    case openFailed(String)
    case invalidSchema(String)
    case invalidData(String)
    case limitExceeded(String)
    case sqlite(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let message): return "Не вдалося відкрити базу знань tinyVoice лише для читання: \(message)"
        case .invalidSchema(let message): return "Непідтримувана схема бази знань tinyVoice: \(message)"
        case .invalidData(let message): return "Некоректні дані в базі знань tinyVoice: \(message)"
        case .limitExceeded(let message): return "Знімок знань tinyVoice перевищує ліміт читання: \(message)"
        case .sqlite(let message): return "Не вдалося прочитати базу знань tinyVoice: \(message)"
        }
    }
}

public enum TinyVoiceKnowledgeReader {
    public static func load(databaseURL: URL) throws -> ExternalKnowledgeSnapshot {
        guard databaseURL.isFileURL else {
            throw ExternalKnowledgeError.openFailed("адреса бази має бути локальним файловим URL")
        }
        let values: URLResourceValues
        do {
            values = try databaseURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        } catch {
            throw ExternalKnowledgeError.openFailed(error.localizedDescription)
        }
        guard values.isSymbolicLink != true else {
            throw ExternalKnowledgeError.openFailed("символічні посилання не дозволені")
        }
        guard values.isRegularFile == true else {
            throw ExternalKnowledgeError.openFailed("адреса не вказує на звичайний файл")
        }

        let database = try ReadOnlyKnowledgeDatabase(url: databaseURL)
        try database.exec("PRAGMA query_only = ON")
        guard sqlite3_db_readonly(database.handle, "main") == 1 else {
            throw ExternalKnowledgeError.openFailed("SQLite не відкрив основну базу лише для читання")
        }

        try database.exec("BEGIN")
        var transactionOpen = true
        defer {
            if transactionOpen { try? database.exec("ROLLBACK") }
        }

        let schemaVersion = try database.validateSchema()
        let entries = try readEntries(from: database)
        try database.exec("COMMIT")
        transactionOpen = false

        return ExternalKnowledgeSnapshot(
            sourceURL: databaseURL.standardizedFileURL,
            schemaVersion: schemaVersion,
            entries: entries
        )
    }

    private static func readEntries(from database: ReadOnlyKnowledgeDatabase) throws -> [ExternalKnowledgeEntry] {
        var personSpeakers: [String: [String]] = [:]
        for row in try database.query("SELECT person_id, speaker_id FROM person_speaker ORDER BY person_id, speaker_id", map: { statement in
            (try database.id(statement, 0, field: "person_speaker.person_id"),
             try database.id(statement, 1, field: "person_speaker.speaker_id"))
        }) {
            let item = "speaker:\(row.1)"
            if !personSpeakers[row.0, default: []].contains(item) {
                personSpeakers[row.0, default: []].append(item)
            }
        }

        var projectMeetings: [String: [String]] = [:]
        for row in try database.query("SELECT project_id, meeting_id FROM meeting_project ORDER BY project_id, meeting_id", map: { statement in
            (try database.id(statement, 0, field: "meeting_project.project_id"),
             try database.id(statement, 1, field: "meeting_project.meeting_id"))
        }) {
            let item = "meeting:\(row.1)"
            if !projectMeetings[row.0, default: []].contains(item) {
                projectMeetings[row.0, default: []].append(item)
            }
        }

        var claimSegments: [String: [String]] = [:]
        var claimCitations: [String: [ExternalKnowledgeCitation]] = [:]
        for row in try database.query("""
            SELECT claim_segment.claim_id, claim_segment.segment_id,
                   COALESCE(segment.text_edited, segment.text), segment.meeting_id,
                   segment.speaker_id, segment.start_ms
            FROM claim_segment
            LEFT JOIN segment ON segment.segment_id = claim_segment.segment_id
            ORDER BY claim_segment.claim_id, claim_segment.segment_id
            """, map: { statement in
            (try database.id(statement, 0, field: "claim_segment.claim_id"),
             try database.id(statement, 1, field: "claim_segment.segment_id"),
             try database.text(statement, 2, field: "segment text"),
             try database.text(statement, 3, field: "segment.meeting_id"),
             try database.text(statement, 4, field: "segment.speaker_id"),
             try database.integer(statement, 5, field: "segment.start_ms"))
        }) {
            if !claimSegments[row.0, default: []].contains(row.1) {
                claimSegments[row.0, default: []].append(row.1)
            }
            if let text = row.2 {
                claimCitations[row.0, default: []].append(ExternalKnowledgeCitation(
                    id: row.1,
                    text: text,
                    kind: .segment,
                    meetingID: row.3,
                    speakerLabel: row.4,
                    startMs: row.5
                ))
            }
        }

        var claimChunks: [String: [String]] = [:]
        var claimDocuments: [String: [String]] = [:]
        for row in try database.query("""
            SELECT claim_chunk.claim_id, claim_chunk.chunk_id, claim_chunk.document_id,
                   document_chunk.text
            FROM claim_chunk
            LEFT JOIN document_chunk ON document_chunk.id = claim_chunk.chunk_id
            ORDER BY claim_chunk.claim_id, claim_chunk.chunk_id
            """, map: { statement in
            (try database.id(statement, 0, field: "claim_chunk.claim_id"),
             try database.id(statement, 1, field: "claim_chunk.chunk_id"),
             try database.text(statement, 2, field: "claim_chunk.document_id"),
             try database.text(statement, 3, field: "document_chunk.text"))
        }) {
            if !claimChunks[row.0, default: []].contains(row.1) {
                claimChunks[row.0, default: []].append(row.1)
            }
            if let documentID = row.2, !documentID.isEmpty {
                let docItem = "document:\(documentID)"
                if !claimDocuments[row.0, default: []].contains(docItem) {
                    claimDocuments[row.0, default: []].append(docItem)
                }
            }
            if let text = row.3 {
                claimCitations[row.0, default: []].append(ExternalKnowledgeCitation(
                    id: row.1,
                    text: text,
                    kind: .chunk
                ))
            }
        }

        var taskSegments: [String: [String]] = [:]
        var taskCitations: [String: [ExternalKnowledgeCitation]] = [:]
        for row in try database.query("""
            SELECT task_segment.task_id, task_segment.segment_id,
                   COALESCE(segment.text_edited, segment.text), segment.meeting_id,
                   segment.speaker_id, segment.start_ms
            FROM task_segment
            LEFT JOIN segment ON segment.segment_id = task_segment.segment_id
            ORDER BY task_segment.task_id, task_segment.segment_id
            """, map: { statement in
            (try database.id(statement, 0, field: "task_segment.task_id"),
             try database.id(statement, 1, field: "task_segment.segment_id"),
             try database.text(statement, 2, field: "segment text"),
             try database.text(statement, 3, field: "segment.meeting_id"),
             try database.text(statement, 4, field: "segment.speaker_id"),
             try database.integer(statement, 5, field: "segment.start_ms"))
        }) {
            if !taskSegments[row.0, default: []].contains(row.1) {
                taskSegments[row.0, default: []].append(row.1)
            }
            if let text = row.2 {
                taskCitations[row.0, default: []].append(ExternalKnowledgeCitation(
                    id: row.1,
                    text: text,
                    kind: .segment,
                    meetingID: row.3,
                    speakerLabel: row.4,
                    startMs: row.5
                ))
            }
        }

        let people = try database.query("SELECT id, name, company, role, notes, created_at, updated_at FROM person ORDER BY id") { statement in
            let sourceID = try database.id(statement, 0, field: "person.id")
            return ExternalKnowledgeEntry(
                sourceID: sourceID,
                kind: .person,
                title: try database.requiredText(statement, 1, field: "person.name"),
                body: joined([
                    try database.text(statement, 2, field: "person.company"),
                    try database.text(statement, 3, field: "person.role"),
                    try database.text(statement, 4, field: "person.notes")
                ]),
                relatedIDs: personSpeakers[sourceID] ?? [],
                createdAt: try database.date(statement, 5, field: "person.created_at", required: true),
                updatedAt: try database.date(statement, 6, field: "person.updated_at", required: true)
            )
        }

        let projects = try database.query("SELECT id, name, objective, constraints, started_at, due_at, notes, created_at, updated_at FROM project ORDER BY id") { statement in
            let sourceID = try database.id(statement, 0, field: "project.id")
            return ExternalKnowledgeEntry(
                sourceID: sourceID,
                kind: .project,
                title: try database.requiredText(statement, 1, field: "project.name"),
                body: joined([
                    try database.text(statement, 2, field: "project.objective"),
                    try database.text(statement, 3, field: "project.constraints"),
                    try database.text(statement, 6, field: "project.notes")
                ]),
                relatedIDs: projectMeetings[sourceID] ?? [],
                createdAt: try database.date(statement, 7, field: "project.created_at", required: true),
                updatedAt: try database.date(statement, 8, field: "project.updated_at", required: true),
                startedAt: try database.date(statement, 4, field: "project.started_at"),
                dueAt: try database.date(statement, 5, field: "project.due_at")
            )
        }

        let claims = try database.query("SELECT id, text, meeting_id, speaker_id, person_id, extracted_at, status, supersedes_id, last_edited_at FROM claim ORDER BY id") { statement in
            let sourceID = try database.id(statement, 0, field: "claim.id")
            let text = try database.requiredText(statement, 1, field: "claim.text")
            let status = try database.requiredText(statement, 6, field: "claim.status")
            guard ["proposed", "confirmed", "rejected", "superseded"].contains(status) else {
                throw ExternalKnowledgeError.invalidData("claim \(sourceID) has unknown status \(status)")
            }
            var relatedIDs = claimDocuments[sourceID] ?? []
            if let meetingID = try database.text(statement, 2, field: "claim.meeting_id"), !meetingID.isEmpty { relatedIDs.append("meeting:\(meetingID)") }
            if let speakerID = try database.text(statement, 3, field: "claim.speaker_id"), !speakerID.isEmpty { relatedIDs.append("speaker:\(speakerID)") }
            if let personID = try database.text(statement, 4, field: "claim.person_id"), !personID.isEmpty { relatedIDs.append("person:\(personID)") }
            if let supersedesID = try database.text(statement, 7, field: "claim.supersedes_id"), !supersedesID.isEmpty { relatedIDs.append("claim:\(supersedesID)") }
            return ExternalKnowledgeEntry(
                sourceID: sourceID,
                kind: .claim,
                title: text,
                body: text,
                status: status,
                sourceIDs: ((claimSegments[sourceID] ?? []) + (claimChunks[sourceID] ?? [])).sorted(),
                relatedIDs: relatedIDs.sorted(),
                citations: claimCitations[sourceID] ?? [],
                updatedAt: try database.date(statement, 8, field: "claim.last_edited_at"),
                extractedAt: try database.date(statement, 5, field: "claim.extracted_at", required: true)
            )
        }

        let tasks = try database.query("SELECT id, text, owner_person_id, status, due_at, source_claim_id, created_at FROM task ORDER BY id") { statement in
            let sourceID = try database.id(statement, 0, field: "task.id")
            let text = try database.requiredText(statement, 1, field: "task.text")
            let status = try database.requiredText(statement, 3, field: "task.status")
            guard ["open", "done", "dropped"].contains(status) else {
                throw ExternalKnowledgeError.invalidData("task \(sourceID) has unknown status \(status)")
            }
            var relatedIDs: [String] = []
            if let personID = try database.text(statement, 2, field: "task.owner_person_id"), !personID.isEmpty { relatedIDs.append("person:\(personID)") }
            if let claimID = try database.text(statement, 5, field: "task.source_claim_id"), !claimID.isEmpty { relatedIDs.append("claim:\(claimID)") }
            return ExternalKnowledgeEntry(
                sourceID: sourceID,
                kind: .task,
                title: text,
                body: text,
                status: status,
                sourceIDs: taskSegments[sourceID] ?? [],
                relatedIDs: relatedIDs.sorted(),
                citations: taskCitations[sourceID] ?? [],
                createdAt: try database.date(statement, 6, field: "task.created_at", required: true),
                dueAt: try database.date(statement, 4, field: "task.due_at")
            )
        }

        return people + projects + claims + tasks
    }

    private static func joined(_ values: [String?]) -> String {
        values.compactMap { $0 }.joined(separator: "\n")
    }
}

private final class ReadOnlyKnowledgeDatabase {
    private static let supportedSchemaVersion = 4
    private static let maximumRows = 10_000
    private static let maximumFieldBytes = 1_000_000
    private static let maximumTotalTextBytes = 16_000_000

    private static let expectedSchema: [String: Set<String>] = [
        "schema_version": ["version", "applied_at"],
        "meeting": ["id", "started_at", "ended_at", "summary_text"],
        "segment": ["segment_id", "meeting_id", "speaker_id", "profile_id", "start_ms", "end_ms", "text", "text_edited", "language", "stt_confidence", "diarization_confidence", "is_partial", "lane", "chunk_index"],
        "person": ["id", "name", "company", "role", "notes", "created_at", "updated_at"],
        "person_speaker": ["person_id", "speaker_id"],
        "project": ["id", "name", "objective", "constraints", "started_at", "due_at", "notes", "created_at", "updated_at"],
        "meeting_project": ["meeting_id", "project_id"],
        "document": ["id", "title", "source_path", "checksum", "extracted_at", "byte_count", "project_id", "person_id"],
        "document_chunk": ["id", "document_id", "ordinal", "start_offset", "end_offset", "text"],
        "claim": ["id", "text", "meeting_id", "speaker_id", "person_id", "extracted_at", "confidence", "status", "supersedes_id", "last_edited_at"],
        "claim_segment": ["claim_id", "segment_id"],
        "claim_chunk": ["claim_id", "chunk_id", "document_id"],
        "task": ["id", "text", "owner_person_id", "status", "due_at", "source_claim_id", "created_at"],
        "task_segment": ["task_id", "segment_id"]
    ]

    let handle: OpaquePointer?
    private var rowsRead = 0
    private var textBytesRead = 0
    private let fractionalFormatter: ISO8601DateFormatter
    private let plainFormatter: ISO8601DateFormatter

    init(url: URL) throws {
        var opened: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &opened, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let opened else {
            let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(result))"
            sqlite3_close(opened)
            throw ExternalKnowledgeError.openFailed(message)
        }
        handle = opened
        sqlite3_extended_result_codes(opened, 1)
        sqlite3_busy_timeout(opened, 3_000)

        fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        plainFormatter = ISO8601DateFormatter()
        plainFormatter.formatOptions = [.withInternetDateTime]
    }

    deinit { sqlite3_close(handle) }

    func validateSchema() throws -> Int {
        for table in Self.expectedSchema.keys.sorted() {
            let columns = Set(try query("PRAGMA table_info(\(table))", countTowardsLimit: false) { statement in
                try text(statement, 1, field: "\(table) column", countTowardsLimit: false) ?? ""
            })
            let missing = Self.expectedSchema[table, default: []].subtracting(columns)
            guard !columns.isEmpty, missing.isEmpty else {
                throw ExternalKnowledgeError.invalidSchema("у таблиці \(table) бракує полів: \(missing.sorted().joined(separator: ", "))")
            }
        }

        let versions: [Int] = try query("SELECT MAX(version) FROM schema_version", countTowardsLimit: false) { statement in
            guard sqlite3_column_type(statement, 0) != SQLITE_NULL else {
                throw ExternalKnowledgeError.invalidSchema("у schema_version немає застосованої міграції")
            }
            return Int(sqlite3_column_int64(statement, 0))
        }
        guard let version = versions.first, version == Self.supportedSchemaVersion else {
            throw ExternalKnowledgeError.invalidSchema("підтримується лише версія \(Self.supportedSchemaVersion), отримано \(versions.first.map { String($0) } ?? "відсутню версію")")
        }
        return version
    }

    func exec(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<Int8>?
        let result = sqlite3_exec(handle, sql, nil, nil, &errorPointer)
        guard result == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? lastError
            sqlite3_free(errorPointer)
            throw ExternalKnowledgeError.sqlite(message)
        }
    }

    func query<T>(
        _ sql: String,
        countTowardsLimit: Bool = true,
        map: (OpaquePointer) throws -> T
    ) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ExternalKnowledgeError.sqlite(lastError)
        }
        defer { sqlite3_finalize(statement) }

        var values: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                if countTowardsLimit {
                    rowsRead += 1
                    guard rowsRead <= Self.maximumRows else {
                        throw ExternalKnowledgeError.limitExceeded("more than \(Self.maximumRows) rows")
                    }
                }
                values.append(try map(statement))
            case SQLITE_DONE:
                return values
            default:
                throw ExternalKnowledgeError.sqlite(lastError)
            }
        }
    }

    func id(_ statement: OpaquePointer, _ index: Int32, field: String) throws -> String {
        let value = try requiredText(statement, index, field: field)
        guard !value.isEmpty else { throw ExternalKnowledgeError.invalidData("\(field) is empty") }
        return value
    }

    func requiredText(_ statement: OpaquePointer, _ index: Int32, field: String) throws -> String {
        guard let value = try text(statement, index, field: field) else {
            throw ExternalKnowledgeError.invalidData("\(field) is NULL")
        }
        return value
    }

    func integer(_ statement: OpaquePointer, _ index: Int32, field: String) throws -> Int? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        let rawValue = sqlite3_column_int64(statement, index)
        guard let value = Int(exactly: rawValue) else {
            throw ExternalKnowledgeError.invalidData("\(field) не вміщується в Int")
        }
        return value
    }

    func text(
        _ statement: OpaquePointer,
        _ index: Int32,
        field: String,
        countTowardsLimit: Bool = true
    ) throws -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        let byteCount = Int(sqlite3_column_bytes(statement, index))
        guard byteCount <= Self.maximumFieldBytes else {
            throw ExternalKnowledgeError.limitExceeded("\(field) exceeds \(Self.maximumFieldBytes) bytes")
        }
        if countTowardsLimit {
            guard textBytesRead <= Self.maximumTotalTextBytes - byteCount else {
                throw ExternalKnowledgeError.limitExceeded("more than \(Self.maximumTotalTextBytes) text bytes")
            }
            textBytesRead += byteCount
        }
        guard byteCount > 0 else { return "" }
        guard let pointer = sqlite3_column_text(statement, index),
              let value = String(bytes: UnsafeBufferPointer(start: pointer, count: byteCount), encoding: .utf8) else {
            throw ExternalKnowledgeError.invalidData("\(field) is not valid UTF-8")
        }
        return value
    }

    func date(
        _ statement: OpaquePointer,
        _ index: Int32,
        field: String,
        required: Bool = false
    ) throws -> Date? {
        guard let value = try text(statement, index, field: field) else {
            if required { throw ExternalKnowledgeError.invalidData("\(field) is NULL") }
            return nil
        }
        guard let date = fractionalFormatter.date(from: value) ?? plainFormatter.date(from: value) else {
            throw ExternalKnowledgeError.invalidData("\(field) is not an ISO-8601 timestamp")
        }
        return date
    }

    private var lastError: String {
        handle.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite database unavailable"
    }
}
