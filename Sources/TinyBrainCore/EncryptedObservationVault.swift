import CryptoKit
import Foundation
import Security
import SQLite3

public typealias EncryptedObservationVaultKeyProvider = () throws -> SymmetricKey

public enum EncryptedObservationVaultIngestResult: Equatable, Sendable {
    case inserted
    case deduplicated(existingID: String)
}

public struct EncryptedObservationVaultStats: Equatable, Sendable {
    public let count: Int
    public let bytes: Int
    public let lastObservationDate: Date?
}

public enum EncryptedObservationVaultError: LocalizedError {
    case keyUnavailable
    case invalidKey
    case invalidConfiguration
    case invalidObservation
    case expiredObservation
    case recordTooLarge
    case olderObservationCannotReplaceNewer
    case duplicateIdentifier
    case authenticationFailed
    case storage(String)

    public var errorDescription: String? {
        switch self {
        case .keyUnavailable: return "The observation vault key is unavailable."
        case .invalidKey: return "The observation vault key must be 256 bits."
        case .invalidConfiguration: return "The observation vault limits are invalid."
        case .invalidObservation: return "The observation is invalid or has an oversized identifier."
        case .expiredObservation: return "The observation is already outside the vault retention period."
        case .recordTooLarge: return "The encrypted observation exceeds the vault byte limit."
        case .olderObservationCannotReplaceNewer: return "The observation is older than retained data and cannot replace it."
        case .duplicateIdentifier: return "An observation with this identifier is already stored."
        case .authenticationFailed: return "An encrypted observation failed authentication."
        case .storage(let message): return "Observation vault storage error: \(message)"
        }
    }
}

public final class EncryptedObservationVault: @unchecked Sendable {
    private static let maximumBytes = 100 * 1_024 * 1_024
    // The raw vault still defaults to 24 hours. A separate knowledge vault may retain
    // vetted observations longer without writing their text to plaintext BrainStore.
    private static let maximumTTL: TimeInterval = 10 * 365 * 24 * 60 * 60
    private static let recentLimit = 100
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let url: URL
    private let encryptionKey: SymmetricKey
    private let indexKey: SymmetricKey
    private let limitBytes: Int
    private let ttl: TimeInterval

