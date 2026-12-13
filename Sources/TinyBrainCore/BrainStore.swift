import Foundation
import SQLite3

public final class BrainStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    public let url: URL
    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw BrainError.storage("Не вдалося відкрити локальну базу.")
        }
        sqlite3_busy_timeout(db, 3000)
        try exec("PRAGMA journal_mode=WAL")
        try exec("CREATE TABLE IF NOT EXISTS memories (id TEXT PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL, kind TEXT NOT NULL, date REAL NOT NULL, fingerprint TEXT NOT NULL, payload TEXT NOT NULL)")
        try exec("CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts USING fts5(id UNINDEXED, title, body, tokenize='unicode61 remove_diacritics 2')")
        try exec("CREATE TABLE IF NOT EXISTS dictionary (key TEXT PRIMARY KEY, payload TEXT NOT NULL)")
        try exec("CREATE TABLE IF NOT EXISTS forgotten (id TEXT PRIMARY KEY)")
        try exec("CREATE TABLE IF NOT EXISTS hidden_terms (key TEXT PRIMARY KEY)")
        try exec("CREATE TABLE IF NOT EXISTS manual_terms (key TEXT PRIMARY KEY)")
        try exec("CREATE TABLE IF NOT EXISTS record_workspaces (record_id TEXT NOT NULL, source_hash TEXT NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(record_id,source_hash))")
    }
    deinit { sqlite3_close(db) }

    public func ingest(_ batch: ImportBatch) throws -> ImportStats {
        lock.lock(); defer { lock.unlock() }
        var stats = ImportStats()
        try exec("BEGIN IMMEDIATE")
        do {
            for (path, currentIDs) in batch.replacements {
                for row in try rows("SELECT id FROM memories WHERE json_extract(payload,'$.sourcePath')=?",[path]) where !currentIDs.contains(row[0]) {
                    try exec("DELETE FROM memories_fts WHERE id=?",[row[0]])
                    try exec("DELETE FROM memories WHERE id=?",[row[0]])
                    try exec("DELETE FROM record_workspaces WHERE record_id=?",[row[0]])
                    stats.updated += 1
                }
            }
            for record in batch.records {
                if try !rows("SELECT id FROM forgotten WHERE id=?", [record.id]).isEmpty { continue }
                let fingerprint = MemoryRecord.digest(record.title + "\n" + record.body + "\n" + record.kind.rawValue)
                let old = try rows("SELECT fingerprint FROM memories WHERE id=?", [record.id]).first?.first
                if record.body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    try exec("DELETE FROM memories_fts WHERE id=?", [record.id])
                    try exec("DELETE FROM memories WHERE id=?", [record.id])
                    try exec("DELETE FROM record_workspaces WHERE record_id=?", [record.id])
                    if old != nil { stats.updated += 1 }
                    continue
                }
                if old == fingerprint { stats.unchanged += 1; continue }
                let payload = String(decoding: try encoder.encode(record), as: UTF8.self)
                try exec("INSERT OR REPLACE INTO memories VALUES(?,?,?,?,?,?,?)", [record.id, record.title, record.body, record.kind.rawValue, String(record.createdAt.timeIntervalSince1970), fingerprint, payload])
                try exec("DELETE FROM memories_fts WHERE id=?", [record.id])
                try exec("INSERT INTO memories_fts(id,title,body) VALUES(?,?,?)", [record.id, record.title, record.body])
                if old == nil { stats.inserted += 1 } else { stats.updated += 1 }
            }
            for entry in batch.dictionary {
                let key = Self.wordKey(entry.term)
                guard !key.isEmpty else { continue }
                if try !rows("SELECT key FROM hidden_terms WHERE key=?", [key]).isEmpty { continue }
                if try !rows("SELECT key FROM manual_terms WHERE key=?", [key]).isEmpty { continue }
                if let raw = try rows("SELECT payload FROM dictionary WHERE key=?", [key]).first?.first,
                   var existing = try? decoder.decode(DictionaryEntry.self, from: Data(raw.utf8)) {
                    // Imported entries may add aliases; they must not overwrite a user's definition.
                    let merged = Array(Set(entry.aliases)).sorted()
                    if existing.aliases != merged {
                        existing.aliases = merged
                        try saveDictionaryLocked(existing)
                        stats.dictionary += 1
                    }
                } else { try saveDictionaryLocked(entry); stats.dictionary += 1 }
            }
            try exec("COMMIT")
            return stats
        } catch { try? exec("ROLLBACK"); throw error }
    }

    public func records(kind: MemoryKind? = nil, limit: Int = 5000) throws -> [MemoryRecord] {
        lock.lock(); defer { lock.unlock() }
        let sql = kind == nil ? "SELECT payload FROM memories ORDER BY date DESC LIMIT ?" : "SELECT payload FROM memories WHERE kind=? ORDER BY date DESC LIMIT ?"
        let values = kind.map { [$0.rawValue, String(limit)] } ?? [String(limit)]
        return try rows(sql, values).map { try decoder.decode(MemoryRecord.self, from: Data($0[0].utf8)) }
    }

    public func record(id: String) throws -> MemoryRecord? {
        lock.lock(); defer { lock.unlock() }
        guard let payload = try rows("SELECT payload FROM memories WHERE id=? LIMIT 1", [id]).first?.first else { return nil }
        return try decoder.decode(MemoryRecord.self, from: Data(payload.utf8))
    }

    public func search(_ query: String, kind: MemoryKind? = nil, limit: Int = 40) throws -> [SearchHit] {
        lock.lock(); defer { lock.unlock() }
        var terms = Self.tokens(query)
        guard !terms.isEmpty else { return try records(kind: kind, limit: limit).map { SearchHit(record: $0, excerpt: String($0.evidenceText.prefix(280))) } }
        for entry in try dictionary() {
            let inputs = [entry.term] + entry.aliases
            if inputs.contains(where: { query.localizedCaseInsensitiveContains($0) && !$0.isEmpty }) { terms += Self.tokens(entry.term) }
        }
        let meaningful = terms.filter { !Self.stopWords.contains($0.lowercased()) }
        if !meaningful.isEmpty { terms = meaningful }
        terms = Array(Set(terms)).sorted()
        let match = terms.prefix(12).map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"*" }.joined(separator: " OR ")
        var sql = "SELECT m.payload FROM memories_fts f JOIN memories m ON m.id=f.id WHERE memories_fts MATCH ?"
        var args = [match]
        if let kind { sql += " AND m.kind=?"; args.append(kind.rawValue) }
        sql += " ORDER BY bm25(memories_fts,0.0,3.0,1.0),m.date DESC LIMIT ?"; args.append(String(limit))
        return try rows(sql, args).map {
            let record = try decoder.decode(MemoryRecord.self, from: Data($0[0].utf8))
            return SearchHit(record: record, excerpt: Self.excerpt(record.evidenceText, terms: terms))
        }
    }

    public func dictionary() throws -> [DictionaryEntry] {
        lock.lock(); defer { lock.unlock() }
        return try rows("SELECT payload FROM dictionary ORDER BY key").map { try decoder.decode(DictionaryEntry.self, from: Data($0[0].utf8)) }
    }

    public func saveDictionary(_ entry: DictionaryEntry, replacing original: String? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        guard !entry.term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BrainError.storage("Вкажіть слово або назву.") }
        try exec("BEGIN IMMEDIATE")
        do {
            try exec("DELETE FROM hidden_terms WHERE key=?", [Self.wordKey(entry.term)])
            if (original == nil || original.map(Self.wordKey) != Self.wordKey(entry.term)), try !rows("SELECT key FROM dictionary WHERE key=?", [Self.wordKey(entry.term)]).isEmpty {
                throw BrainError.storage("Таке слово вже є у словнику. Відкрийте його для редагування.")
            }
            if let original, Self.wordKey(original) != Self.wordKey(entry.term) {
                try exec("DELETE FROM dictionary WHERE key=?", [Self.wordKey(original)])
                try exec("INSERT OR IGNORE INTO hidden_terms VALUES(?)", [Self.wordKey(original)])
            }
            try saveDictionaryLocked(entry)
            try exec("INSERT OR IGNORE INTO manual_terms VALUES(?)", [Self.wordKey(entry.term)])
            try exec("COMMIT")
        } catch { try? exec("ROLLBACK"); throw error }
    }
    private func saveDictionaryLocked(_ entry: DictionaryEntry) throws {
        let json = String(decoding: try encoder.encode(entry), as: UTF8.self)
        try exec("INSERT OR REPLACE INTO dictionary VALUES(?,?)", [Self.wordKey(entry.term), json])
    }
    public func removeDictionary(_ term: String) throws {
        lock.lock(); defer { lock.unlock() }
        try exec("BEGIN IMMEDIATE")
        do {
            try exec("INSERT OR IGNORE INTO hidden_terms VALUES(?)", [Self.wordKey(term)])
            try exec("DELETE FROM dictionary WHERE key=?", [Self.wordKey(term)])
            try exec("COMMIT")
        } catch { try? exec("ROLLBACK"); throw error }
    }
    public func forget(_ record: MemoryRecord) throws {
        try forgetRecord(id: record.id)
    }
    public func forgetRecord(id: String) throws {
        lock.lock(); defer { lock.unlock() }
        try exec("BEGIN IMMEDIATE")
        do {
            try exec("INSERT OR IGNORE INTO forgotten VALUES(?)", [id])
            try exec("DELETE FROM memories_fts WHERE id=?", [id])
            try exec("DELETE FROM memories WHERE id=?", [id])
            try exec("DELETE FROM record_workspaces WHERE record_id=?", [id])
            try exec("COMMIT")
        } catch { try? exec("ROLLBACK"); throw error }
    }
    public func counts() throws -> [MemoryKind: Int] {
        lock.lock(); defer { lock.unlock() }
        var result: [MemoryKind: Int] = [:]
        for row in try rows("SELECT kind,count(*) FROM memories GROUP BY kind") {
            if let kind = MemoryKind(rawValue: row[0]) { result[kind] = Int(row[1]) ?? 0 }
        }
        return result
    }
    public static func tokens(_ text: String) -> [String] {
        text.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 1 }
    }
    public func workspace(for record:MemoryRecord) throws -> RecordWorkspace? {
        lock.lock(); defer { lock.unlock() }
        guard let current = try rows("SELECT body FROM memories WHERE id=?",[record.id]).first?.first, current == record.body else { return nil }
        let hash = MemoryRecord.digest(record.body)
        guard let payload = try rows("SELECT payload FROM record_workspaces WHERE record_id=? AND source_hash=?",[record.id,hash]).first?.first else { return nil }
        let value = try decoder.decode(RecordWorkspace.self,from:Data(payload.utf8))
        guard value.recordID == record.id, value.sourceHash == hash, value.brief.sourceHash == hash else { throw BrainError.storage("Підсумок належить іншій версії джерела.") }
        return value
    }
    public func saveWorkspace(_ value:RecordWorkspace,for record:MemoryRecord) throws {
        lock.lock(); defer { lock.unlock() }
        let hash = MemoryRecord.digest(record.body)
        guard value.recordID == record.id, value.sourceHash == hash, value.brief.sourceHash == hash,
              try rows("SELECT body FROM memories WHERE id=?",[record.id]).first?.first == record.body else { throw BrainError.storage("Джерело змінилось або було забуте. Оновіть матеріал.") }
        let payload = String(decoding:try encoder.encode(value),as:UTF8.self)
        try exec("INSERT OR REPLACE INTO record_workspaces VALUES(?,?,?)",[record.id,hash,payload])
    }
    public func deleteWorkspaces(recordID: String) throws {
        lock.lock(); defer { lock.unlock() }
        try exec("DELETE FROM record_workspaces WHERE record_id=?", [recordID])
    }
    public func deleteWorkspaces(sourceHash: String) throws {
        lock.lock(); defer { lock.unlock() }
        try exec("DELETE FROM record_workspaces WHERE source_hash=?", [sourceHash])
    }
    public func createNote(title:String,body:String) throws -> MemoryRecord {
        let identifier = UUID().uuidString
        let directory = url.deletingLastPathComponent().appendingPathComponent("Notes",isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let original = directory.appendingPathComponent(identifier+".md")
        try Data(("# " + (title.isEmpty ? "Нотатка" : title) + "\n\n" + body).utf8).write(to:original,options:.atomic)
        let record = MemoryRecord(title:title.isEmpty ? "Нотатка" : title,body:body,kind:.note,sourcePath:original.path,sourceID:original.standardizedFileURL.path)
        _ = try ingest(ImportBatch(records:[record]))
        return record
    }
    public func createPortableArchive(in destinationParent:URL) throws -> URL {
        try PortableArchive.create(from:self,in:destinationParent)
    }
    func portableSnapshot(to destination:URL) throws -> PortableStoreSnapshot {
        lock.lock(); defer { lock.unlock() }
        try backupLocked(to:destination)
        let tables = [
            "memories":"memories",
            "dictionary":"dictionary",
            "forgotten":"forgotten",
            "hiddenTerms":"hidden_terms",
            "manualTerms":"manual_terms",
            "recordWorkspaces":"record_workspaces"
        ]
        var counts:[String:Int] = [:]
        for (key,table) in tables {
            counts[key] = Int(try rows("SELECT count(*) FROM \(table)").first?.first ?? "0") ?? 0
        }
        let notesRoot = url.deletingLastPathComponent().appendingPathComponent("Notes",isDirectory:true).standardizedFileURL
        var notesByPath:[String:PortableOwnedNoteSource] = [:]
        var noteBytes = 0
        for row in try rows("SELECT payload FROM memories") {
            let record = try decoder.decode(MemoryRecord.self,from:Data(row[0].utf8))
            let source = URL(fileURLWithPath:record.sourcePath).standardizedFileURL
            guard record.kind == .note, record.sourcePath.hasPrefix("/"),
                  source.deletingLastPathComponent() == notesRoot,
                  source.pathExtension.lowercased() == "md" else { continue }
            guard notesByPath[source.path] == nil else { continue }
            let values = try source.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true else {
                throw BrainError.storage("Файл нотатки відсутній або є символічним посиланням.")
            }
            let remaining = PortableArchive.ownedNotesByteLimit - noteBytes
            guard let size = values.fileSize, size <= remaining else {
                throw BrainError.storage("Нотатки перевищують ліміт переносного архіву 64 МіБ.")
            }
            let data = try portableNoteData(source,maxBytes:remaining)
            noteBytes += data.count
            notesByPath[source.path] = PortableOwnedNoteSource(
                filename:source.lastPathComponent,
                originalPath:source.path,
                data:data
            )
        }
        return PortableStoreSnapshot(counts:counts,ownedNotes:notesByPath.values.sorted { $0.originalPath < $1.originalPath })
    }
    private func portableNoteData(_ source:URL,maxBytes:Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom:source)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount:min(1024 * 1024,maxBytes - data.count + 1)), !chunk.isEmpty {
            guard data.count + chunk.count <= maxBytes else {
                throw BrainError.storage("Нотатки перевищують ліміт переносного архіву 64 МіБ.")
            }
            data.append(chunk)
        }
        return data
    }
    private func backupLocked(to destination:URL) throws {
        guard let db else { throw BrainError.storage("Локальна база недоступна.") }
        guard !FileManager.default.fileExists(atPath:destination.path) else { throw BrainError.storage("Файл резервної копії вже існує.") }
        var target:OpaquePointer?
        guard sqlite3_open_v2(destination.path,&target,SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,nil) == SQLITE_OK,
              let target else {
            if let target { sqlite3_close(target) }
            throw BrainError.storage("Не вдалося створити переносну копію бази.")
        }
        defer { sqlite3_close(target) }
        guard let backup = sqlite3_backup_init(target,"main",db,"main") else {
            throw BrainError.storage(String(cString:sqlite3_errmsg(target)))
        }
        var result = sqlite3_backup_step(backup,-1)
        var retries = 0
        while (result == SQLITE_BUSY || result == SQLITE_LOCKED), retries < 300 {
            sqlite3_sleep(10)
            retries += 1
            result = sqlite3_backup_step(backup,-1)
        }
        let finish = sqlite3_backup_finish(backup)
        guard result == SQLITE_DONE, finish == SQLITE_OK else {
            throw BrainError.storage(String(cString:sqlite3_errmsg(target)))
        }
        var message:UnsafeMutablePointer<CChar>?
        let journalResult = sqlite3_exec(target,"PRAGMA journal_mode=DELETE",nil,nil,&message)
        defer { sqlite3_free(message) }
        guard journalResult == SQLITE_OK else {
            throw BrainError.storage(message.map { String(cString:$0) } ?? String(cString:sqlite3_errmsg(target)))
        }
    }
    public static func wordKey(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")) }
    private static let stopWords: Set<String> = ["що","ми","на","та","це","як","де","коли","хто","про","для","щодо","the","and","what","when","who","about","was","were","with","from","does","how"]
    private static func excerpt(_ body: String, terms: [String]) -> String {
        if let range = terms.compactMap({ body.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) }).min(by: { $0.lowerBound < $1.lowerBound }) {
            let start = body.index(range.lowerBound, offsetBy: -90, limitedBy: body.startIndex) ?? body.startIndex
            let end = body.index(start, offsetBy: 450, limitedBy: body.endIndex) ?? body.endIndex
            return (start > body.startIndex ? "…" : "") + String(body[start..<end]) + (end < body.endIndex ? "…" : "")
        }
        return String(body.prefix(450))
    }
    private func statement(_ sql: String, _ values: [String]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw storageError() }
        for (i,value) in values.enumerated() {
            let rc = value.withCString { sqlite3_bind_text(stmt, Int32(i+1), $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            if rc != SQLITE_OK { sqlite3_finalize(stmt); throw storageError() }
        }
        return stmt
    }
    private func exec(_ sql: String, _ values: [String] = []) throws {
        let stmt = try statement(sql, values); defer { sqlite3_finalize(stmt) }
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW { result = sqlite3_step(stmt) }
        guard result == SQLITE_DONE else { throw storageError() }
    }
    private func rows(_ sql: String, _ values: [String] = []) throws -> [[String]] {
        let stmt = try statement(sql, values); defer { sqlite3_finalize(stmt) }
        var output: [[String]] = []
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW {
            output.append((0..<sqlite3_column_count(stmt)).map { column in sqlite3_column_text(stmt,column).map { String(cString: $0) } ?? "" })
            result = sqlite3_step(stmt)
        }
        guard result == SQLITE_DONE else { throw storageError() }
        return output
    }
    private func storageError() -> BrainError { .storage(db.map { String(cString: sqlite3_errmsg($0)) } ?? "Database unavailable") }
}

public enum BrainError: LocalizedError {
    case storage(String), input(String), model(String)
    public var errorDescription: String? { switch self { case .storage(let s), .input(let s), .model(let s): return s } }
}
