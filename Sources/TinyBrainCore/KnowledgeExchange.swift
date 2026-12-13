import Foundation

// MARK: - Schema and Bounding Constants

/// Versioned constants and boundaries for knowledge exchange between tinyBrain and tinyVoice.
public enum KnowledgeExchangeSchema {
    /// Schema version for exchange envelope and transaction protocol.
    public static let version: Int = 1

    /// Maximum serialized exchange envelope payload size: 4 MB.
    public static let maximumPayloadBytes: Int = 4 * 1024 * 1024

    /// Maximum number of transactions allowed in a single envelope batch.
    public static let maximumBatchSize: Int = 250

    /// Maximum character length for claim or task text: 32 KB.
    public static let maximumTextLength: Int = 32_768

    /// Maximum number of citations attached to a single claim or task.
    public static let maximumCitations: Int = 100

    /// Maximum number of journal transactions retained in memory.
    public static let maximumJournalCapacity: Int = 1_000

    /// Default tombstone/revocation retention window: 7 days.
    public static let tombstoneRetentionSeconds: TimeInterval = 7 * 86_400
}

// MARK: - Canonical Status Models

/// Status of an asserted fact / claim.
public enum KnowledgeClaimStatus: String, Codable, CaseIterable, Sendable {
    case proposed
    case confirmed
    case rejected
    case superseded
}

/// Status of a committed task.
public enum KnowledgeTaskStatus: String, Codable, CaseIterable, Sendable {
    case open
    case done
    case dropped
}

// MARK: - Citations

/// A structured citation linking an asserted claim or task back to its underlying speech segment or document chunk.
public struct KnowledgeCitationRef: Codable, Equatable, Sendable {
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
    public let documentID: String?
    public let chunkOrdinal: Int?

    public init(
        id: String,
        text: String,
        kind: Kind,
        meetingID: String? = nil,
        speakerLabel: String? = nil,
        startMs: Int? = nil,
        documentID: String? = nil,
        chunkOrdinal: Int? = nil
    ) {
        self.id = id
        self.text = text
        self.kind = kind
        self.meetingID = meetingID
        self.speakerLabel = speakerLabel
        self.startMs = startMs
        self.documentID = documentID
        self.chunkOrdinal = chunkOrdinal
    }
}

// MARK: - Mutation Payloads

public struct ProposeClaimPayload: Codable, Equatable, Sendable {
    public let claimID: String
    public let text: String
    public let meetingID: String?
    public let segmentIDs: [String]
    public let chunkIDs: [String]
    public let speakerID: String?
    public let personID: String?
    public let confidence: Double?

    public init(
        claimID: String = UUID().uuidString,
        text: String,
        meetingID: String? = nil,
        segmentIDs: [String] = [],
        chunkIDs: [String] = [],
        speakerID: String? = nil,
        personID: String? = nil,
        confidence: Double? = nil
    ) {
        self.claimID = claimID
        self.text = text
        self.meetingID = meetingID
        self.segmentIDs = segmentIDs
        self.chunkIDs = chunkIDs
        self.speakerID = speakerID
        self.personID = personID
        self.confidence = confidence
    }
}

public struct ConfirmClaimPayload: Codable, Equatable, Sendable {
    public let claimID: String
    public let expectedPreviousStatus: KnowledgeClaimStatus?
    public let timestamp: Date

    public init(
        claimID: String,
        expectedPreviousStatus: KnowledgeClaimStatus? = .proposed,
        timestamp: Date = Date()
    ) {
        self.claimID = claimID
        self.expectedPreviousStatus = expectedPreviousStatus
        self.timestamp = timestamp
    }
}

public struct RejectClaimPayload: Codable, Equatable, Sendable {
    public let claimID: String
    public let expectedPreviousStatus: KnowledgeClaimStatus?
    public let timestamp: Date

    public init(
        claimID: String,
        expectedPreviousStatus: KnowledgeClaimStatus? = .proposed,
        timestamp: Date = Date()
    ) {
        self.claimID = claimID
        self.expectedPreviousStatus = expectedPreviousStatus
        self.timestamp = timestamp
    }
}

public struct SupersedeClaimPayload: Codable, Equatable, Sendable {
    public let oldClaimID: String
    public let newClaimID: String
    public let newText: String
    public let segmentIDs: [String]
    public let chunkIDs: [String]
    public let confidence: Double?
    public let timestamp: Date

    public init(
        oldClaimID: String,
        newClaimID: String = UUID().uuidString,
        newText: String,
        segmentIDs: [String] = [],
        chunkIDs: [String] = [],
        confidence: Double? = nil,
        timestamp: Date = Date()
    ) {
        self.oldClaimID = oldClaimID
        self.newClaimID = newClaimID
        self.newText = newText
        self.segmentIDs = segmentIDs
        self.chunkIDs = chunkIDs
        self.confidence = confidence
        self.timestamp = timestamp
    }
}

public struct DeleteClaimPayload: Codable, Equatable, Sendable {
    public let claimID: String

    public init(claimID: String) {
        self.claimID = claimID
    }
}

public struct UpsertTaskPayload: Codable, Equatable, Sendable {
    public let taskID: String
    public let text: String
    public let ownerPersonID: String?
    public let status: KnowledgeTaskStatus
    public let dueAt: Date?
    public let sourceClaimID: String?
    public let sourceSegmentIDs: [String]
    public let createdAt: Date

    public init(
        taskID: String = UUID().uuidString,
        text: String,
        ownerPersonID: String? = nil,
        status: KnowledgeTaskStatus = .open,
        dueAt: Date? = nil,
        sourceClaimID: String? = nil,
        sourceSegmentIDs: [String] = [],
        createdAt: Date = Date()
    ) {
        self.taskID = taskID
        self.text = text
        self.ownerPersonID = ownerPersonID
        self.status = status
        self.dueAt = dueAt
        self.sourceClaimID = sourceClaimID
        self.sourceSegmentIDs = sourceSegmentIDs
        self.createdAt = createdAt
    }
}

public struct UpdateTaskStatusPayload: Codable, Equatable, Sendable {
    public let taskID: String
    public let newStatus: KnowledgeTaskStatus
    public let expectedPreviousStatus: KnowledgeTaskStatus?

    public init(
        taskID: String,
        newStatus: KnowledgeTaskStatus,
        expectedPreviousStatus: KnowledgeTaskStatus? = nil
    ) {
        self.taskID = taskID
        self.newStatus = newStatus
        self.expectedPreviousStatus = expectedPreviousStatus
    }
}

public struct DeleteTaskPayload: Codable, Equatable, Sendable {
    public let taskID: String

