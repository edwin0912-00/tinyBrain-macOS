import Foundation

public struct MemoryEvidencePacket: Sendable {
    public struct Source: Codable, Sendable {
        public let number: Int
        public let title: String
        public let excerpt: String
    }

    public let question: String
    public let sources: [Source]
    public let byteCount: Int
    public let providerPrompt: String

    public init(question: String, sources hits: [SearchHit]) throws {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, question.count <= 500, !hits.isEmpty, hits.count <= 6 else {
            throw BrainError.input("Питання або набір джерел виходить за межі запиту до пам’яті.")
        }
        let sources = try hits.enumerated().map { index, hit -> Source in
            let excerpt = hit.excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !excerpt.isEmpty else { throw BrainError.input("Порожній уривок не можна передати моделі.") }
            return Source(
                number: index + 1,
                title: String(hit.record.title.prefix(180)),
                excerpt: String(excerpt.prefix(800))
            )
        }
        struct Payload: Encodable { let question: String; let sources: [Source] }
        let data = try JSONEncoder().encode(Payload(question: question, sources: sources))
        guard data.count <= 32 * 1024 else {
            throw BrainError.input("Пакет доказів завеликий для одного запиту до моделі.")
        }
        self.question = question
        self.sources = sources
        self.byteCount = data.count
        self.providerPrompt = String(decoding: data, as: UTF8.self)
    }
}