    public init(
        url: URL,
        keyProvider: EncryptedObservationVaultKeyProvider? = nil,
        limitBytes: Int = 100 * 1_024 * 1_024,
        ttl: TimeInterval = 24 * 60 * 60
    ) throws {
        guard limitBytes > 0, ttl.isFinite, ttl > 0 else {
            throw EncryptedObservationVaultError.invalidConfiguration
        }

        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        try ObservationStore.validateStoreURL(resolvedURL)
        try Self.validateSeparateDatabase(at: resolvedURL)

        let masterKey: SymmetricKey
        do {
            if let keyProvider {
                masterKey = try keyProvider()
            } else {
                masterKey = try Self.loadOrCreateKeychainKey()
            }
        } catch {
            throw EncryptedObservationVaultError.keyUnavailable
        }
        guard masterKey.withUnsafeBytes({ $0.count }) == 32 else {
            throw EncryptedObservationVaultError.invalidKey
        }

        self.url = resolvedURL
        self.limitBytes = min(limitBytes, Self.maximumBytes)
        self.ttl = min(ttl, Self.maximumTTL)
        let salt = Data("tinyBrain.encryptedObservationVault.v1".utf8)
        encryptionKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: salt,
            info: Data("AES-256-GCM".utf8),
            outputByteCount: 32
        )
        indexKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: salt,
            info: Data("HMAC-SHA256-index".utf8),
            outputByteCount: 32
        )

        do {
            try FileManager.default.createDirectory(
                at: resolvedURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw EncryptedObservationVaultError.storage("Unable to prepare the vault directory.")
        }
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: resolvedURL.path) {
            _ = fileManager.createFile(atPath: resolvedURL.path, contents: nil,
                                       attributes: [.posixPermissions: 0o600])
        }
        guard fileManager.fileExists(atPath: resolvedURL.path) else {
            throw EncryptedObservationVaultError.storage("Unable to create the vault database file.")
        }

        var openedDatabase: OpaquePointer?
        let openResult = sqlite3_open_v2(
            resolvedURL.path,
            &openedDatabase,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard openResult == SQLITE_OK, let openedDatabase else {
            let message = openedDatabase.map { String(cString: sqlite3_errmsg($0)) } ?? "unable to open database"
            if let openedDatabase { sqlite3_close_v2(openedDatabase) }
            throw EncryptedObservationVaultError.storage(message)
        }
        db = openedDatabase

        do {
            sqlite3_busy_timeout(openedDatabase, 5_000)
            try protectFiles()
            let legacyTables = try scalarInt(
                "SELECT count(*) FROM sqlite_master WHERE name IN ('screen_observations', 'screen_observations_fts')"
            )
            guard legacyTables == 0 else {
                throw EncryptedObservationVaultError.storage("The encrypted vault requires its own database file.")
            }
            try protectFiles()
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=FULL")
            try execute("PRAGMA secure_delete=ON")
            try execute("""
            CREATE TABLE IF NOT EXISTS encrypted_observations (
                record_id BLOB PRIMARY KEY NOT NULL,
                dedup_key BLOB NOT NULL UNIQUE,
                observed_at REAL NOT NULL,
                ciphertext BLOB NOT NULL,
                byte_count INTEGER NOT NULL CHECK(byte_count > 0)
            ) WITHOUT ROWID
            """)
            try execute("CREATE INDEX IF NOT EXISTS idx_encrypted_observations_date ON encrypted_observations(observed_at)")
            if let existing = try readRows(
                "SELECT record_id, observed_at, ciphertext, byte_count FROM encrypted_observations ORDER BY observed_at DESC LIMIT 1"
            ).first {
                _ = try decrypt(existing)
            }
            try protectFiles()
        } catch {
            sqlite3_close_v2(openedDatabase)
            db = nil
            throw error
        }
    }

    deinit {
        close()
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        _ = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        sqlite3_close_v2(db)
        self.db = nil
    }

    @discardableResult
    public func ingest(_ observation: ScreenObservation) throws -> EncryptedObservationVaultIngestResult {
        lock.lock(); defer { lock.unlock() }
        let timestamp = observation.observedAt.timeIntervalSince1970
        guard timestamp.isFinite,
              !observation.id.isEmpty, observation.id.utf8.count <= 256,
              observation.bundleID.utf8.count <= 512,
              observation.appName.utf8.count <= 512,
              observation.windowTitle.utf8.count <= 64 * 1_024 else {
            throw EncryptedObservationVaultError.invalidObservation
        }

        let now = Date().timeIntervalSince1970
        guard timestamp > now - ttl else { throw EncryptedObservationVaultError.expiredObservation }
        let recordID = keyedDigest(Data(observation.id.utf8), purpose: "record-id")
        let dedupKey = dedupKey(for: observation)

        return try transaction {
            try pruneExpired(now: now)
            if let existing = try readRows(
                "SELECT record_id, observed_at, ciphertext, byte_count FROM encrypted_observations WHERE dedup_key=? LIMIT 1",
                [.blob(dedupKey)]
            ).first {
                return .deduplicated(existingID: try decrypt(existing).id)
            }
            if try rowExists(recordID) { throw EncryptedObservationVaultError.duplicateIdentifier }

            let plaintext = try encoder.encode(observation)
            let sealedBox = try AES.GCM.seal(
                plaintext,
                using: encryptionKey,
                authenticating: associatedData(recordID: recordID, timestamp: timestamp)
            )
            guard let ciphertext = sealedBox.combined else {
                throw EncryptedObservationVaultError.storage("Unable to encode the encrypted observation.")
            }
            guard ciphertext.count <= limitBytes else { throw EncryptedObservationVaultError.recordTooLarge }

            var retainedBytes = try storedBytes()
            if retainedBytes + ciphertext.count > limitBytes,
               let oldest = try readRows(
                "SELECT record_id, observed_at, ciphertext, byte_count FROM encrypted_observations ORDER BY observed_at ASC, record_id ASC LIMIT 1"
               ).first,
               timestamp <= oldest.timestamp {
                throw EncryptedObservationVaultError.olderObservationCannotReplaceNewer
            }
            while retainedBytes + ciphertext.count > limitBytes {
                guard let oldest = try readRows(
                    "SELECT record_id, observed_at, ciphertext, byte_count FROM encrypted_observations ORDER BY observed_at ASC, record_id ASC LIMIT 1"
                ).first else { break }
                try execute("DELETE FROM encrypted_observations WHERE record_id=?", [.blob(oldest.recordID)])
                retainedBytes -= oldest.byteCount
            }

            try execute(
                "INSERT INTO encrypted_observations(record_id, dedup_key, observed_at, ciphertext, byte_count) VALUES(?, ?, ?, ?, ?)",
                [.blob(recordID), .blob(dedupKey), .double(timestamp), .blob(ciphertext), .integer(Int64(ciphertext.count))]
            )
            return .inserted
        }
    }

    public func recent(limit: Int = 20) throws -> [ScreenObservation] {
        lock.lock(); defer { lock.unlock() }
        let boundedLimit = min(max(0, limit), Self.recentLimit)
        guard boundedLimit > 0 else { return [] }
        let now = Date().timeIntervalSince1970
        let rows = try transaction {
            try pruneExpired(now: now)
            return try readRows(
                "SELECT record_id, observed_at, ciphertext, byte_count FROM encrypted_observations ORDER BY observed_at DESC LIMIT ?",
                [.integer(Int64(boundedLimit))]
            )
        }
        return try rows.map(decrypt)
    }

    /// Decrypts locally; the SQLite file contains only authenticated ciphertext and keyed indexes.
    public func all() throws -> [ScreenObservation] {
        lock.lock(); defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        let rows = try transaction {
            try pruneExpired(now: now)
            return try readRows(
                "SELECT record_id, observed_at, ciphertext, byte_count FROM encrypted_observations ORDER BY observed_at DESC"
            )
        }
        return try rows.map(decrypt)
    }

    public func search(_ query: String, limit: Int = 3) throws -> [ScreenObservation] {
        let terms = Array(Set(BrainStore.tokens(query.lowercased()))).prefix(12)
        guard !terms.isEmpty, limit > 0 else { return [] }
        return try all().filter { observation in
            let text = observation.text.lowercased()
            return terms.contains { text.contains($0) }
        }.prefix(limit).map { $0 }
    }

    @discardableResult
    public func forget(id: String) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !id.isEmpty, id.utf8.count <= 256 else { throw EncryptedObservationVaultError.invalidObservation }
        let recordID = keyedDigest(Data(id.utf8), purpose: "record-id")
        let removed = try transaction {
            try execute("DELETE FROM encrypted_observations WHERE record_id=?", [.blob(recordID)])
            return sqlite3_changes(try database()) > 0
        }
        if removed { checkpoint() }
        return removed
    }

    public func forgetAll() throws {
        lock.lock(); defer { lock.unlock() }
        try transaction { try execute("DELETE FROM encrypted_observations") }
        checkpoint()
    }

    public func stats() throws -> EncryptedObservationVaultStats {
        lock.lock(); defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        return try transaction {
            try pruneExpired(now: now)
            let statement = try prepare("SELECT count(*), COALESCE(sum(byte_count), 0), max(observed_at) FROM encrypted_observations")
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { throw storageError() }
            let count = Int(sqlite3_column_int64(statement, 0))
            let bytes = Int(sqlite3_column_int64(statement, 1))
            let lastDate = sqlite3_column_type(statement, 2) == SQLITE_NULL
                ? nil
                : Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))
            return EncryptedObservationVaultStats(count: count, bytes: bytes, lastObservationDate: lastDate)
        }
    }

    private func decrypt(_ row: EncryptedRow) throws -> ScreenObservation {
        do {
            let box = try AES.GCM.SealedBox(combined: row.ciphertext)
            let plaintext = try AES.GCM.open(
                box,
                using: encryptionKey,
                authenticating: associatedData(recordID: row.recordID, timestamp: row.timestamp)
            )
            return try decoder.decode(ScreenObservation.self, from: plaintext)
        } catch {
            throw EncryptedObservationVaultError.authenticationFailed
        }
    }

    private func dedupKey(for observation: ScreenObservation) -> Data {
        var descriptor = Data("window-content-v1".utf8)
        Self.append(Data(observation.bundleID.utf8), to: &descriptor)
        var windowID = observation.windowID.bigEndian
        withUnsafeBytes(of: &windowID) { descriptor.append(contentsOf: $0) }
        descriptor.append(contentsOf: SHA256.hash(data: Data(observation.windowTitle.utf8)))
        descriptor.append(contentsOf: SHA256.hash(data: Data(observation.text.utf8)))
        return keyedDigest(descriptor, purpose: "dedup")
    }

    private func keyedDigest(_ data: Data, purpose: String) -> Data {
        var message = Data("tinyBrain-observation-v1\u{0}\(purpose)\u{0}".utf8)
        message.append(data)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: indexKey))
    }

    private func associatedData(recordID: Data, timestamp: Double) -> Data {
        var data = Data("encrypted-observation-v1".utf8)
        data.append(recordID)
        var timestampBits = timestamp.bitPattern.bigEndian
        withUnsafeBytes(of: &timestampBits) { data.append(contentsOf: $0) }
        return data
    }

    private static func append(_ value: Data, to data: inout Data) {
        var count = UInt64(value.count).bigEndian
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        data.append(value)
    }

    private func pruneExpired(now: Double) throws {
        try execute("DELETE FROM encrypted_observations WHERE observed_at <= ?", [.double(now - ttl)])
    }

    private func storedBytes() throws -> Int {
        Int(try scalarInt("SELECT COALESCE(sum(byte_count), 0) FROM encrypted_observations"))
    }

    private func scalarInt(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int64 {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw storageError() }
        return sqlite3_column_int64(statement, 0)
    }

    private func rowExists(_ recordID: Data) throws -> Bool {
        let statement = try prepare("SELECT 1 FROM encrypted_observations WHERE record_id=? LIMIT 1", [.blob(recordID)])
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW || result == SQLITE_DONE else { throw storageError() }
        return result == SQLITE_ROW
    }

    private func readRows(_ sql: String, _ values: [SQLiteValue] = []) throws -> [EncryptedRow] {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var rows: [EncryptedRow] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            guard let recordIDBytes = sqlite3_column_blob(statement, 0),
                  let ciphertextBytes = sqlite3_column_blob(statement, 2) else {
                throw EncryptedObservationVaultError.storage("The vault contains an invalid record.")
            }
            let recordID = Data(bytes: recordIDBytes, count: Int(sqlite3_column_bytes(statement, 0)))
            let ciphertext = Data(bytes: ciphertextBytes, count: Int(sqlite3_column_bytes(statement, 2)))
            let timestamp = sqlite3_column_double(statement, 1)
            let byteCount = Int(sqlite3_column_int64(statement, 3))
            guard timestamp.isFinite, byteCount > 0 else {
                throw EncryptedObservationVaultError.storage("The vault contains invalid metadata.")
            }
            rows.append(EncryptedRow(recordID: recordID, timestamp: timestamp,
                                     ciphertext: ciphertext, byteCount: byteCount))
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else { throw storageError() }
        return rows
    }

    private func transaction<T>(_ block: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try block()
            try execute("COMMIT")
            try protectFiles()
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String, _ values: [SQLiteValue] = []) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let db = try database()
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw storageError()
        }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .text(let text):
                result = text.withCString { sqlite3_bind_text(statement, index, $0, -1, Self.sqliteTransient) }
            case .blob(let data):
                result = data.withUnsafeBytes {
                    sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.sqliteTransient)
                }
            case .double(let number):
                result = sqlite3_bind_double(statement, index, number)
            case .integer(let number):
                result = sqlite3_bind_int64(statement, index, number)
            }
            guard result == SQLITE_OK else {
                sqlite3_finalize(statement)
                throw storageError()
            }
        }
        return statement
    }

    private func execute(_ sql: String, _ values: [SQLiteValue] = []) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW { result = sqlite3_step(statement) }
        guard result == SQLITE_DONE else { throw storageError() }
    }

    private func database() throws -> OpaquePointer {
        guard let db else { throw EncryptedObservationVaultError.storage("The database is closed.") }
        return db
    }

    private func protectFiles() throws {
        let manager = FileManager.default
        for path in [url.path, url.path + "-wal", url.path + "-shm"] where manager.fileExists(atPath: path) {
            do {
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            } catch {
                throw EncryptedObservationVaultError.storage("Unable to secure vault file permissions.")
            }
        }
    }

    private func checkpoint() {
        guard let db else { return }
        _ = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
    }

    private func storageError() -> EncryptedObservationVaultError {
        .storage(db.map { String(cString: sqlite3_errmsg($0)) } ?? "Database unavailable.")
    }

    private static func loadOrCreateKeychainKey() throws -> SymmetricKey {
        let service = "\(Bundle.main.bundleIdentifier ?? "tinyBrain").encrypted-observation-vault"
        let account = "installation-v1"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword as String,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne as String
        ]

        var result: CFTypeRef?
        let readStatus = SecItemCopyMatching(query as CFDictionary, &result)
        if readStatus == errSecSuccess, let data = result as? Data {
            guard data.count == 32 else { throw EncryptedObservationVaultError.invalidKey }
            return SymmetricKey(data: data)
        }
        guard readStatus == errSecItemNotFound else { throw EncryptedObservationVaultError.keyUnavailable }

        var data = Data(count: 32)
        let randomStatus = data.withUnsafeMutableBytes { bytes -> OSStatus in
            guard let address = bytes.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, bytes.count, address)
        }
        guard randomStatus == errSecSuccess else { throw EncryptedObservationVaultError.keyUnavailable }

        var addQuery = query
        addQuery.removeValue(forKey: kSecReturnData as String)
        addQuery.removeValue(forKey: kSecMatchLimit as String)
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess { return SymmetricKey(data: data) }
        if addStatus != errSecDuplicateItem { throw EncryptedObservationVaultError.keyUnavailable }

        result = nil
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let existingData = result as? Data,
              existingData.count == 32 else {
            throw EncryptedObservationVaultError.keyUnavailable
        }
        return SymmetricKey(data: existingData)
    }

    private static func validateSeparateDatabase(at url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if (attributes[.size] as? NSNumber)?.int64Value == 0 { return }
        var database: OpaquePointer?
        let openResult = sqlite3_open_v2(
            url.path,
            &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard openResult == SQLITE_OK, let database else {
            if let database { sqlite3_close_v2(database) }
            throw EncryptedObservationVaultError.storage("Unable to validate the vault database.")
        }
        defer { sqlite3_close_v2(database) }

        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(
            database,
            "SELECT count(*) FROM sqlite_master WHERE name IN ('screen_observations', 'screen_observations_fts')",
            -1,
            &statement,
            nil
        )
        guard prepareResult == SQLITE_OK, let statement else {
            throw EncryptedObservationVaultError.storage("Unable to validate the vault database.")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw EncryptedObservationVaultError.storage("Unable to validate the vault database.")
        }
        guard sqlite3_column_int64(statement, 0) == 0 else {
            throw EncryptedObservationVaultError.storage("The encrypted vault requires its own database file.")
        }
    }
}

private struct EncryptedRow {
    let recordID: Data
    let timestamp: Double
    let ciphertext: Data
    let byteCount: Int
}

private enum SQLiteValue {
    case text(String)
    case blob(Data)
    case double(Double)
    case integer(Int64)
}