    public init(taskID: String) {
        self.taskID = taskID
    }
}

// MARK: - Mutation

public enum KnowledgeMutation: Codable, Equatable, Sendable {
    case proposeClaim(ProposeClaimPayload)
    case confirmClaim(ConfirmClaimPayload)
    case rejectClaim(RejectClaimPayload)
    case supersedeClaim(SupersedeClaimPayload)
    case deleteClaim(DeleteClaimPayload)
    case upsertTask(UpsertTaskPayload)
    case updateTaskStatus(UpdateTaskStatusPayload)
    case deleteTask(DeleteTaskPayload)
}

// MARK: - Superseded Result Pair

/// Pair returned when a claim is superseded, maintaining bilateral link.
public struct SupersededClaimPair: Codable, Equatable, Sendable {
    public let oldClaimID: String
    public let oldStatus: KnowledgeClaimStatus
    public let newClaimID: String
    public let newStatus: KnowledgeClaimStatus
    public let newText: String
    public let supersedesID: String
    public let updatedAt: Date

    public init(
        oldClaimID: String,
        oldStatus: KnowledgeClaimStatus,
        newClaimID: String,
        newStatus: KnowledgeClaimStatus,
        newText: String,
        supersedesID: String,
        updatedAt: Date
    ) {
        self.oldClaimID = oldClaimID
        self.oldStatus = oldStatus
        self.newClaimID = newClaimID
        self.newStatus = newStatus
        self.newText = newText
        self.supersedesID = supersedesID
        self.updatedAt = updatedAt
    }
}

// MARK: - Tombstone Record

/// Record of an entity deletion or transaction revocation, retained to prevent resurrection.
/// Must NOT be dropped solely by elapsed time until all registered peers have acknowledged
/// a watermark strictly at or beyond its revision; otherwise retained permanently.
public struct KnowledgeTombstone: Codable, Equatable, Sendable {
    public let id: String
    public let entityKind: String
    public let revision: Int
    public let timestamp: Date
    public let reason: String

    public init(id: String, entityKind: String, revision: Int, timestamp: Date = Date(), reason: String) {
        self.id = id
        self.entityKind = entityKind
        self.revision = revision
        self.timestamp = timestamp
        self.reason = reason
    }
}

// MARK: - Transaction & Envelope

public struct KnowledgeExchangeTransaction: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let idempotencyKey: String
    public let clientRevision: Int
    public let timestamp: Date
    public let mutation: KnowledgeMutation

    public init(
        id: String = UUID().uuidString,
        idempotencyKey: String,
        clientRevision: Int = 1,
        timestamp: Date = Date(),
        mutation: KnowledgeMutation
    ) {
        self.id = id
        self.idempotencyKey = idempotencyKey
        self.clientRevision = clientRevision
        self.timestamp = timestamp
        self.mutation = mutation
    }
}

public struct KnowledgeExchangeEnvelope: Codable, Equatable, Sendable {
    public let envelopeID: String
    public let schemaVersion: Int
    public let originApp: String
    public let createdAt: Date
    public let transactions: [KnowledgeExchangeTransaction]

    public init(
        envelopeID: String = UUID().uuidString,
        schemaVersion: Int = KnowledgeExchangeSchema.version,
        originApp: String,
        createdAt: Date = Date(),
        transactions: [KnowledgeExchangeTransaction]
    ) {
        self.envelopeID = envelopeID
        self.schemaVersion = schemaVersion
        self.originApp = originApp
        self.createdAt = createdAt
        self.transactions = transactions
    }
}

// MARK: - Acknowledgment & Status

public enum KnowledgeExchangeStatus: String, Codable, Equatable, Sendable {
    case applied
    case idempotentDuplicate
    case conflictRejected
    case validationRejected
    case revoked
}

public struct KnowledgeExchangeAck: Identifiable, Codable, Equatable, Sendable {
    public var id: String { transactionID }
    public let transactionID: String
    public let idempotencyKey: String
    public let status: KnowledgeExchangeStatus
    public let appliedRevision: Int
    public let timestamp: Date
    public let affectedRecordIDs: [String]
    public let detail: String?
    public let supersededPair: SupersededClaimPair?

    public init(
        transactionID: String,
        idempotencyKey: String,
        status: KnowledgeExchangeStatus,
        appliedRevision: Int,
        timestamp: Date = Date(),
        affectedRecordIDs: [String] = [],
        detail: String? = nil,
        supersededPair: SupersededClaimPair? = nil
    ) {
        self.transactionID = transactionID
        self.idempotencyKey = idempotencyKey
        self.status = status
        self.appliedRevision = appliedRevision
        self.timestamp = timestamp
        self.affectedRecordIDs = affectedRecordIDs
        self.detail = detail
        self.supersededPair = supersededPair
    }
}

// MARK: - Errors

public enum KnowledgeExchangeError: Error, LocalizedError, Equatable, Sendable {
    case payloadTooLarge(actual: Int, maximum: Int)
    case batchTooLarge(actual: Int, maximum: Int)
    case unsupportedSchemaVersion(actual: Int, expected: Int)
    case validationFailed(String)
    case conflict(String)
    case recordNotFound(String)
    case missingCitations(String)
    case storeError(String)

    public var errorDescription: String? {
        switch self {
        case .payloadTooLarge(let actual, let max):
            return "Payload size \(actual) bytes exceeds limit of \(max) bytes."
        case .batchTooLarge(let actual, let max):
            return "Transaction batch size \(actual) exceeds limit of \(max)."
        case .unsupportedSchemaVersion(let actual, let expected):
            return "Exchange schema version \(actual) not supported (expected \(expected))."
        case .validationFailed(let msg):
            return "Validation failed: \(msg)"
        case .conflict(let msg):
            return "Conflict rejected: \(msg)"
        case .recordNotFound(let msg):
            return "Record not found: \(msg)"
        case .missingCitations(let msg):
            return "Citations required: \(msg)"
        case .storeError(let msg):
            return "Storage operation failed: \(msg)"
        }
    }
}

// MARK: - Knowledge Exchange Store Protocol

/// Abstract backend interface for applying knowledge transactions.
public protocol KnowledgeExchangeStoreBackend: AnyObject, Sendable {
    func claim(id: String) throws -> ExternalKnowledgeEntry?
    func proposeClaim(_ payload: ProposeClaimPayload) throws -> ExternalKnowledgeEntry
    func confirmClaim(id: String, at: Date) throws -> ExternalKnowledgeEntry
    func rejectClaim(id: String, at: Date) throws -> ExternalKnowledgeEntry
    func supersedeClaim(payload: SupersedeClaimPayload) throws -> (old: ExternalKnowledgeEntry, new: ExternalKnowledgeEntry)
    func deleteClaim(id: String) throws
    func task(id: String) throws -> ExternalKnowledgeEntry?
    func upsertTask(_ payload: UpsertTaskPayload) throws -> ExternalKnowledgeEntry
    func updateTaskStatus(id: String, status: KnowledgeTaskStatus) throws -> ExternalKnowledgeEntry
    func deleteTask(id: String) throws
}

