import Foundation

// MARK: - Local IPC Wire Message Contract (Point 7 & 8)

public enum LocalIPCWireProtocol {
    public static let version = 1
}

public enum LocalIPCWireMessage: Codable, Equatable, Sendable {
    // Handshake & Version Negotiation
    case handshake(version: Int, clientID: String)
    case handshakeAck(version: Int, status: String)

    // Streaming ASR events
    case sessionBegin(sessionID: String, generation: Int)
    case liveSegment(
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
    )
    case retractSegment(segmentID: String, generation: Int)
    case sessionStop(generation: Int)

    // Opaque, versioned application payloads. The byte transport deliberately
    // does not know either app's knowledge schema, so this file can be shared
    // unchanged with tinyVoice.
    case submitEnvelope(envelopeID: String, payload: Data)
    case envelopeAck(envelopeID: String, payload: Data)

    // Ping / Pong
    case ping(nonce: String)
    case pong(nonce: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case version, clientID, status
        case sessionID, generation
        case segmentID, meetingID, speakerID, startMs, endMs, text, isPartial, lane, chunkIndex
        case envelopeID, payload
        case nonce
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "handshake":
            let v = try container.decode(Int.self, forKey: .version)
            let c = try container.decode(String.self, forKey: .clientID)
            self = .handshake(version: v, clientID: c)
        case "handshakeAck":
            let v = try container.decode(Int.self, forKey: .version)
            let s = try container.decode(String.self, forKey: .status)
            self = .handshakeAck(version: v, status: s)
        case "sessionBegin":
            let s = try container.decode(String.self, forKey: .sessionID)
            let g = try container.decode(Int.self, forKey: .generation)
            self = .sessionBegin(sessionID: s, generation: g)
        case "liveSegment":
            let segID = try container.decode(String.self, forKey: .segmentID)
            let meetID = try container.decode(String.self, forKey: .meetingID)
            let spkID = try container.decode(String.self, forKey: .speakerID)
            let start = try container.decode(Int.self, forKey: .startMs)
            let end = try container.decode(Int.self, forKey: .endMs)
            let txt = try container.decode(String.self, forKey: .text)
            let partial = try container.decode(Bool.self, forKey: .isPartial)
            let lane = try container.decode(String.self, forKey: .lane)
            let chunk = try container.decode(Int.self, forKey: .chunkIndex)
            let gen = try container.decode(Int.self, forKey: .generation)
            self = .liveSegment(
                segmentID: segID,
                meetingID: meetID,
                speakerID: spkID,
                startMs: start,
                endMs: end,
                text: txt,
                isPartial: partial,
                lane: lane,
                chunkIndex: chunk,
                generation: gen
            )
        case "retractSegment":
            let segID = try container.decode(String.self, forKey: .segmentID)
            let gen = try container.decode(Int.self, forKey: .generation)
            self = .retractSegment(segmentID: segID, generation: gen)
        case "sessionStop":
            let gen = try container.decode(Int.self, forKey: .generation)
            self = .sessionStop(generation: gen)
        case "submitEnvelope":
            let envID = try container.decode(String.self, forKey: .envelopeID)
            let payload = try container.decode(Data.self, forKey: .payload)
            self = .submitEnvelope(envelopeID: envID, payload: payload)
        case "envelopeAck":
            let envID = try container.decode(String.self, forKey: .envelopeID)
            let payload = try container.decode(Data.self, forKey: .payload)
            self = .envelopeAck(envelopeID: envID, payload: payload)
        case "ping":
            let n = try container.decode(String.self, forKey: .nonce)
            self = .ping(nonce: n)
        case "pong":
            let n = try container.decode(String.self, forKey: .nonce)
            self = .pong(nonce: n)
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: container.codingPath,
                debugDescription: "Unknown message type: \(type)"
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .handshake(let v, let c):
            try container.encode("handshake", forKey: .type)
            try container.encode(v, forKey: .version)
            try container.encode(c, forKey: .clientID)
        case .handshakeAck(let v, let s):
            try container.encode("handshakeAck", forKey: .type)
            try container.encode(v, forKey: .version)
            try container.encode(s, forKey: .status)
        case .sessionBegin(let s, let g):
            try container.encode("sessionBegin", forKey: .type)
            try container.encode(s, forKey: .sessionID)
            try container.encode(g, forKey: .generation)
        case .liveSegment(let segID, let meetID, let spkID, let start, let end, let txt, let partial, let lane, let chunk, let gen):
            try container.encode("liveSegment", forKey: .type)
            try container.encode(segID, forKey: .segmentID)
            try container.encode(meetID, forKey: .meetingID)
            try container.encode(spkID, forKey: .speakerID)
            try container.encode(start, forKey: .startMs)
            try container.encode(end, forKey: .endMs)
            try container.encode(txt, forKey: .text)
            try container.encode(partial, forKey: .isPartial)
            try container.encode(lane, forKey: .lane)
            try container.encode(chunk, forKey: .chunkIndex)
            try container.encode(gen, forKey: .generation)
        case .retractSegment(let segID, let gen):
            try container.encode("retractSegment", forKey: .type)
            try container.encode(segID, forKey: .segmentID)
            try container.encode(gen, forKey: .generation)
        case .sessionStop(let gen):
            try container.encode("sessionStop", forKey: .type)
            try container.encode(gen, forKey: .generation)
        case .submitEnvelope(let envID, let payload):
            try container.encode("submitEnvelope", forKey: .type)
            try container.encode(envID, forKey: .envelopeID)
            try container.encode(payload, forKey: .payload)
        case .envelopeAck(let envID, let payload):
            try container.encode("envelopeAck", forKey: .type)
            try container.encode(envID, forKey: .envelopeID)
            try container.encode(payload, forKey: .payload)
        case .ping(let n):
            try container.encode("ping", forKey: .type)
            try container.encode(n, forKey: .nonce)
        case .pong(let n):
            try container.encode("pong", forKey: .type)
            try container.encode(n, forKey: .nonce)
        }
    }
}

// MARK: - Wire Message Serialization Extensions

extension LocalIPCWireMessage {
    public static func encodeToData(_ message: LocalIPCWireMessage) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(message)
    }

    public static func decodeFromData(_ data: Data) throws -> LocalIPCWireMessage {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(LocalIPCWireMessage.self, from: data)
    }
}

// MARK: - Typed LocalIPCConnection Helpers

extension LocalIPCConnection {
    public func send(message: LocalIPCWireMessage, timeout: TimeInterval = LocalIPCTransportLimits.defaultIODeadlineSeconds) throws {
        let data = try LocalIPCWireMessage.encodeToData(message)
        try send(raw: data, timeout: timeout)
    }

    public func readNextMessages(timeout: TimeInterval = LocalIPCTransportLimits.defaultIODeadlineSeconds,
                                 allowIdleTimeout: Bool = false) throws -> [LocalIPCWireMessage] {
        let frames = try readNextFrames(timeout: timeout, allowIdleTimeout: allowIdleTimeout)
        return try frames.map { try LocalIPCWireMessage.decodeFromData($0) }
    }
}
