import Foundation
import CryptoKit

public enum MemoryKind: String, Codable, CaseIterable, Sendable {
    case dictation, meeting, note
    public var title: String { switch self { case .dictation: return "Диктовка"; case .meeting: return "Зустріч"; case .note: return "Нотатка" } }
    public var symbol: String { switch self { case .dictation: return "waveform"; case .meeting: return "person.2"; case .note: return "doc.text" } }
}

public struct MemoryRecord: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var body: String
    public var kind: MemoryKind
    public var sourcePath: String
    public var sourceID: String
    public var createdAt: Date
    public var updatedAt: Date
    public init(id: String? = nil, title: String, body: String, kind: MemoryKind, sourcePath: String, sourceID: String, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id ?? Self.digest(sourcePath + "\n" + sourceID)
        self.title = title; self.body = body; self.kind = kind; self.sourcePath = sourcePath; self.sourceID = sourceID
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }
    public static func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    public var evidenceText: String {
        guard sourcePath.hasSuffix("segments.jsonl") || sourcePath.hasSuffix("transcript.jsonl") else { return body }
        for marker in ["\nПохідний підсумок:","\nDerived summary (not source transcript):"] {
            if let split = body.range(of:marker) { return String(body[..<split.lowerBound]) }
        }
        return body
    }
}

public struct DictionaryEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var term: String
    public var aliases: [String]
    public var meaning: String
    public var source: String
    public init(id: String = UUID().uuidString, term: String, aliases: [String] = [], meaning: String = "", source: String = "tinyBrain") {
        self.id = id; self.term = term; self.aliases = aliases; self.meaning = meaning; self.source = source
    }
}

public struct ImportBatch: Sendable {
    public var records: [MemoryRecord]
    public var dictionary: [DictionaryEntry]
    public var issues: [String]
    /// Successful whole-file imports may reconcile removed items. tinyVoice's expiring
    /// dictation log deliberately does not use this: tinyBrain is its longer-lived archive.
    public var replacements: [String: Set<String>] = [:]
    public init(records: [MemoryRecord] = [], dictionary: [DictionaryEntry] = [], issues: [String] = []) {
        self.records = records; self.dictionary = dictionary; self.issues = issues
    }
}

public struct ImportStats: Sendable {
    public var inserted = 0
    public var updated = 0
    public var unchanged = 0
    public var dictionary = 0
    public init() {}
}

public struct SearchHit: Identifiable, Sendable {
    public var record: MemoryRecord
    public var excerpt: String
    public var id: String { record.id }
    public init(record: MemoryRecord, excerpt: String) { self.record = record; self.excerpt = excerpt }
}

public struct CompletionSuggestion: Equatable, Sendable {
    public var text: String
    public var origin: String
    public var replaceCharacters: Int
    public init(text: String, origin: String, replaceCharacters: Int = 0) {
        self.text = text; self.origin = origin; self.replaceCharacters = replaceCharacters
    }
}