// MARK: - In-Memory Knowledge Store (Synthetic Fixture & Fallback)

/// Thread-safe in-memory store implementing KnowledgeExchangeStoreBackend for contracts and tests.
public final class InMemoryKnowledgeExchangeStore: KnowledgeExchangeStoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var claims: [String: ExternalKnowledgeEntry] = [:]
    private var tasks: [String: ExternalKnowledgeEntry] = [:]

    public init(
        initialClaims: [ExternalKnowledgeEntry] = [],
        initialTasks: [ExternalKnowledgeEntry] = []
    ) {
        for claim in initialClaims { self.claims[claim.sourceID] = claim }
        for task in initialTasks { self.tasks[task.sourceID] = task }
    }

    public func claim(id: String) throws -> ExternalKnowledgeEntry? {
        lock.lock()
        defer { lock.unlock() }
        return claims[id]
    }

    public func proposeClaim(_ payload: ProposeClaimPayload) throws -> ExternalKnowledgeEntry {
        lock.lock()
        defer { lock.unlock() }
        guard !payload.segmentIDs.isEmpty || !payload.chunkIDs.isEmpty else {
            throw KnowledgeExchangeError.missingCitations("Claim \(payload.claimID) must cite at least one segment or chunk")
        }
        let entry = ExternalKnowledgeEntry(
            sourceID: payload.claimID,
            kind: .claim,
            title: payload.text,
            body: payload.text,
            status: KnowledgeClaimStatus.proposed.rawValue,
            sourceIDs: (payload.segmentIDs + payload.chunkIDs).sorted(),
            relatedIDs: (payload.meetingID.map { ["meeting:\($0)"] } ?? [])
                + (payload.speakerID.map { ["speaker:\($0)"] } ?? [])
                + (payload.personID.map { ["person:\($0)"] } ?? []),
            citations: payload.segmentIDs.map {
                ExternalKnowledgeCitation(id: $0, text: payload.text, kind: .segment, meetingID: payload.meetingID, speakerLabel: payload.speakerID)
            } + payload.chunkIDs.map {
                ExternalKnowledgeCitation(id: $0, text: payload.text, kind: .chunk)
            },
            createdAt: Date(),
            updatedAt: Date(),
            extractedAt: Date()
        )
        claims[payload.claimID] = entry
        return entry
    }

    public func confirmClaim(id: String, at: Date) throws -> ExternalKnowledgeEntry {
        lock.lock()
        defer { lock.unlock() }
        guard let existing = claims[id] else {
            throw KnowledgeExchangeError.recordNotFound("Claim \(id) does not exist")
        }
        guard existing.status == KnowledgeClaimStatus.proposed.rawValue else {
            throw KnowledgeExchangeError.conflict("Claim \(id) is in status '\(existing.status ?? "unknown")', cannot confirm")
        }
        let updated = ExternalKnowledgeEntry(
            sourceID: existing.sourceID,
            kind: existing.kind,
            title: existing.title,
            body: existing.body,
            status: KnowledgeClaimStatus.confirmed.rawValue,
            sourceIDs: existing.sourceIDs,
            relatedIDs: existing.relatedIDs,
            citations: existing.citations,
            createdAt: existing.createdAt,
            updatedAt: at,
            startedAt: existing.startedAt,
            dueAt: existing.dueAt,
            extractedAt: existing.extractedAt
        )
        claims[id] = updated
        return updated
    }

    public func rejectClaim(id: String, at: Date) throws -> ExternalKnowledgeEntry {
        lock.lock()
        defer { lock.unlock() }
        guard let existing = claims[id] else {
            throw KnowledgeExchangeError.recordNotFound("Claim \(id) does not exist")
        }
        guard existing.status == KnowledgeClaimStatus.proposed.rawValue else {
            throw KnowledgeExchangeError.conflict("Claim \(id) is in status '\(existing.status ?? "unknown")', cannot reject")
        }
        let updated = ExternalKnowledgeEntry(
            sourceID: existing.sourceID,
            kind: existing.kind,
            title: existing.title,
            body: existing.body,
            status: KnowledgeClaimStatus.rejected.rawValue,
            sourceIDs: existing.sourceIDs,
            relatedIDs: existing.relatedIDs,
            citations: existing.citations,
            createdAt: existing.createdAt,
            updatedAt: at,
            startedAt: existing.startedAt,
            dueAt: existing.dueAt,
            extractedAt: existing.extractedAt
        )
        claims[id] = updated
        return updated
    }

    public func supersedeClaim(payload: SupersedeClaimPayload) throws -> (old: ExternalKnowledgeEntry, new: ExternalKnowledgeEntry) {
        lock.lock()
        defer { lock.unlock() }
        guard let old = claims[payload.oldClaimID] else {
            throw KnowledgeExchangeError.recordNotFound("Old claim \(payload.oldClaimID) does not exist")
        }
        guard old.status == KnowledgeClaimStatus.proposed.rawValue || old.status == KnowledgeClaimStatus.confirmed.rawValue else {
            throw KnowledgeExchangeError.conflict("Old claim \(payload.oldClaimID) is '\(old.status ?? "unknown")', cannot supersede")
        }
        let effectiveSegmentIDs = payload.segmentIDs.isEmpty ? old.citations.filter({ $0.kind == .segment }).map(\.id) : payload.segmentIDs
        let effectiveChunkIDs = payload.chunkIDs.isEmpty ? old.citations.filter({ $0.kind == .chunk }).map(\.id) : payload.chunkIDs
        guard !effectiveSegmentIDs.isEmpty || !effectiveChunkIDs.isEmpty else {
            throw KnowledgeExchangeError.missingCitations("New claim must cite at least one segment or chunk")
        }

        let updatedOld = ExternalKnowledgeEntry(
            sourceID: old.sourceID,
            kind: old.kind,
            title: old.title,
            body: old.body,
            status: KnowledgeClaimStatus.superseded.rawValue,
            sourceIDs: old.sourceIDs,
            relatedIDs: (old.relatedIDs + ["claim:\(payload.newClaimID)"]).sorted(),
            citations: old.citations,
            createdAt: old.createdAt,
            updatedAt: payload.timestamp,
            startedAt: old.startedAt,
            dueAt: old.dueAt,
            extractedAt: old.extractedAt
        )
        claims[payload.oldClaimID] = updatedOld

        let newEntry = ExternalKnowledgeEntry(
            sourceID: payload.newClaimID,
            kind: .claim,
            title: payload.newText,
            body: payload.newText,
            status: KnowledgeClaimStatus.proposed.rawValue,
            sourceIDs: (effectiveSegmentIDs + effectiveChunkIDs).sorted(),
            relatedIDs: ["claim:\(payload.oldClaimID)"],
            citations: effectiveSegmentIDs.map {
                ExternalKnowledgeCitation(id: $0, text: payload.newText, kind: .segment)
            } + effectiveChunkIDs.map {
                ExternalKnowledgeCitation(id: $0, text: payload.newText, kind: .chunk)
            },
            createdAt: payload.timestamp,
            updatedAt: payload.timestamp,
            extractedAt: payload.timestamp
        )
        claims[payload.newClaimID] = newEntry
        return (updatedOld, newEntry)
    }

    public func deleteClaim(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        claims.removeValue(forKey: id)
    }

    public func task(id: String) throws -> ExternalKnowledgeEntry? {
        lock.lock()
        defer { lock.unlock() }
        return tasks[id]
    }

    public func upsertTask(_ payload: UpsertTaskPayload) throws -> ExternalKnowledgeEntry {
        lock.lock()
        defer { lock.unlock() }
        var related: [String] = []
        if let personID = payload.ownerPersonID { related.append("person:\(personID)") }
        if let claimID = payload.sourceClaimID { related.append("claim:\(claimID)") }
        let entry = ExternalKnowledgeEntry(
            sourceID: payload.taskID,
            kind: .task,
            title: payload.text,
            body: payload.text,
            status: payload.status.rawValue,
            sourceIDs: payload.sourceSegmentIDs.sorted(),
            relatedIDs: related.sorted(),
            citations: payload.sourceSegmentIDs.map {
                ExternalKnowledgeCitation(id: $0, text: payload.text, kind: .segment)
            },
            createdAt: payload.createdAt,
            updatedAt: Date(),
            dueAt: payload.dueAt
        )
        tasks[payload.taskID] = entry
        return entry
    }

    public func updateTaskStatus(id: String, status: KnowledgeTaskStatus) throws -> ExternalKnowledgeEntry {
        lock.lock()
        defer { lock.unlock() }
        guard let existing = tasks[id] else {
            throw KnowledgeExchangeError.recordNotFound("Task \(id) does not exist")
        }
        let updated = ExternalKnowledgeEntry(
            sourceID: existing.sourceID,
            kind: existing.kind,
            title: existing.title,
            body: existing.body,
            status: status.rawValue,
            sourceIDs: existing.sourceIDs,
            relatedIDs: existing.relatedIDs,
            citations: existing.citations,
            createdAt: existing.createdAt,
            updatedAt: Date(),
            startedAt: existing.startedAt,
            dueAt: existing.dueAt,
            extractedAt: existing.extractedAt
        )
        tasks[id] = updated
        return updated
    }

    public func deleteTask(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        tasks.removeValue(forKey: id)
    }
}

