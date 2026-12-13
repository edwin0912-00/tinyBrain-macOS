import CryptoKit
import Foundation
import SQLite3

public struct ObservationStoreConfiguration: Sendable {
    public var maxObservations: Int
    public var ttl: TimeInterval
    public var dedupWindowSeconds: TimeInterval
    public var allowedBundleIDs: Set<String>?
    public var requireExplicitOptIn: Bool

    public init(
        maxObservations: Int = 1000,
        ttl: TimeInterval = 7 * 86400,
        dedupWindowSeconds: TimeInterval = 60,
        allowedBundleIDs: Set<String>? = nil,
        requireExplicitOptIn: Bool = true
    ) {
        self.maxObservations = maxObservations
        self.ttl = ttl
        self.dedupWindowSeconds = dedupWindowSeconds
        self.allowedBundleIDs = allowedBundleIDs
        self.requireExplicitOptIn = requireExplicitOptIn
    }

    public static let `default` = ObservationStoreConfiguration()
}

public enum ObservationIngestionResult: Equatable, Sendable {
    case inserted(ScreenObservation)
    case deduplicated(existingID: String)
    case rejected(ObservationDenialReason)

    public var isSuccess: Bool {
        switch self {
        case .inserted, .deduplicated: return true
        case .rejected: return false
        }
    }
}

public enum ObservationDenialReason: Equatable, Sendable {
    case notOptedIn
    case secretDetected(String)
    case sensitiveApp(String)
    case appNotAllowed(String)
    case secureField
    case privateBrowserWindow
    case browserPrivacyUnknown
    case browserURLInvalid
    case staleRevision(incoming: UInt64, current: UInt64)
    case expired
    case forgotten
    case emptyContent
    case policyDenied(String)
}

public struct RetentionStats: Equatable, Sendable {
    public var expiredCount: Int = 0
    public var excessCount: Int = 0
    public var totalRemoved: Int { expiredCount + excessCount }

    public init(expiredCount: Int = 0, excessCount: Int = 0) {
        self.expiredCount = expiredCount
        self.excessCount = excessCount
    }
}

public struct ObservationStoreStats: Equatable, Sendable {
    public var totalObservations: Int
    public var forgottenObservations: Int
    public var derivationsCount: Int
    public var oldestObservationDate: Date?
    public var newestObservationDate: Date?

    public init(
        totalObservations: Int = 0,
        forgottenObservations: Int = 0,
        derivationsCount: Int = 0,
        oldestObservationDate: Date? = nil,
        newestObservationDate: Date? = nil
    ) {
        self.totalObservations = totalObservations
        self.forgottenObservations = forgottenObservations
        self.derivationsCount = derivationsCount
        self.oldestObservationDate = oldestObservationDate
        self.newestObservationDate = newestObservationDate
    }
}

public enum ObservationStoreError: LocalizedError, Equatable {
    case storage(String)
    case notOptedIn
    case secretDetected(String)
    case sensitiveApp(String)
    case appNotAllowed(String)
    case secureField
    case staleRevision(incoming: UInt64, current: UInt64)
    case invalidStorePath(String)
    case forgotten
    case emptyContent
    case observationNotFound(String)
    case custom(String)

    public var errorDescription: String? {
        switch self {
        case .storage(let msg): return "ObservationStore storage error: \(msg)"
        case .notOptedIn: return "Explicit opt-in required for screen observation ingestion."
        case .secretDetected(let marker): return "Observation rejected: secret marker detected (\(marker))."
        case .sensitiveApp(let bundleID): return "Observation rejected: sensitive application (\(bundleID))."
        case .appNotAllowed(let bundleID): return "Observation rejected: application not allowed (\(bundleID))."
        case .secureField: return "Observation rejected: secure/credential field detected."
        case .staleRevision(let inc, let cur): return "Observation rejected: stale revision \(inc) < \(cur)."
        case .invalidStorePath(let path): return "Invalid store path: \(path)."
        case .forgotten: return "Observation rejected: content was previously forgotten."
        case .emptyContent: return "Observation rejected: empty content."
        case .observationNotFound(let id): return "Observation not found: \(id)."
        case .custom(let msg): return msg
        }
    }
}

