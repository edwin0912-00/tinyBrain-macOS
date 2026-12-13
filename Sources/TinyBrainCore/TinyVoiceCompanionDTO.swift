import Foundation

// MARK: - Wire DTOs (Schema v1) - Standalone Foundation Only

public enum TinyBrainWireSchema {
    public static let version: Int = 1
    public static let maximumPayloadBytes: Int = 4 * 1024 * 1024
    public static let maximumBatchSize: Int = 250
    public static let maximumTextLength: Int = 32_768
    public static let maximumCitations: Int = 100
}

public struct TinyBrainWireProposeClaim: Codable, Equatable, Sendable {
    public let claimID: String
    public let text: String
    public let meetingID: String?
    public let segmentIDs: [String]
    public let chunkIDs: [String]
    public let speakerID: String?
    public let personID: String?
    public let confidence: Double?

    public init(
        claimID: String,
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

public struct TinyBrainWireConfirmClaim: Codable, Equatable, Sendable {
    public let claimID: String
    public let timestamp: Date

    public init(claimID: String, timestamp: Date = Date()) {
        self.claimID = claimID
        self.timestamp = timestamp
    }
}

public struct TinyBrainWireRejectClaim: Codable, Equatable, Sendable {
    public let claimID: String
    public let timestamp: Date

    public init(claimID: String, timestamp: Date = Date()) {
        self.claimID = claimID
        self.timestamp = timestamp
    }
}

public struct TinyBrainWireSupersedeClaim: Codable, Equatable, Sendable {
    public let oldClaimID: String
    public let newClaimID: String
    public let newText: String
    public let segmentIDs: [String]?
    public let chunkIDs: [String]?
    public let confidence: Double?
    public let timestamp: Date

    public init(
        oldClaimID: String,
        newClaimID: String,
        newText: String,
        segmentIDs: [String]? = nil,
        chunkIDs: [String]? = nil,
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

public struct TinyBrainWireDeleteClaim: Codable, Equatable, Sendable {
    public let claimID: String
    public init(claimID: String) { self.claimID = claimID }
}

public struct TinyBrainWireUpsertTask: Codable, Equatable, Sendable {
    public let taskID: String
    public let text: String
    public let ownerPersonID: String?
    public let status: String // "open", "done", "dropped"
    public let dueAt: Date?
    public let sourceClaimID: String?
    public let sourceSegmentIDs: [String]
    public let createdAt: Date

    public init(
        taskID: String,
        text: String,
        ownerPersonID: String? = nil,
        status: String = "open",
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

public struct TinyBrainWireUpdateTaskStatus: Codable, Equatable, Sendable {
    public let taskID: String
    public let newStatus: String // "open", "done", "dropped"

    public init(taskID: String, newStatus: String) {
        self.taskID = taskID
        self.newStatus = newStatus
    }
}

public struct TinyBrainWireDeleteTask: Codable, Equatable, Sendable {
    public let taskID: String
    public init(taskID: String) { self.taskID = taskID }
}

public struct TinyBrainWireDictionaryEntry: Codable, Equatable, Sendable {
    public let term: String
    public let aliases: [String]
    public let keep: Bool

    public init(term: String, aliases: [String] = [], keep: Bool = false) {
        self.term = term
        self.aliases = aliases
        self.keep = keep
    }
}

public struct TinyBrainWireSyncDictionary: Codable, Equatable, Sendable {
    public let entries: [TinyBrainWireDictionaryEntry]
    public let expectedBaseRevision: Int?

    public init(entries: [TinyBrainWireDictionaryEntry], expectedBaseRevision: Int? = nil) {
        self.entries = entries
        self.expectedBaseRevision = expectedBaseRevision
    }
}

public enum TinyBrainWireMutation: Codable, Equatable, Sendable {
    case proposeClaim(TinyBrainWireProposeClaim)
    case confirmClaim(TinyBrainWireConfirmClaim)
    case rejectClaim(TinyBrainWireRejectClaim)
    case supersedeClaim(TinyBrainWireSupersedeClaim)
    case deleteClaim(TinyBrainWireDeleteClaim)
    case upsertTask(TinyBrainWireUpsertTask)
    case updateTaskStatus(TinyBrainWireUpdateTaskStatus)
    case deleteTask(TinyBrainWireDeleteTask)
    case syncDictionary(TinyBrainWireSyncDictionary)
}

public struct TinyBrainWireTransaction: Codable, Equatable, Sendable {
    public let id: String
    public let idempotencyKey: String
    public let clientRevision: Int
    public let expectedBaseRevision: Int?
    public let timestamp: Date
    public let mutation: TinyBrainWireMutation

    public init(
        id: String = UUID().uuidString,
        idempotencyKey: String,
        clientRevision: Int = 1,
        expectedBaseRevision: Int? = nil,
        timestamp: Date = Date(),
        mutation: TinyBrainWireMutation
    ) {
        self.id = id
        self.idempotencyKey = idempotencyKey
        self.clientRevision = clientRevision
        self.expectedBaseRevision = expectedBaseRevision
        self.timestamp = timestamp
        self.mutation = mutation
    }
}

public struct TinyBrainWireEnvelope: Codable, Equatable, Sendable {
    public let envelopeID: String
    public let schemaVersion: Int
    public let originApp: String
    public let createdAt: Date
    public let transactions: [TinyBrainWireTransaction]

    public init(
        envelopeID: String = UUID().uuidString,
        schemaVersion: Int = TinyBrainWireSchema.version,
        originApp: String = "tinyBrain",
        createdAt: Date = Date(),
        transactions: [TinyBrainWireTransaction]
    ) {
        self.envelopeID = envelopeID
        self.schemaVersion = schemaVersion
        self.originApp = originApp
        self.createdAt = createdAt
        self.transactions = transactions
    }
}

public enum TinyBrainAckStatus: String, Codable, Equatable, Sendable {
    case applied
    case idempotentDuplicate
    case conflictRejected
    case validationRejected
    case revoked
}

public struct TinyBrainSupersededPair: Codable, Equatable, Sendable {
    public let oldClaimID: String
    public let newClaimID: String

    public init(oldClaimID: String, newClaimID: String) {
        self.oldClaimID = oldClaimID
        self.newClaimID = newClaimID
    }
}

public struct TinyBrainWireAck: Codable, Equatable, Sendable {
    public let transactionID: String
    public let idempotencyKey: String
    public let status: TinyBrainAckStatus
    public let appliedRevision: Int
    public let timestamp: Date
    public let affectedRecordIDs: [String]
    public let detail: String?
    public let supersededPair: TinyBrainSupersededPair?

    public init(
        transactionID: String,
        idempotencyKey: String,
        status: TinyBrainAckStatus,
        appliedRevision: Int,
        timestamp: Date = Date(),
        affectedRecordIDs: [String] = [],
        detail: String? = nil,
        supersededPair: TinyBrainSupersededPair? = nil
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

public struct TinyBrainWireAckEnvelope: Codable, Equatable, Sendable {
    public let envelopeID: String
    public let schemaVersion: Int
    public let createdAt: Date
    public let acks: [TinyBrainWireAck]

    public init(
        envelopeID: String = UUID().uuidString,
        schemaVersion: Int = TinyBrainWireSchema.version,
        createdAt: Date = Date(),
        acks: [TinyBrainWireAck]
    ) {
        self.envelopeID = envelopeID
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.acks = acks
    }
}

// MARK: - Live Speech Wire DTOs

public struct TinyBrainLiveSegmentDTO: Codable, Equatable, Sendable {
    public let segmentID: String
    public let meetingID: String
    public let speakerID: String
    public let startMs: Int
    public let endMs: Int
    public let text: String
    public let isPartial: Bool
    public let lane: String
    public let chunkIndex: Int
    public let generation: Int

    public init(
        segmentID: String,
        meetingID: String,
        speakerID: String,
        startMs: Int,
        endMs: Int,
        text: String,
        isPartial: Bool,
        lane: String,
        chunkIndex: Int,
        generation: Int
    ) {
        self.segmentID = segmentID
        self.meetingID = meetingID
        self.speakerID = speakerID
        self.startMs = startMs
        self.endMs = endMs
        self.text = text
        self.isPartial = isPartial
        self.lane = lane
        self.chunkIndex = chunkIndex
        self.generation = generation
    }
}

public enum TinyBrainLiveEventDTO: Codable, Equatable, Sendable {
    case sessionDidBegin(sessionID: String, generation: Int, startedAt: Date)
    case livePartial(segment: TinyBrainLiveSegmentDTO)
    case sessionDidStop(sessionID: String, generation: Int, stoppedAt: Date)
}