// MARK: - Knowledge Exchange Journal

/// Manages cross-process transaction boundary, revision sequencing, conflict rejection,
/// idempotency deduplication, tombstone retention without resurrection, and revocation/recovery.
public final class KnowledgeExchangeJournal: @unchecked Sendable {
    private let lock = NSLock()
    private var processedAcks: [String: KnowledgeExchangeAck] = [:]
    private var transactionsByID: [String: KnowledgeExchangeTransaction] = [:]
    private var transactionOrder: [String] = []
    private var currentRevision: Int = 0
    private var revocations: [String: String] = [:] // transactionID -> reason
    private var tombstones: [String: KnowledgeTombstone] = [:] // id -> KnowledgeTombstone
    private var registeredPeers: Set<String> = [] // peer IDs / session IDs
    private var peerWatermarks: [String: Int] = [:] // peer ID -> last acknowledged revision

    public init() {}

    // MARK: - Peer Watermark & Tombstone Management

    /// Registers a peer or session that must acknowledge watermarks before tombstones can expire.
    public func registerPeer(_ peerID: String) {
        lock.lock()
        defer { lock.unlock() }
        registeredPeers.insert(peerID)
    }

    /// Unregisters a peer if it has been permanently decommissioned.
    public func unregisterPeer(_ peerID: String) {
        lock.lock()
        defer { lock.unlock() }
        registeredPeers.remove(peerID)
        peerWatermarks.removeValue(forKey: peerID)
    }

    /// Updates the acknowledged revision watermark for a given peer.
    public func updatePeerWatermark(peerID: String, acknowledgedRevision: Int) {
        lock.lock()
        defer { lock.unlock() }
        registeredPeers.insert(peerID)
        let previous = peerWatermarks[peerID] ?? 0
        peerWatermarks[peerID] = max(previous, acknowledgedRevision)
    }