public final class ObservationStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    public let url: URL
    public let config: ObservationStoreConfiguration
    public weak var brainStore: BrainStore?

    private static let hardDeniedBundleFragments = [
        "1password", "agilebits", "bitwarden", "lastpass", "dashlane", "keychainaccess",
        "com.apple.passwords", "com.apple.terminal", "iterm", "warp", "wezterm", "alacritty"
    ]

    public init(
        url: URL,
        brainStore: BrainStore? = nil,
        config: ObservationStoreConfiguration = .default
    ) throws {
        try Self.validateStoreURL(url)
        self.url = url
        self.brainStore = brainStore
        self.config = config

        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(
                atPath: url.path, contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else { throw ObservationStoreError.storage("Unable to create a private observation database.") }
        }
        try protectLegacyFiles()

        guard sqlite3_open_v2(
            url.path,
            &db,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            throw ObservationStoreError.storage("Unable to open observation database at \(url.path)")
        }

        sqlite3_busy_timeout(db, 5000)
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA synchronous=NORMAL")
        try exec("PRAGMA secure_delete=ON")

        try exec("""
        CREATE TABLE IF NOT EXISTS screen_observations (
            id TEXT PRIMARY KEY,
            bundle_id TEXT NOT NULL,
            app_name TEXT NOT NULL,
            window_id INTEGER NOT NULL,
            window_title TEXT NOT NULL,
            text TEXT NOT NULL,
            method TEXT NOT NULL,
            content_hash TEXT NOT NULL,
            generation INTEGER NOT NULL,
            is_truncated INTEGER NOT NULL,
            observed_at REAL NOT NULL,
            expires_at REAL NOT NULL,
            payload TEXT NOT NULL
        )
        """)

        try exec("CREATE INDEX IF NOT EXISTS idx_screen_obs_source ON screen_observations(bundle_id, window_id)")
        try exec("CREATE INDEX IF NOT EXISTS idx_screen_obs_hash ON screen_observations(content_hash)")
        try exec("CREATE INDEX IF NOT EXISTS idx_screen_obs_date ON screen_observations(observed_at)")
        try exec("CREATE INDEX IF NOT EXISTS idx_screen_obs_expires ON screen_observations(expires_at)")

        try exec("""
        CREATE VIRTUAL TABLE IF NOT EXISTS screen_observations_fts USING fts5(
            id UNINDEXED,
            window_title,
            text,
            tokenize='unicode61 remove_diacritics 2'
        )
        """)

        try exec("""
        CREATE TABLE IF NOT EXISTS forgotten_observations (
            id TEXT PRIMARY KEY,
            content_hash TEXT NOT NULL,
            forgotten_at REAL NOT NULL
        )
        """)
        try exec("CREATE INDEX IF NOT EXISTS idx_forgotten_obs_hash ON forgotten_observations(content_hash)")

        try exec("""
        CREATE TABLE IF NOT EXISTS observation_derivations (
            observation_id TEXT NOT NULL,
            derived_record_id TEXT NOT NULL,
            created_at REAL NOT NULL,
            PRIMARY KEY(observation_id, derived_record_id)
        )
        """)
        try exec("CREATE INDEX IF NOT EXISTS idx_obs_deriv_record ON observation_derivations(derived_record_id)")

        try exec("""
        CREATE TABLE IF NOT EXISTS source_revisions (
            source_key TEXT PRIMARY KEY,
            latest_revision INTEGER NOT NULL,
            updated_at REAL NOT NULL
        )
        """)
        try protectLegacyFiles()
    }

    public convenience init(
        brainStore: BrainStore,
        companion: Bool = false,
        config: ObservationStoreConfiguration = .default
    ) throws {
        let targetURL: URL
        if companion {
            targetURL = brainStore.url.deletingLastPathComponent().appendingPathComponent("observations.sqlite")
        } else {
            targetURL = brainStore.url
        }
        try self.init(url: targetURL, brainStore: brainStore, config: config)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
    }

    public static func validateStoreURL(_ url: URL) throws {
        let standardized = url.standardizedFileURL.resolvingSymlinksInPath()
        let path = standardized.path.lowercased()

        let forbiddenPrefixes = [
            "/system",
            "/usr",
            "/bin",
            "/sbin",
            "/etc",
            "/var/db",
            "/var/root",
            "/library/keychains",
            "/library/preferences"
        ]
        for prefix in forbiddenPrefixes {
            if path == prefix || path.hasPrefix(prefix + "/") {
                throw ObservationStoreError.invalidStorePath("Store path cannot be in system directory: \(path)")
            }
        }

        let forbiddenSubstrings = [
            "/library/messages",
            "/library/safari",
            "/library/mail",
            "/library/calendars",
            "/library/reminders",
            "/library/contacts",
            "/library/cookies",
            "/keychains",
            "chat.db",
            "history.db"
        ]
        for pattern in forbiddenSubstrings {
            if path.contains(pattern) {
                throw ObservationStoreError.invalidStorePath("Store path cannot target user database at: \(path)")
            }
        }
    }

    public static func sourceKey(bundleID: String, windowID: UInt32) -> String {
        "\(bundleID.lowercased()):\(windowID)"
    }

    // MARK: - Ingestion

    @discardableResult
    public func ingestApproved(
        _ observation: ScreenObservation,
        metadata: ScreenContextMetadata? = nil,
        envelope: ContextEnvelope? = nil
    ) throws -> ObservationIngestionResult {
        try ingest(observation, isApproved: true, metadata: metadata, envelope: envelope)
    }

    @discardableResult
    public func ingestStrict(
        _ observation: ScreenObservation,
        isApproved: Bool,
        metadata: ScreenContextMetadata? = nil,
        envelope: ContextEnvelope? = nil
    ) throws -> ScreenObservation {
        let result = try ingest(observation, isApproved: isApproved, metadata: metadata, envelope: envelope)
        switch result {
        case .inserted(let obs):
            return obs
        case .deduplicated:
            return observation
        case .rejected(let reason):
            switch reason {
            case .notOptedIn: throw ObservationStoreError.notOptedIn
            case .secretDetected(let msg): throw ObservationStoreError.secretDetected(msg)
            case .sensitiveApp(let b): throw ObservationStoreError.sensitiveApp(b)
            case .appNotAllowed(let b): throw ObservationStoreError.appNotAllowed(b)
            case .secureField: throw ObservationStoreError.secureField
            case .staleRevision(let inc, let cur): throw ObservationStoreError.staleRevision(incoming: inc, current: cur)
            case .forgotten: throw ObservationStoreError.forgotten
            case .emptyContent: throw ObservationStoreError.emptyContent
            default: throw ObservationStoreError.custom("Ingestion rejected: \(reason)")
            }
        }
    }

    @discardableResult
    public func ingest(
        _ observation: ScreenObservation,
        isApproved: Bool,
        metadata: ScreenContextMetadata? = nil,
        envelope: ContextEnvelope? = nil
    ) throws -> ObservationIngestionResult {
        lock.lock(); defer { lock.unlock() }

        // 1. Explicit Opt-In Gate
        if config.requireExplicitOptIn && !isApproved {
            return .rejected(.notOptedIn)
        }

        // 2. Empty Content Gate
        if observation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .rejected(.emptyContent)
        }

        // 3. Secret Marker Suppression
        if KnownSecretFilter.check(observation.text) != .allow {
            return .rejected(.secretDetected("Observation text contains known secret marker"))
        }
        if KnownSecretFilter.check(observation.windowTitle) != .allow {
            return .rejected(.secretDetected("Observation window title contains known secret marker"))
        }

        // 4. Sensitive Application Gate
        let bundleLower = observation.bundleID.lowercased()
        if Self.hardDeniedBundleFragments.contains(where: { bundleLower.contains($0) }) {
            return .rejected(.sensitiveApp(observation.bundleID))
        }

        // 5. Allowlist Gate (if configured)
        if let allowed = config.allowedBundleIDs, !allowed.isEmpty {
            if !allowed.contains(where: { $0.caseInsensitiveCompare(observation.bundleID) == .orderedSame }) {
                return .rejected(.appNotAllowed(observation.bundleID))
            }
        }

        // 6. Metadata Privacy Gate
        if let metadata {
            switch ScreenContextPolicy.eligibility(for: metadata) {
            case .allow:
                break
            case .deny(let reason):
                switch reason {
                case .unknownBundleID, .unknownWindowID:
                    return .rejected(.policyDenied("Invalid window or bundle metadata"))
                case .sensitiveApp:
                    return .rejected(.sensitiveApp(observation.bundleID))
                case .appNotAllowed:
                    return .rejected(.appNotAllowed(observation.bundleID))
                case .secureField:
                    return .rejected(.secureField)
                case .privateBrowserWindow:
                    return .rejected(.privateBrowserWindow)
                case .browserPrivacyUnknown:
                    return .rejected(.browserPrivacyUnknown)
                case .browserURLUnknown, .browserURLCredentials, .browserURLSecret:
                    return .rejected(.browserURLInvalid)
                }
            }
        }

        // 7. Context Envelope Gate
        if let envelope {
            guard envelope.privacyScope == .localOnly else {
                return .rejected(.policyDenied("Envelope privacy scope must be localOnly"))
            }
            guard envelope.windowID == observation.windowID else {
                return .rejected(.policyDenied("Envelope windowID mismatch: \(envelope.windowID) != \(observation.windowID)"))
            }
            let decision = envelope.validate(
                now: observation.observedAt,
                revision: observation.generation,
                sessionID: envelope.sessionID,
                windowID: observation.windowID,
                revokedSourceIDs: []
            )
            if case .deny(let reason) = decision {
                return .rejected(.policyDenied("Envelope validation failed: \(reason)"))
            }
        }

        // 8. Tombstone / Forgotten Gate
        if try isForgottenLocked(id: observation.id) || isForgottenLocked(contentHash: observation.contentHash) {
            return .rejected(.forgotten)
        }

        // 9. Stable Source & Revision Ownership Gate
        let srcKey = Self.sourceKey(bundleID: observation.bundleID, windowID: observation.windowID)
        let currentRev = try latestRevisionLocked(for: srcKey)
        if let currentRev, observation.generation < currentRev {
            return .rejected(.staleRevision(incoming: observation.generation, current: currentRev))
        }

        // 10. Bounded Deduplication Gate
        if let existingID = try isDuplicateLocked(
            bundleID: observation.bundleID,
            windowID: observation.windowID,
            contentHash: observation.contentHash,
            asOf: observation.observedAt
        ) {
            try exec(
                "UPDATE screen_observations SET observed_at=MAX(observed_at, ?), generation=MAX(generation, ?) WHERE id=?",
                [String(observation.observedAt.timeIntervalSince1970), String(observation.generation), existingID]
            )
            try updateSourceRevisionLocked(sourceKey: srcKey, revision: observation.generation, date: observation.observedAt)
            return .deduplicated(existingID: existingID)
        }

        // 11. Persistence (No screenshots or images persisted)
        return try transaction {
            let expiresAt = observation.observedAt.timeIntervalSince1970 + config.ttl
            let payload = String(decoding: try encoder.encode(observation), as: UTF8.self)

            try exec(
                """
                INSERT OR REPLACE INTO screen_observations (
                    id, bundle_id, app_name, window_id, window_title, text,
                    method, content_hash, generation, is_truncated, observed_at,
                    expires_at, payload
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    observation.id,
                    observation.bundleID,
                    observation.appName,
                    String(observation.windowID),
                    observation.windowTitle,
                    observation.text,
                    observation.method.rawValue,
                    observation.contentHash,
                    String(observation.generation),
                    observation.isTruncated ? "1" : "0",
                    String(observation.observedAt.timeIntervalSince1970),
                    String(expiresAt),
                    payload
                ]
            )

            try exec("DELETE FROM screen_observations_fts WHERE id=?", [observation.id])
            try exec(
                "INSERT INTO screen_observations_fts(id, window_title, text) VALUES(?, ?, ?)",
                [observation.id, observation.windowTitle, observation.text]
            )

            try updateSourceRevisionLocked(sourceKey: srcKey, revision: observation.generation, date: observation.observedAt)

            // 12. Enforce Retention
            _ = try enforceRetentionLocked(now: observation.observedAt)

            return .inserted(observation)
        }
    }

    // MARK: - Deduplication

    public func isDuplicate(
        bundleID: String,
        windowID: UInt32,
        contentHash: String,
        within window: TimeInterval? = nil,
        asOf date: Date = Date()
    ) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return try isDuplicateLocked(
            bundleID: bundleID,
            windowID: windowID,
            contentHash: contentHash,
            within: window,
            asOf: date
        )
    }

    private func isDuplicateLocked(
        bundleID: String,
        windowID: UInt32,
        contentHash: String,
        within window: TimeInterval? = nil,
        asOf date: Date = Date()
    ) throws -> String? {
        let windowSeconds = window ?? config.dedupWindowSeconds
        let cutoff = date.timeIntervalSince1970 - windowSeconds

        // First check sliding time window
        let query = "SELECT id FROM screen_observations WHERE bundle_id=? AND window_id=? AND content_hash=? AND observed_at>=? ORDER BY observed_at DESC LIMIT 1"
        let windowMatches = try rows(query, [bundleID, String(windowID), contentHash, String(cutoff)])
        if let existing = windowMatches.first?.first {
            return existing
        }

        // Second check if most recent observation in this window has identical content
        let latestQuery = "SELECT id, content_hash FROM screen_observations WHERE bundle_id=? AND window_id=? ORDER BY observed_at DESC LIMIT 1"
        if let latestRow = try rows(latestQuery, [bundleID, String(windowID)]).first,
           latestRow.count >= 2, latestRow[1] == contentHash {
            return latestRow[0]
        }

        return nil
    }

    // MARK: - Stable Revision Ownership

    public func latestRevision(for sourceKey: String) throws -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        return try latestRevisionLocked(for: sourceKey)
    }

    private func latestRevisionLocked(for sourceKey: String) throws -> UInt64? {
        let query = "SELECT latest_revision FROM source_revisions WHERE source_key=?"
        guard let raw = try rows(query, [sourceKey]).first?.first,
              let val = UInt64(raw) else {
            return nil
        }
        return val
    }

    private func updateSourceRevisionLocked(sourceKey: String, revision: UInt64, date: Date) throws {
        let now = date.timeIntervalSince1970
        try exec(
            """
            INSERT INTO source_revisions (source_key, latest_revision, updated_at)
            VALUES (?, ?, ?)
            ON CONFLICT(source_key) DO UPDATE SET
                latest_revision = MAX(latest_revision, excluded.latest_revision),
                updated_at = excluded.updated_at
            """,
            [sourceKey, String(revision), String(now)]
        )
    }

    // MARK: - Retention & Pruning

    @discardableResult
    public func enforceRetention(now: Date = Date()) throws -> RetentionStats {
        lock.lock(); defer { lock.unlock() }
        return try transaction {
            try enforceRetentionLocked(now: now)
        }
    }

    private func enforceRetentionLocked(now: Date) throws -> RetentionStats {
        var stats = RetentionStats()

        // 1. Prune expired records with cascading deletion to derived memories
        let expiredRows = try rows("SELECT id FROM screen_observations WHERE expires_at <= ?", [String(now.timeIntervalSince1970)])
        for row in expiredRows {
            let id = row[0]
            let derivations = try rows("SELECT derived_record_id FROM observation_derivations WHERE observation_id=?", [id])
            for d in derivations {
                try cascadeForgetRecordLocked(recordID: d[0])
            }
            try exec("DELETE FROM screen_observations_fts WHERE id=?", [id])
            try exec("DELETE FROM screen_observations WHERE id=?", [id])
            try exec("DELETE FROM observation_derivations WHERE observation_id=?", [id])
            stats.expiredCount += 1
        }

        // 2. Prune excess records beyond maxObservations with cascading deletion to derived memories
        let countStr = try scalar("SELECT count(*) FROM screen_observations") ?? "0"
        let currentCount = Int(countStr) ?? 0
        if currentCount > config.maxObservations {
            let excess = currentCount - config.maxObservations
            let excessRows = try rows("SELECT id FROM screen_observations ORDER BY observed_at ASC LIMIT ?", [String(excess)])
            for row in excessRows {
                let id = row[0]
                let derivations = try rows("SELECT derived_record_id FROM observation_derivations WHERE observation_id=?", [id])
                for d in derivations {
                    try cascadeForgetRecordLocked(recordID: d[0])
                }
                try exec("DELETE FROM screen_observations_fts WHERE id=?", [id])
                try exec("DELETE FROM screen_observations WHERE id=?", [id])
                try exec("DELETE FROM observation_derivations WHERE observation_id=?", [id])
                stats.excessCount += 1
            }
        }

        return stats
    }

    @discardableResult
    public func pruneExpired(before: Date = Date()) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        return try transaction {
            let expiredRows = try rows("SELECT id FROM screen_observations WHERE expires_at <= ?", [String(before.timeIntervalSince1970)])
            for row in expiredRows {
                let id = row[0]
                let derivations = try rows("SELECT derived_record_id FROM observation_derivations WHERE observation_id=?", [id])
                for d in derivations {
                    try cascadeForgetRecordLocked(recordID: d[0])
                }
                try exec("DELETE FROM screen_observations_fts WHERE id=?", [id])
                try exec("DELETE FROM screen_observations WHERE id=?", [id])
                try exec("DELETE FROM observation_derivations WHERE observation_id=?", [id])
            }
            return expiredRows.count
        }
    }

    @discardableResult
    public func pruneExcess(limit: Int? = nil) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let targetLimit = limit ?? config.maxObservations
        return try transaction {
            let countStr = try scalar("SELECT count(*) FROM screen_observations") ?? "0"
            let currentCount = Int(countStr) ?? 0
            guard currentCount > targetLimit else { return 0 }
            let excess = currentCount - targetLimit
            let excessRows = try rows("SELECT id FROM screen_observations ORDER BY observed_at ASC LIMIT ?", [String(excess)])
            for row in excessRows {
                let id = row[0]
                let derivations = try rows("SELECT derived_record_id FROM observation_derivations WHERE observation_id=?", [id])
                for d in derivations {
                    try cascadeForgetRecordLocked(recordID: d[0])
                }
                try exec("DELETE FROM screen_observations_fts WHERE id=?", [id])
                try exec("DELETE FROM screen_observations WHERE id=?", [id])
                try exec("DELETE FROM observation_derivations WHERE observation_id=?", [id])
            }
            return excessRows.count
        }
    }

    // MARK: - Cascading Forgetting

    public func forgetObservation(id: String) throws {
        lock.lock(); defer { lock.unlock() }
        try transaction {
            let obsRows = try rows("SELECT id, content_hash FROM screen_observations WHERE id=?", [id])
            let contentHash = obsRows.first?[1] ?? ""
            let now = Date().timeIntervalSince1970

            // 1. Mark as forgotten (tombstone)
            try exec(
                "INSERT OR REPLACE INTO forgotten_observations (id, content_hash, forgotten_at) VALUES (?, ?, ?)",
                [id, contentHash, String(now)]
            )

            // 2. Remove observation and FTS index
            try exec("DELETE FROM screen_observations_fts WHERE id=?", [id])
            try exec("DELETE FROM screen_observations WHERE id=?", [id])

            // 3. Cascade to derived memory records
            let derivationRows = try rows("SELECT derived_record_id FROM observation_derivations WHERE observation_id=?", [id])
            let derivedRecordIDs = derivationRows.map { $0[0] }
            for recordID in derivedRecordIDs {
                try cascadeForgetRecordLocked(recordID: recordID)
            }

            // 4. Cascade remove any workspaces matching the content hash
            if !contentHash.isEmpty {
                if let brainStore, !isCoLocatedWithBrainStore {
                    try brainStore.deleteWorkspaces(sourceHash: contentHash)
                }
                try execIfTableExists("DELETE FROM record_workspaces WHERE source_hash=?", [contentHash], tableName: "record_workspaces")
            }

            // 5. Delete derivation records for this observation
            try exec("DELETE FROM observation_derivations WHERE observation_id=?", [id])
        }
    }

    public func forgetObservations(ids: [String]) throws {
        lock.lock(); defer { lock.unlock() }
        for id in ids {
            try forgetObservation(id: id)
        }
    }

    /// Removes retained legacy rows only after an explicit user action.
    @discardableResult
    public func forgetAllObservations() throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let ids = try rows("SELECT id FROM screen_observations").compactMap(\.first)
        try forgetObservations(ids: ids)
        if let db { _ = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) }
        try protectLegacyFiles()
        return ids.count
    }

    public func forgetBySource(bundleID: String, windowID: UInt32? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        let sql: String
        let args: [String]
        if let windowID {
            sql = "SELECT id FROM screen_observations WHERE bundle_id=? AND window_id=?"
            args = [bundleID, String(windowID)]
        } else {
            sql = "SELECT id FROM screen_observations WHERE bundle_id=?"
            args = [bundleID]
        }
        let matchingRows = try rows(sql, args)
        for row in matchingRows {
            try forgetObservation(id: row[0])
        }
    }

    public func forgetRecord(id: String) throws {
        lock.lock(); defer { lock.unlock() }
        try transaction {
            // 1. Collect derivation links before any deletion occurs
            let linkedRows = try rows("SELECT observation_id FROM observation_derivations WHERE derived_record_id=?", [id])
            let observationIDs = linkedRows.map { $0[0] }

            // 2. Cascade forget the record in memories, index, and workspaces with error propagation
            try cascadeForgetRecordLocked(recordID: id)

            // 3. Tombstone and expunge all linked observations
            for obsID in observationIDs {
                let obsRows = try rows("SELECT id, content_hash FROM screen_observations WHERE id=?", [obsID])
                let contentHash = obsRows.first?[1] ?? ""
                let now = Date().timeIntervalSince1970
                try exec("INSERT OR REPLACE INTO forgotten_observations VALUES (?, ?, ?)", [obsID, contentHash, String(now)])
                try exec("DELETE FROM screen_observations_fts WHERE id=?", [obsID])
                try exec("DELETE FROM screen_observations WHERE id=?", [obsID])
            }

            // 4. Delete derivation links
            try exec("DELETE FROM observation_derivations WHERE derived_record_id=?", [id])
        }
    }

    private var isCoLocatedWithBrainStore: Bool {
        guard let brainStore else { return false }
        return self.url.standardizedFileURL.path == brainStore.url.standardizedFileURL.path
    }

    private func cascadeForgetRecordLocked(recordID: String) throws {
        if let brainStore, !isCoLocatedWithBrainStore {
            try brainStore.forgetRecord(id: recordID)
        }

        try execIfTableExists("INSERT OR IGNORE INTO forgotten (id) VALUES (?)", [recordID], tableName: "forgotten")
        try execIfTableExists("DELETE FROM memories_fts WHERE id=?", [recordID], tableName: "memories_fts")
        try execIfTableExists("DELETE FROM memories WHERE id=?", [recordID], tableName: "memories")
        try execIfTableExists("DELETE FROM record_workspaces WHERE record_id=?", [recordID], tableName: "record_workspaces")
    }

    public func isForgotten(observationID: String) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        return try isForgottenLocked(id: observationID)
    }

    public func isForgotten(contentHash: String) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        return try isForgottenLocked(contentHash: contentHash)
    }

    private func isForgottenLocked(id: String) throws -> Bool {
        let count = try scalar("SELECT count(*) FROM forgotten_observations WHERE id=?", [id]) ?? "0"
        return (Int(count) ?? 0) > 0
    }

    private func isForgottenLocked(contentHash: String) throws -> Bool {
        guard !contentHash.isEmpty else { return false }
        let count = try scalar("SELECT count(*) FROM forgotten_observations WHERE content_hash=?", [contentHash]) ?? "0"
        return (Int(count) ?? 0) > 0
    }

    // MARK: - Derivations

    public func recordDerivation(observationID: String, derivedRecordID: String) throws {
        lock.lock(); defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        try exec(
            "INSERT OR REPLACE INTO observation_derivations (observation_id, derived_record_id, created_at) VALUES (?, ?, ?)",
            [observationID, derivedRecordID, String(now)]
        )
    }

    public func derivedRecordIDs(for observationID: String) throws -> [String] {
        lock.lock(); defer { lock.unlock() }
        let matchingRows = try rows("SELECT derived_record_id FROM observation_derivations WHERE observation_id=?", [observationID])
        return matchingRows.map { $0[0] }
    }

    public func observationIDs(for derivedRecordID: String) throws -> [String] {
        lock.lock(); defer { lock.unlock() }
        let matchingRows = try rows("SELECT observation_id FROM observation_derivations WHERE derived_record_id=?", [derivedRecordID])
        return matchingRows.map { $0[0] }
    }

    // MARK: - Queries & Search

    public func observation(id: String) throws -> ScreenObservation? {
        lock.lock(); defer { lock.unlock() }
        let matchingRows = try rows("SELECT payload FROM screen_observations WHERE id=?", [id])
        guard let raw = matchingRows.first?.first else { return nil }
        return try decoder.decode(ScreenObservation.self, from: Data(raw.utf8))
    }

    public func observations(bundleID: String? = nil, limit: Int = 100) throws -> [ScreenObservation] {
        lock.lock(); defer { lock.unlock() }
        let sql: String
        let args: [String]
        if let bundleID {
            sql = "SELECT payload FROM screen_observations WHERE bundle_id=? ORDER BY observed_at DESC LIMIT ?"
            args = [bundleID, String(limit)]
        } else {
            sql = "SELECT payload FROM screen_observations ORDER BY observed_at DESC LIMIT ?"
            args = [String(limit)]
        }
        let matchingRows = try rows(sql, args)
        return matchingRows.compactMap { row in
            try? decoder.decode(ScreenObservation.self, from: Data(row[0].utf8))
        }
    }

    public func search(query: String, limit: Int = 50) throws -> [ScreenObservation] {
        lock.lock(); defer { lock.unlock() }
        let terms = Self.tokens(query)
        guard !terms.isEmpty else {
            return try observations(limit: limit)
        }
        let match = terms.prefix(12).map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"*" }.joined(separator: " OR ")
        let sql = """
        SELECT o.payload FROM screen_observations_fts f
        JOIN screen_observations o ON o.id = f.id
        WHERE screen_observations_fts MATCH ?
        ORDER BY bm25(screen_observations_fts, 0.0, 3.0, 1.0), o.observed_at DESC
        LIMIT ?
        """
        let matchingRows = try rows(sql, [match, String(limit)])
        return matchingRows.compactMap { row in
            try? decoder.decode(ScreenObservation.self, from: Data(row[0].utf8))
        }
    }

    public static func tokens(_ text: String) -> [String] {
        text.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 1 }
    }

    public func count() throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let countStr = try scalar("SELECT count(*) FROM screen_observations") ?? "0"
        return Int(countStr) ?? 0
    }

    public func stats() throws -> ObservationStoreStats {
        lock.lock(); defer { lock.unlock() }
        let totalObs = Int(try scalar("SELECT count(*) FROM screen_observations") ?? "0") ?? 0
        let forgottenObs = Int(try scalar("SELECT count(*) FROM forgotten_observations") ?? "0") ?? 0
        let derivations = Int(try scalar("SELECT count(*) FROM observation_derivations") ?? "0") ?? 0
        let minDateStr = try scalar("SELECT min(observed_at) FROM screen_observations")
        let maxDateStr = try scalar("SELECT max(observed_at) FROM screen_observations")
        let oldest = minDateStr.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
        let newest = maxDateStr.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
        return ObservationStoreStats(
            totalObservations: totalObs,
            forgottenObservations: forgottenObs,
            derivationsCount: derivations,
            oldestObservationDate: oldest,
            newestObservationDate: newest
        )
    }

    // MARK: - SQLite Helpers

    private func transaction<T>(_ block: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let result = try block()
            try exec("COMMIT")
            try protectLegacyFiles()
            return result
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    private func protectLegacyFiles() throws {
        for path in [url.path, url.path + "-wal", url.path + "-shm"]
        where FileManager.default.fileExists(atPath: path) {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
    }

    private func statement(_ sql: String, _ values: [String]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw storageError()
        }
        for (i, value) in values.enumerated() {
            let rc = value.withCString {
                sqlite3_bind_text(stmt, Int32(i + 1), $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            if rc != SQLITE_OK {
                sqlite3_finalize(stmt)
                throw storageError()
            }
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
            let count = sqlite3_column_count(stmt)
            let row = (0..<count).map { col in
                sqlite3_column_text(stmt, col).map { String(cString: $0) } ?? ""
            }
            output.append(row)
            result = sqlite3_step(stmt)
        }
        guard result == SQLITE_DONE else { throw storageError() }
        return output
    }

    private func scalar(_ sql: String, _ values: [String] = []) throws -> String? {
        let stmt = try statement(sql, values); defer { sqlite3_finalize(stmt) }
        let result = sqlite3_step(stmt)
        if result == SQLITE_ROW {
            return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
        }
        guard result == SQLITE_DONE else { throw storageError() }
        return nil
    }

    private func execIfTableExists(_ sql: String, _ values: [String] = [], tableName: String) throws {
        let check = try scalar("SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?", [tableName]) ?? "0"
        if (Int(check) ?? 0) > 0 {
            try exec(sql, values)
        }
    }

    private func storageError() -> ObservationStoreError {
        .storage(db.map { String(cString: sqlite3_errmsg($0)) } ?? "Database unavailable")
    }
}
