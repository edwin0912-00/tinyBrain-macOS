import Foundation

public enum BriefCategory: String, Codable, CaseIterable, Sendable {
    case decision, proposal, action, question
    public var title: String { switch self { case .decision: return "Рішення"; case .proposal: return "Пропозиції"; case .action: return "Наступні дії"; case .question: return "Відкриті питання" } }
    public var symbol: String { switch self { case .decision: return "checkmark.seal"; case .proposal: return "lightbulb"; case .action: return "checklist"; case .question: return "questionmark.bubble" } }
}
public enum BriefDecision: String, Codable, CaseIterable, Sendable {
    case agreed, proposed, rejected, deferred, unclear
    public var title: String { switch self { case .agreed: return "Погоджено в розмові"; case .proposed: return "Лише пропозиція"; case .rejected: return "Відхилено в розмові"; case .deferred: return "Відкладено"; case .unclear: return "Статус не встановлено" } }
}
public enum BriefReview: String, Codable, Sendable { case pending, confirmed, dismissed }
public struct BriefPoint: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var category: BriefCategory
    public var status: BriefDecision
    public var quote: String
    public var timecode: String?
    public var owner: String?
    public var due: String?
    public var origin: String
    public var review: BriefReview
    public init(id: String? = nil,text:String,category:BriefCategory,status:BriefDecision = .unclear,quote:String = "",timecode:String? = nil,owner:String? = nil,due:String? = nil,origin:String = "transcript",review:BriefReview = .pending) {
        self.id = id ?? MemoryRecord.digest(category.rawValue + "\n" + quote + "\n" + text)
        self.text=text; self.category=category; self.status=status; self.quote=quote; self.timecode=timecode; self.owner=owner; self.due=due; self.origin=origin; self.review=review
    }
}
public struct ProcessedBrief: Codable, Equatable, Sendable {
    public var sourceHash: String
    public var title: String
    public var summary: String
    public var points: [BriefPoint]
    public var model: String
    public var createdAt: Date
    public var isComplete: Bool
    public var processedChunks: Int
    public var totalChunks: Int
    public var note: String
    public var engineVersion:String?
    public init(sourceHash:String,title:String,summary:String,points:[BriefPoint] = [],model:String = "",createdAt:Date = Date(),isComplete:Bool = false,processedChunks:Int = 0,totalChunks:Int = 0,note:String = "") {
        self.sourceHash=sourceHash; self.title=title; self.summary=summary; self.points=points; self.model=model; self.createdAt=createdAt; self.isComplete=isComplete; self.processedChunks=processedChunks; self.totalChunks=totalChunks; self.note=note
        self.engineVersion = "2"
    }
    public func keepingReviewed(from previous:ProcessedBrief) -> ProcessedBrief {
        var result = self
        guard sourceHash == previous.sourceHash else { return result }
        let old = Dictionary(previous.points.map { ($0.id,$0) },uniquingKeysWith:{ first,_ in first })
        result.points = points.map { point in var p=point; p.review = old[p.id]?.review ?? .pending; return p }
        let currentIDs = Set(result.points.map(\.id))
        result.points += previous.points.filter { !currentIDs.contains($0.id) && ($0.review != .pending || $0.origin == "discussion") }
        return result
    }
}

public enum DiscussionContext {
    public static func build(question:String,title:String,brief:ProcessedBrief,history:[DiscussionMessage],evidence:String) -> String {
        let prior = history.suffix(5).map { "\($0.role): \($0.text.prefix(700))" }.joined(separator:"\n\n")
        let points = brief.points.filter { $0.review != .dismissed }.prefix(8).map { "\($0.category.rawValue)/\($0.status.rawValue)/\($0.origin): \($0.text.prefix(120))\nЦитата: \($0.quote.prefix(180))" }.joined(separator:"\n")
        return "Матеріал: \(title.prefix(120))\nAI-підсумок (чернетка): \(brief.summary.prefix(600))\nПункти:\n\(points)\nПервинні фрагменти:\n\(evidence.prefix(1800))\nПопереднє обговорення:\n\(prior.suffix(1500))\n\nПоточне запитання користувача (повністю):\n\(question)"
    }
}
public struct DiscussionMessage: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var role: String
    public var text: String
    public var createdAt: Date
    public init(id:String = UUID().uuidString,role:String,text:String,createdAt:Date = Date()) { self.id=id; self.role=role; self.text=text; self.createdAt=createdAt }
}
public struct RecordWorkspace: Codable, Equatable, Sendable {
    public var recordID: String
    public var sourceHash: String
    public var brief: ProcessedBrief
    public var messages: [DiscussionMessage]
    public init(recordID:String,sourceHash:String,brief:ProcessedBrief,messages:[DiscussionMessage] = []) { self.recordID=recordID; self.sourceHash=sourceHash; self.brief=brief; self.messages=messages }
}