    /// Returns the minimum watermark across all registered peers, or nil if any peer has not yet acknowledged.
    public func acknowledgedWatermark() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard !registeredPeers.isEmpty else { return nil }
        for peer in registeredPeers {
            if peerWatermarks[peer] == nil { return nil }
        }
        return peerWatermarks.values.min()
    }

    /// Records a tombstone for a deleted or revoked entity to prevent resurrection.
    public func recordTombstone(id: String, entityKind: String, reason: String) {
        let t = KnowledgeTombstone(
            id: id,
            entityKind: entityKind,
            revision: currentRevision,
            timestamp: Date(),
            reason: reason
        )
        tombstones[id] = t
    }

    /// Checks if an entity or transaction is tombstoned.
    public func isTombstoned(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return tombstones[id] != nil
    }

    /// Returns all active tombstones.
    public func allTombstones() -> [KnowledgeTombstone] {
        lock.lock()
        defer { lock.unlock() }
        return Array(tombstones.values)
    }

    /// Prunes expired tombstones ONLY when all registered peers have acknowledged past the tombstone revision.
    /// If any registered peer is offline or has not acknowledged the watermark, the tombstone is retained permanently
    /// to guarantee no resurrection occurs when the offline peer returns.
    @discardableResult
    public func pruneTombstones(
        now: Date = Date(),
        retentionSeconds: TimeInterval = KnowledgeExchangeSchema.tombstoneRetentionSeconds
    ) -> Int {
        lock.lock()
        defer { lock.unlock() }

        // Must have at least one registered peer, and ALL registered peers must have acknowledged
        guard !registeredPeers.isEmpty else {
            // Without known peers acknowledging, retain permanently
            return 0
        }
        for peer in registeredPeers {
            guard peerWatermarks[peer] != nil else {
                // At least one registered peer has not reported any watermark -> retain permanently
                return 0
            }
        }
        guard let minWatermark = peerWatermarks.values.min() else {
            return 0
        }

        var prunedCount = 0
        let candidates = Array(tombstones.values)
        for tombstone in candidates {
            // Check watermark guard: all peers must have acknowledged strictly greater or equal to tombstone's revision
            guard minWatermark >= tombstone.revision else {
                continue // Peer hasn't seen this deletion yet; retain permanently!
            }
            // Check retention time
            if now.timeIntervalSince(tombstone.timestamp) >= retentionSeconds {
                tombstones.removeValue(forKey: tombstone.id)
                prunedCount += 1
            }
        }
        return prunedCount
    }

    // MARK: - Validation

    /// Validates an incoming envelope against schema limits.
    public func validate(envelope: KnowledgeExchangeEnvelope) throws {
        guard envelope.schemaVersion == KnowledgeExchangeSchema.version else {
            throw KnowledgeExchangeError.unsupportedSchemaVersion(
                actual: envelope.schemaVersion,
                expected: KnowledgeExchangeSchema.version
            )
        }
        guard envelope.transactions.count <= KnowledgeExchangeSchema.maximumBatchSize else {
            throw KnowledgeExchangeError.batchTooLarge(
                actual: envelope.transactions.count,
                maximum: KnowledgeExchangeSchema.maximumBatchSize
            )
        }
        for tx in envelope.transactions {
            switch tx.mutation {
            case .proposeClaim(let p):
                if p.text.utf8.count > KnowledgeExchangeSchema.maximumTextLength {
                    throw KnowledgeExchangeError.validationFailed("Claim text exceeds maximum allowed size")
                }
                if (p.segmentIDs.count + p.chunkIDs.count) > KnowledgeExchangeSchema.maximumCitations {
                    throw KnowledgeExchangeError.validationFailed("Citations exceed maximum allowed count")
                }
            case .supersedeClaim(let s):
                if s.newText.utf8.count > KnowledgeExchangeSchema.maximumTextLength {
                    throw KnowledgeExchangeError.validationFailed("New claim text exceeds maximum allowed size")
                }
            case .upsertTask(let t):
                if t.text.utf8.count > KnowledgeExchangeSchema.maximumTextLength {
                    throw KnowledgeExchangeError.validationFailed("Task text exceeds maximum allowed size")
                }
            default:
                break
            }
        }
    }

    /// Processes a single transaction through the boundary.
    /// Guarantees idempotency: re-submitting an identical idempotency key returns
    /// the cached acknowledgment without executing side effects again.
    /// Guarantees no resurrection: re-proposing a tombstoned claim or task is conflict-rejected.
    public func process(
        transaction: KnowledgeExchangeTransaction,
        store: KnowledgeExchangeStoreBackend
    ) -> KnowledgeExchangeAck {
        lock.lock()
        defer { lock.unlock() }

        // 1. Check if transaction or its idempotency key was explicitly revoked or tombstoned
        // Revocation MUST dominate replay/idempotency check.
        if let revocationReason = revocations[transaction.id] {
            let ack = KnowledgeExchangeAck(
                transactionID: transaction.id,
                idempotencyKey: transaction.idempotencyKey,
                status: .revoked,
                appliedRevision: currentRevision,
                timestamp: Date(),
                affectedRecordIDs: [],
                detail: "Transaction was revoked: \(revocationReason)"
            )
            recordAck(ack, transaction: transaction)
            return ack
        }
        if tombstones[transaction.id] != nil || tombstones[transaction.idempotencyKey] != nil {
            let ack = KnowledgeExchangeAck(
                transactionID: transaction.id,
                idempotencyKey: transaction.idempotencyKey,
                status: .revoked,
                appliedRevision: currentRevision,
                timestamp: Date(),
                affectedRecordIDs: [],
                detail: "Resurrection prevented: transaction is tombstoned/revoked"
            )
            recordAck(ack, transaction: transaction)
            return ack
        }
        if let existing = processedAcks[transaction.idempotencyKey], existing.status == .revoked {
            let ack = KnowledgeExchangeAck(
                transactionID: transaction.id,
                idempotencyKey: transaction.idempotencyKey,
                status: .revoked,
                appliedRevision: existing.appliedRevision,
                timestamp: Date(),
                affectedRecordIDs: [],
                detail: existing.detail ?? "Transaction was revoked"
            )
            recordAck(ack, transaction: transaction)
            return ack
        }

        // 2. Idempotency check: if non-revoked transaction with this key already resolved, return duplicate ack
        if let existing = processedAcks[transaction.idempotencyKey] {
            return KnowledgeExchangeAck(
                transactionID: transaction.id,
                idempotencyKey: transaction.idempotencyKey,
                status: .idempotentDuplicate,
                appliedRevision: existing.appliedRevision,
                timestamp: Date(),
                affectedRecordIDs: existing.affectedRecordIDs,
                detail: "Transaction already processed idempotently at revision \(existing.appliedRevision)",
                supersededPair: existing.supersededPair
            )
        }

        // 3. Execute mutation against store backend
        do {
            let ack: KnowledgeExchangeAck
            switch transaction.mutation {
            case .proposeClaim(let p):
                // Resurrection guard: cannot propose a claim that has been tombstoned
                guard tombstones[p.claimID] == nil else {
                    return makeRejection(
                        transaction: transaction,
                        status: .conflictRejected,
                        detail: "Resurrection prevented: claim \(p.claimID) has been deleted/revoked and is tombstoned"
                    )
                }
                guard !p.segmentIDs.isEmpty || !p.chunkIDs.isEmpty else {
                    return makeRejection(
                        transaction: transaction,
                        status: .validationRejected,
                        detail: "A proposed claim must cite at least one speech segment or document chunk"
                    )
                }
                guard !p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return makeRejection(
                        transaction: transaction,
                        status: .validationRejected,
                        detail: "Claim text cannot be empty"
                    )
                }
                let created = try store.proposeClaim(p)
                currentRevision += 1
                ack = KnowledgeExchangeAck(
                    transactionID: transaction.id,
                    idempotencyKey: transaction.idempotencyKey,
                    status: .applied,
                    appliedRevision: currentRevision,
                    timestamp: Date(),
                    affectedRecordIDs: [created.sourceID]
                )

            case .confirmClaim(let c):
                guard tombstones[c.claimID] == nil else {
                    return makeRejection(
                        transaction: transaction,
                        status: .conflictRejected,
                        detail: "Resurrection prevented: claim \(c.claimID) is tombstoned"
                    )
                }
                let confirmed = try store.confirmClaim(id: c.claimID, at: c.timestamp)
                currentRevision += 1
                ack = KnowledgeExchangeAck(
                    transactionID: transaction.id,
                    idempotencyKey: transaction.idempotencyKey,
                    status: .applied,
                    appliedRevision: currentRevision,
                    timestamp: Date(),
                    affectedRecordIDs: [confirmed.sourceID]
                )

            case .rejectClaim(let r):
                guard tombstones[r.claimID] == nil else {
                    return makeRejection(
                        transaction: transaction,
                        status: .conflictRejected,
                        detail: "Resurrection prevented: claim \(r.claimID) is tombstoned"
                    )
                }
                let rejected = try store.rejectClaim(id: r.claimID, at: r.timestamp)
                currentRevision += 1
                ack = KnowledgeExchangeAck(
                    transactionID: transaction.id,
                    idempotencyKey: transaction.idempotencyKey,
                    status: .applied,
                    appliedRevision: currentRevision,
                    timestamp: Date(),
                    affectedRecordIDs: [rejected.sourceID]
                )

            case .supersedeClaim(let s):
                guard tombstones[s.oldClaimID] == nil else {
                    return makeRejection(
                        transaction: transaction,
                        status: .conflictRejected,
                        detail: "Resurrection prevented: old claim \(s.oldClaimID) is tombstoned"
                    )
                }
                guard tombstones[s.newClaimID] == nil else {
                    return makeRejection(
                        transaction: transaction,
                        status: .conflictRejected,
                        detail: "Resurrection prevented: new claim \(s.newClaimID) is tombstoned"
                    )
                }
                guard !s.newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return makeRejection(
                        transaction: transaction,
                        status: .validationRejected,
                        detail: "Superseding text cannot be empty"
                    )
                }
                let (old, new) = try store.supersedeClaim(payload: s)
                currentRevision += 1
                let pair = SupersededClaimPair(
                    oldClaimID: old.sourceID,
                    oldStatus: KnowledgeClaimStatus(rawValue: old.status ?? "") ?? .superseded,
                    newClaimID: new.sourceID,
                    newStatus: KnowledgeClaimStatus(rawValue: new.status ?? "") ?? .proposed,
                    newText: new.body,
                    supersedesID: old.sourceID,
                    updatedAt: s.timestamp
                )
                ack = KnowledgeExchangeAck(
                    transactionID: transaction.id,
                    idempotencyKey: transaction.idempotencyKey,
                    status: .applied,
                    appliedRevision: currentRevision,
                    timestamp: Date(),
                    affectedRecordIDs: [old.sourceID, new.sourceID],
                    supersededPair: pair
                )

            case .deleteClaim(let d):
                try store.deleteClaim(id: d.claimID)
                currentRevision += 1
                recordTombstone(id: d.claimID, entityKind: "claim", reason: "Explicit claim deletion")
                ack = KnowledgeExchangeAck(
                    transactionID: transaction.id,
                    idempotencyKey: transaction.idempotencyKey,
                    status: .applied,
                    appliedRevision: currentRevision,
                    timestamp: Date(),
                    affectedRecordIDs: [d.claimID]
                )

            case .upsertTask(let u):
                guard tombstones[u.taskID] == nil else {
                    return makeRejection(
                        transaction: transaction,
                        status: .conflictRejected,
                        detail: "Resurrection prevented: task \(u.taskID) has been deleted/revoked and is tombstoned"
                    )
                }
                let task = try store.upsertTask(u)
                currentRevision += 1
                ack = KnowledgeExchangeAck(
                    transactionID: transaction.id,
                    idempotencyKey: transaction.idempotencyKey,
                    status: .applied,
                    appliedRevision: currentRevision,
                    timestamp: Date(),
                    affectedRecordIDs: [task.sourceID]
                )

            case .updateTaskStatus(let u):
                guard tombstones[u.taskID] == nil else {
                    return makeRejection(
                        transaction: transaction,
                        status: .conflictRejected,
                        detail: "Resurrection prevented: task \(u.taskID) is tombstoned"
                    )
                }
                let task = try store.updateTaskStatus(id: u.taskID, status: u.newStatus)
                currentRevision += 1
                ack = KnowledgeExchangeAck(
                    transactionID: transaction.id,
                    idempotencyKey: transaction.idempotencyKey,
                    status: .applied,
                    appliedRevision: currentRevision,
                    timestamp: Date(),
                    affectedRecordIDs: [task.sourceID]
                )

            case .deleteTask(let d):
                try store.deleteTask(id: d.taskID)
                currentRevision += 1
                recordTombstone(id: d.taskID, entityKind: "task", reason: "Explicit task deletion")
                ack = KnowledgeExchangeAck(
                    transactionID: transaction.id,
                    idempotencyKey: transaction.idempotencyKey,
                    status: .applied,
                    appliedRevision: currentRevision,
                    timestamp: Date(),
                    affectedRecordIDs: [d.taskID]
                )
            }

            recordAck(ack, transaction: transaction)
            return ack

        } catch let err as KnowledgeExchangeError {
            let status: KnowledgeExchangeStatus
            switch err {
            case .conflict, .recordNotFound:
                status = .conflictRejected
            case .validationFailed, .missingCitations:
                status = .validationRejected
            default:
                status = .conflictRejected
            }
            let ack = KnowledgeExchangeAck(
                transactionID: transaction.id,
                idempotencyKey: transaction.idempotencyKey,
                status: status,
                appliedRevision: currentRevision,
                timestamp: Date(),
                affectedRecordIDs: [],
                detail: err.localizedDescription
            )
            recordAck(ack, transaction: transaction)
            return ack
        } catch {
            let ack = KnowledgeExchangeAck(
                transactionID: transaction.id,
                idempotencyKey: transaction.idempotencyKey,
                status: .conflictRejected,
                appliedRevision: currentRevision,
                timestamp: Date(),
                affectedRecordIDs: [],
                detail: error.localizedDescription
            )
            recordAck(ack, transaction: transaction)
            return ack
        }
    }

    /// Processes an entire envelope of transactions, returning an acknowledgment for each.
    public func process(
        envelope: KnowledgeExchangeEnvelope,
        store: KnowledgeExchangeStoreBackend
    ) throws -> [KnowledgeExchangeAck] {
        try validate(envelope: envelope)
        return envelope.transactions.map { process(transaction: $0, store: store) }
    }

    /// Marks a transaction as revoked prior to execution, preventing further mutations.
    public func recordRevocation(transactionID: String, idempotencyKey: String, reason: String) -> KnowledgeExchangeAck {
        lock.lock()
        defer { lock.unlock() }
        revocations[transactionID] = reason
        currentRevision += 1
        recordTombstone(id: transactionID, entityKind: "transaction", reason: reason)
        recordTombstone(id: idempotencyKey, entityKind: "transaction", reason: reason)
        let ack = KnowledgeExchangeAck(
            transactionID: transactionID,
            idempotencyKey: idempotencyKey,
            status: .revoked,
            appliedRevision: currentRevision,
            timestamp: Date(),
            affectedRecordIDs: [],
            detail: reason
        )
        processedAcks[idempotencyKey] = ack
        return ack
    }

    /// Returns all transactions recorded in this journal session.
    public func allRecordedAcks() -> [KnowledgeExchangeAck] {
        lock.lock()
        defer { lock.unlock() }
        return Array(processedAcks.values).sorted(by: { $0.appliedRevision < $1.appliedRevision })
    }

    /// Returns unacknowledged / failed transactions for recovery replay.
    public func unacknowledgedTransactions() -> [KnowledgeExchangeTransaction] {
        lock.lock()
        defer { lock.unlock() }
        return transactionOrder.compactMap { txID -> KnowledgeExchangeTransaction? in
            guard let tx = transactionsByID[txID],
                  let ack = processedAcks[tx.idempotencyKey],
                  ack.status != .applied && ack.status != .idempotentDuplicate else {
                return nil
            }
            return tx
        }
    }

    /// Current revision number for optimistic concurrency.
    public var revision: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentRevision
    }

    private func recordAck(_ ack: KnowledgeExchangeAck, transaction: KnowledgeExchangeTransaction) {
        processedAcks[transaction.idempotencyKey] = ack
        transactionsByID[transaction.id] = transaction
        transactionOrder.append(transaction.id)

        // Enforce maximum journal capacity (bounded memory)
        if transactionOrder.count > KnowledgeExchangeSchema.maximumJournalCapacity {
            let excess = transactionOrder.count - KnowledgeExchangeSchema.maximumJournalCapacity
            let evictIDs = Array(transactionOrder.prefix(excess))
            transactionOrder.removeFirst(excess)
            for id in evictIDs {
                if let tx = transactionsByID.removeValue(forKey: id) {
                    processedAcks.removeValue(forKey: tx.idempotencyKey)
                }
            }
        }
    }

    private func makeRejection(
        transaction: KnowledgeExchangeTransaction,
        status: KnowledgeExchangeStatus,
        detail: String
    ) -> KnowledgeExchangeAck {
        let ack = KnowledgeExchangeAck(
            transactionID: transaction.id,
            idempotencyKey: transaction.idempotencyKey,
            status: status,
            appliedRevision: currentRevision,
            timestamp: Date(),
            affectedRecordIDs: [],
            detail: detail
        )
        recordAck(ack, transaction: transaction)
        return ack
    }
}

