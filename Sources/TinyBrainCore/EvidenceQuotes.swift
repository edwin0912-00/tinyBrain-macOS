import Foundation

public enum EvidenceQuotes {
    public static func draftAnswer(_ json: String, sources: [SearchHit]) -> String? {
        guard !validate(json, sources: sources).isEmpty,
              let data = jsonData(json),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answer = root["answer"] as? String else { return nil }
        let value = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : String(value.prefix(2_500))
    }

    /// AI chooses passages; only substrings verified against actual sources survive.
    public static func validate(_ json:String, sources:[SearchHit]) -> [String] {
        guard let data = jsonData(json), let root = try? JSONSerialization.jsonObject(with:data) as? [String:Any], let items = root["items"] as? [[String:Any]] else { return [] }
        var seen = Set<String>()
        return items.prefix(8).compactMap { item in
            guard let index = item["source"] as? Int, index >= 1, index <= sources.count, let quote = item["quote"] as? String, quote.count >= 8, quote.count <= 1200, sources[index-1].record.evidenceText.contains(quote), seen.insert("\(index)\n\(quote)").inserted else { return nil }
            return "[\(index)] \(quote)"
        }
    }

    private static func jsonData(_ text: String) -> Data? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed.data(using: .utf8) }
        let lines = trimmed.components(separatedBy: "\n")
        guard lines.count >= 3,
              ["```", "```json"].contains(lines[0].lowercased()),
              lines.last == "```" else { return nil }
        return lines.dropFirst().dropLast().joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8)
    }
}