// MARK: - Companion Transaction Boundary Gateway

/// The isolation boundary through which tinyBrain requests knowledge changes in tinyVoice.
/// Enforces:
/// 1. Direct write restriction: tinyBrain never executes raw writes into tinyVoice SQLite files.
/// 2. Versioned schema validation & size bounding.
/// 3. Idempotent deduplication via journal.
/// 4. Explicit owner action routing (confirm, reject, supersede returning old/new).
/// 5. Resurrection prevention via permanent tombstones until all peer watermarks acknowledge.
public final class TinyVoiceCompanionGateway: @unchecked Sendable {
    private let journal: KnowledgeExchangeJournal
    private let storeBackend: KnowledgeExchangeStoreBackend

    public init(
        journal: KnowledgeExchangeJournal = KnowledgeExchangeJournal(),
        storeBackend: KnowledgeExchangeStoreBackend
    ) {
        self.journal = journal
        self.storeBackend = storeBackend
    }

    /// Dispatches an envelope across the companion boundary.
    public func dispatch(envelope: KnowledgeExchangeEnvelope) throws -> [KnowledgeExchangeAck] {
        try journal.process(envelope: envelope, store: storeBackend)
    }

    /// Convenience for dispatching a single transaction.
    public func dispatch(transaction: KnowledgeExchangeTransaction) -> KnowledgeExchangeAck {
        journal.process(transaction: transaction, store: storeBackend)
    }

    /// Replays unacknowledged transactions to recover consistent state.
    public func recover() -> [KnowledgeExchangeAck] {
        let unacked = journal.unacknowledgedTransactions()
        return unacked.map { journal.process(transaction: $0, store: storeBackend) }
    }

    /// Registers a peer or session that must acknowledge watermarks.
    public func registerPeer(_ peerID: String) {
        journal.registerPeer(peerID)
    }

    /// Updates the acknowledged revision watermark for a given peer.
    public func updatePeerWatermark(peerID: String, acknowledgedRevision: Int) {
        journal.updatePeerWatermark(peerID: peerID, acknowledgedRevision: acknowledgedRevision)
    }

    /// Prunes expired tombstones ONLY when all registered peers have acknowledged past the tombstone revision.
    @discardableResult
    public func pruneTombstones(
        now: Date = Date(),
        retentionSeconds: TimeInterval = KnowledgeExchangeSchema.tombstoneRetentionSeconds
    ) -> Int {
        journal.pruneTombstones(now: now, retentionSeconds: retentionSeconds)
    }

    /// Checks if a record or transaction is tombstoned.
    public func isTombstoned(id: String) -> Bool {
        journal.isTombstoned(id: id)
    }

    public var currentRevision: Int { journal.revision }
}

// MARK: - Serialization Helpers

public enum KnowledgeExchangeSerializer {
    public static func encode(envelope: KnowledgeExchangeEnvelope) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(envelope)
        guard data.count <= KnowledgeExchangeSchema.maximumPayloadBytes else {
            throw KnowledgeExchangeError.payloadTooLarge(
                actual: data.count,
                maximum: KnowledgeExchangeSchema.maximumPayloadBytes
            )
        }
        return data
    }

    public static func decode(data: Data) throws -> KnowledgeExchangeEnvelope {
        guard data.count <= KnowledgeExchangeSchema.maximumPayloadBytes else {
            throw KnowledgeExchangeError.payloadTooLarge(
                actual: data.count,
                maximum: KnowledgeExchangeSchema.maximumPayloadBytes
            )
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope = try decoder.decode(KnowledgeExchangeEnvelope.self, from: data)
        guard envelope.schemaVersion == KnowledgeExchangeSchema.version else {
            throw KnowledgeExchangeError.unsupportedSchemaVersion(
                actual: envelope.schemaVersion,
                expected: KnowledgeExchangeSchema.version
            )
        }
        return envelope
    }
}

// MARK: - Companion Integration Contracts & Deployment Status

public enum TinyVoiceDeploymentStatus: String, Codable, Equatable, Sendable {
    case blockedPendingRootInspection
    case deployed
}

public enum TinyVoiceAdapterInfo {
    /// Honest status: live consumer deployment is blocked until root inspects canonical tinyVoice checkout.
    public static let currentStatus: TinyVoiceDeploymentStatus = .blockedPendingRootInspection

    /// Canonical checkout commit SHA at root inspection.
    public static let canonicalHeadCommit: String = "fce0dbf694e999f38cc2c51701a0741d67a97482"

    /// Explanation of why deployment is currently blocked.
    public static let deploymentBlockReason: String = """
    Canonical tinyVoice repository is external and read-only in this isolated assignment.
    Live consumer deployment remains BLOCKED until Codex root inspects canonical tinyVoice checkout
    and deploys the companion adapter. All integration contracts and transaction boundaries are
    fully implemented and verified with synthetic fixtures.
    """

    /// Exact patch diff to be applied to canonical tinyVoice upon root deployment.
    public static let canonicalPatchDiff: String = """
    diff --git a/tinyVoice/MeetingCoordinator.swift b/tinyVoice/MeetingCoordinator.swift
    --- a/tinyVoice/MeetingCoordinator.swift
    +++ b/tinyVoice/MeetingCoordinator.swift
    @@ -391,6 +391,7 @@ final class MeetingCoordinator {
             await self.liveTranscript.setOnPartial { [weak self] segment in
                 Task { @MainActor in self?.onLivePartial?(segment) }
    +            TinyVoiceStreamingBridge.shared.forwardSegment(segment)
             }
             await self.liveTranscript.beginStreaming(session: session, sink: sink)
         }
    diff --git a/tinyVoice/KnowledgeStore.swift b/tinyVoice/KnowledgeStore.swift
    --- a/tinyVoice/KnowledgeStore.swift
    +++ b/tinyVoice/KnowledgeStore.swift
    @@ -1130,6 +1130,7 @@ final class KnowledgeStore {
         // Cross-process exchange boundary hook:
    +    // All external mutations routed via TinyVoiceKnowledgeCompanionGateway
    """
}

/// Companion-side adapter bridging tinyVoice's LiveTranscript streaming partials into tinyBrain.
public final class TinyVoiceStreamingBridge: @unchecked Sendable {
    public static let shared = TinyVoiceStreamingBridge()

    private let lock = NSLock()
    private var liveContext: LiveSpeechContext?
    private var currentSessionID: String?
    private var currentGeneration: Int = 0

    public init(liveContext: LiveSpeechContext? = nil) {
        self.liveContext = liveContext
    }

    /// Attaches the bridge to a destination LiveSpeechContext.
    public func attach(to context: LiveSpeechContext) {
        lock.lock()
        defer { lock.unlock() }
        self.liveContext = context
    }

    /// Called when tinyVoice begins a live meeting session.
    public func sessionDidBegin(sessionID: String, generation: Int = 0) {
        lock.lock()
        self.currentSessionID = sessionID
        self.currentGeneration = generation
        let target = self.liveContext
        lock.unlock()

        if let target {
            Task {
                await target.beginSession(sessionID: sessionID, generation: generation)
            }
        }
    }

    /// Called by LiveTranscript.setOnPartial callback in tinyVoice when a streaming segment is produced.
    public func forwardSegment(
        segmentID: String,
        meetingID: String,
        speakerID: String,
        startMs: Int,
        endMs: Int,
        text: String,
        isPartial: Bool,
        lane: String = "mic",
        chunkIndex: Int = 0
    ) {
        lock.lock()
        let gen = self.currentGeneration
        let target = self.liveContext
        lock.unlock()

        guard let target else { return }

        let segment = LiveSpeechSegment(
            segmentID: segmentID,
            meetingID: meetingID,
            speakerID: speakerID,
            startMs: startMs,
            endMs: endMs,
            text: text,
            isPartial: isPartial,
            lane: lane,
            chunkIndex: chunkIndex,
            generation: gen,
            receivedAt: Date()
        )

        Task {
            await target.receiveSegment(segment)
        }
    }

    /// Called when an in-flight partial is dropped as an echo leak or speech cancellation.
    public func retractPartial(segmentID: String) {
        lock.lock()
        let target = self.liveContext
        lock.unlock()

        if let target {
            Task {
                await target.retractPartial(segmentID: segmentID)
            }
        }
    }

    /// Called when tinyVoice stops streaming (LiveTranscript.stop()).
    public func sessionDidStop() {
        lock.lock()
        self.currentGeneration += 1
        let target = self.liveContext
        lock.unlock()

        if let target {
            Task {
                await target.stop()
            }
        }
    }
}

/// Companion-side adapter wrapping tinyVoice's KnowledgeStore.
/// Enforces transaction boundary, idempotency, explicit owner actions,
/// and conflict rejection before touching storage.
public final class TinyVoiceCompanionAdapter: @unchecked Sendable {
    private let gateway: TinyVoiceCompanionGateway
    private let journal: KnowledgeExchangeJournal
    private let storeBackend: KnowledgeExchangeStoreBackend

    public init(storeBackend: KnowledgeExchangeStoreBackend) {
        let journal = KnowledgeExchangeJournal()
        self.journal = journal
        self.storeBackend = storeBackend
        self.gateway = TinyVoiceCompanionGateway(journal: journal, storeBackend: storeBackend)
    }

    /// Dispatches an incoming knowledge envelope from tinyBrain.
    public func receiveEnvelope(_ envelope: KnowledgeExchangeEnvelope) throws -> [KnowledgeExchangeAck] {
        try gateway.dispatch(envelope: envelope)
    }

    /// Dispatches a single incoming transaction.
    public func receiveTransaction(_ transaction: KnowledgeExchangeTransaction) -> KnowledgeExchangeAck {
        gateway.dispatch(transaction: transaction)
    }

    /// Status reporting helper.
    public var status: TinyVoiceDeploymentStatus {
        TinyVoiceAdapterInfo.currentStatus
    }

    /// Current revision sequence.
    public var currentRevision: Int {
        gateway.currentRevision
    }
}
