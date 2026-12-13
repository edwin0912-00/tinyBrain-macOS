import AppKit
import Foundation
import NaturalLanguage

/// Small, local completion blocks adapted from the pinned donors documented in
/// COMPONENTS-AUTOCOMPLETE.md.
///
/// AGPL-3.0 notice: `duplicatesTrailingText` is adapted from Cotabby's
/// `TrailingDuplicationFilter.swift`. Distribution of this file must satisfy
/// the AGPL-3.0 terms bundled by the application.
@MainActor
public final class CompletionBlocks {
    private enum DictionaryResult {
        case suggestion(CompletionSuggestion)
        case suppress
        case none
    }

    private var phrases: [String: [String: Int]] = [:]
    private let spellChecker = NSSpellChecker.shared

    public init() {
        spellChecker.automaticallyIdentifiesLanguages = true
    }

    public func rebuild(records: [MemoryRecord]) {
        phrases.removeAll(keepingCapacity: true)
        for record in records {
            let words = Self.words(record.body)
            guard words.count >= 4 else { continue }
            for index in 0...(words.count - 4) {
                let key = Self.phraseKey(Array(words[index...(index + 2)]))
                phrases[key, default: [:]][words[index + 3], default: 0] += 1
            }
        }
    }

    public func suggest(
        prefix: String,
        after: String,
        dictionary: [DictionaryEntry]
    ) -> CompletionSuggestion? {
        switch dictionaryResult(prefix: prefix, entries: dictionary) {
        case .suggestion(let suggestion):
            return Self.duplicatesTrailingText(suggestion.text, trailingText: after) ? nil : suggestion
        case .suppress:
            return nil
        case .none:
            break
        }

        let currentWord = Self.currentWord(in: prefix)
        if let correction = spellingCorrection(for: currentWord, context: prefix),
           !Self.duplicatesTrailingText(correction, trailingText: after) {
            return CompletionSuggestion(
                text: correction,
                origin: "spelling",
                replaceCharacters: currentWord.count
            )
        }

        if let completion = spellingCompletion(for: currentWord, context: prefix),
           !Self.duplicatesTrailingText(completion, trailingText: after) {
            return CompletionSuggestion(text: completion, origin: "spelling")
        }

        guard prefix.last?.isWhitespace == true,
              let continuation = phraseContinuation(after: prefix),
              !Self.duplicatesTrailingText(continuation, trailingText: after) else { return nil }
        return CompletionSuggestion(text: continuation, origin: "memory")
    }

    nonisolated public static func normalizeModelOutput(
        _ raw: String,
        prefix: String,
        after: String
    ) -> String? {
        var line = raw.replacingOccurrences(of: "\r", with: "")
        if let newline = line.firstIndex(of: "\n") {
            line = String(line[..<newline])
        }
        line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        if line.count >= 2,
           let first = line.first,
           let last = line.last,
           (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            line = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard !line.isEmpty,
              !["```", "# ", "- ", "* ", "> "].contains(where: line.hasPrefix),
              line.unicodeScalars.allSatisfy({
                  !CharacterSet.controlCharacters.contains($0) || $0 == "\t"
              }) else {
            return nil
        }

        var echoedPrefix = false
        if !prefix.isEmpty, line.hasPrefix(prefix) {
            line.removeFirst(prefix.count)
            line = line.trimmingCharacters(in: .whitespaces)
            echoedPrefix = true
        }

        let current = currentWord(in: prefix)
        if !current.isEmpty, !echoedPrefix {
            let candidate = line.first == " " ? String(line.dropFirst()) : line
            guard candidate.lowercased().hasPrefix(current.lowercased()) else { return nil }
            line = String(candidate.dropFirst(current.count))
        } else if prefix.last?.isWhitespace == true {
            line = line.trimmingCharacters(in: .whitespaces)
            // Local instruct models sometimes repeat the final words ("I will I will").
            // Remove a multi-word seam overlap while retaining punctuation and original casing.
            let previous = words(prefix).map { $0.lowercased() }
            let proposed = line.split(whereSeparator: \.isWhitespace)
            let maximum = min(8, min(previous.count, proposed.count))
            if maximum >= 2 {
                for length in stride(from: maximum, through: 2, by: -1) {
                    if Array(previous.suffix(length)) == proposed.prefix(length).map({ $0.lowercased() }) {
                        line = String(line[proposed[length-1].endIndex...]).trimmingCharacters(in:.whitespaces)
                        break
                    }
                }
            }
        }

        guard !line.isEmpty, !duplicatesTrailingText(line, trailingText: after) else { return nil }
        return line
    }

    /// Applies only explicit dictionary aliases to generated output. Matches are
    /// whole words or phrases, resolved longest-first, and read from the original
    /// text so a canonical replacement cannot trigger another alias.
    nonisolated public static func applyDictionary(
        _ text: String,
        entries: [DictionaryEntry]
    ) -> String {
        guard !text.isEmpty, !entries.isEmpty else { return text }

        func wholePhraseRanges(_ phrase: String) -> [NSRange] {
            let tokens = Self.words(phrase)
            guard !tokens.isEmpty else { return [] }
            let literal = tokens.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "\\s+")
            let pattern = "(?<![\\p{L}\\p{M}\\p{N}_])\(literal)(?![\\p{L}\\p{M}\\p{N}_])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return []
            }
            let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
            return regex.matches(in: text, range: fullRange).map(\.range)
        }

        // Canonical and tinyVoice keep terms are protected even if another entry
        // happens to list the same spelling as an alias.
        let protectedRanges = entries.flatMap { entry -> [NSRange] in
            let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            return term.isEmpty ? [] : wholePhraseRanges(term)
        }

        var matches: [(range: NSRange, term: String)] = []
        for entry in entries where entry.source != "tinyVoice keep" {
            let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            for rawAlias in entry.aliases {
                let alias = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !alias.isEmpty,
                      alias.caseInsensitiveCompare(term) != .orderedSame else { continue }
                for range in wholePhraseRanges(alias) where !protectedRanges.contains(where: {
                    NSIntersectionRange($0, range).length > 0
                }) {
                    matches.append((range: range, term: term))
                }
            }
        }
        guard !matches.isEmpty else { return text }

        matches.sort {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            if $0.range.length != $1.range.length { return $0.range.length > $1.range.length }
            return $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending
        }

        let source = text as NSString
        var output = ""
        var cursor = 0
        var index = 0
        while index < matches.count {
            let range = matches[index].range
            if range.location < cursor {
                index += 1
                continue
            }

            let start = range.location
            let end = start + range.length
            output += source.substring(with: NSRange(location: cursor, length: start - cursor))

            var canonicalTerms: [String] = []
            while index < matches.count,
                  matches[index].range.location == range.location,
                  matches[index].range.length == range.length {
                let term = matches[index].term
                if !canonicalTerms.contains(where: { $0.caseInsensitiveCompare(term) == .orderedSame }) {
                    canonicalTerms.append(term)
                }
                index += 1
            }
            if canonicalTerms.count == 1, let canonical = canonicalTerms.first {
                output += canonical
            } else {
                // An ambiguous longest match shields shorter aliases inside it.
                output += source.substring(with: range)
            }
            cursor = end
        }
        output += source.substring(from: cursor)
        return output
    }

    /// KeyType's ICU word-boundary behavior: Tab accepts leading whitespace and
    /// one word; sentence punctuation remains a separate acceptance unit.
    nonisolated public static func nextWord(_ text: String) -> (head: String, rest: String) {
        guard !text.isEmpty else { return ("", "") }
        let punctuation: Set<Character> = [
            ".", ",", ";", ":", "!", "?", "。", "，", "、", "；", "：", "！", "？"
        ]

        if let first = text.firstIndex(where: { !$0.isWhitespace }), punctuation.contains(text[first]) {
            var end = first
            while end < text.endIndex, punctuation.contains(text[end]) {
                end = text.index(after: end)
            }
            return (String(text[..<end]), String(text[end...]))
        }

        var wordEnd: String.Index?
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords]) {
            _, range, _, stop in
            wordEnd = range.upperBound
            stop = true
        }
        guard let wordEnd else { return (text, "") }
        return (String(text[..<wordEnd]), String(text[wordEnd...]))
    }

    /// Pretype's keyboard-unicode chunking, with a non-positive-size guard and
    /// a two-unit exception so a size of one still cannot split an emoji pair.
    nonisolated public static func utf16Chunks(
        _ utf16: [UniChar],
        chunkSize: Int = 16
    ) -> [[UniChar]] {
        let size = max(1, chunkSize)
        var chunks: [[UniChar]] = []
        var index = 0
        while index < utf16.count {
            var end = min(index + size, utf16.count)
            if end < utf16.count, (0xD800...0xDBFF).contains(utf16[end - 1]) {
                end = end - 1 == index ? min(index + 2, utf16.count) : end - 1
            }
            chunks.append(Array(utf16[index..<end]))
            index = end
        }
        return chunks
    }

    private func dictionaryResult(
        prefix: String,
        entries: [DictionaryEntry]
    ) -> DictionaryResult {
        if entries.contains(where: {
            !$0.term.isEmpty && Self.hasTokenSuffix(prefix, suffix: $0.term)
        }) {
            return .suppress
        }

        let aliasMatches = entries.flatMap { entry in
            entry.aliases.compactMap { alias -> (DictionaryEntry, String)? in
                guard !alias.isEmpty, Self.hasTokenSuffix(prefix, suffix: alias),
                      alias.caseInsensitiveCompare(entry.term) != .orderedSame else { return nil }
                return (entry, alias)
            }
        }
        if !aliasMatches.isEmpty {
            let canonicalKeys = Set(aliasMatches.map { $0.0.term.lowercased() })
            guard canonicalKeys.count == 1,
                  let match = aliasMatches.max(by: { $0.1.count < $1.1.count }) else {
                return .suppress
            }
            return .suggestion(CompletionSuggestion(
                text: match.0.term,
                origin: "dictionary",
                replaceCharacters: match.1.count
            ))
        }

        let current = Self.currentWord(in: prefix)
        if !current.isEmpty {
            let folded = current.lowercased()
            if let entry = entries.first(where: {
                $0.term.lowercased().hasPrefix(folded) && $0.term.lowercased() != folded
            }) {
                return .suggestion(CompletionSuggestion(
                    text: String(entry.term.dropFirst(current.count)),
                    origin: "dictionary"
                ))
            }
        }
        return .none
    }

    private func spellingCorrection(for word: String, context: String) -> String? {
        guard word.count >= 3, word.allSatisfy(\.isLetter) else { return nil }
        let language = spellingLanguage(for: context)
        let range = NSRange(location: 0, length: (word as NSString).length)
        guard spellChecker.checkSpelling(
            of: word,
            startingAt: 0,
            language: language,
            wrap: false,
            inSpellDocumentWithTag: 1,
            wordCount: nil
        ).location != NSNotFound else { return nil }

        let candidate = spellChecker.correction(
            forWordRange: range,
            in: word,
            language: language,
            inSpellDocumentWithTag: 1
        ) ?? spellChecker.guesses(
            forWordRange: range,
            in: word,
            language: language,
            inSpellDocumentWithTag: 1
        )?.first
        guard let candidate,
              candidate.caseInsensitiveCompare(word) != .orderedSame,
              spellChecker.checkSpelling(
                of: candidate,
                startingAt: 0,
                language: language,
                wrap: false,
                inSpellDocumentWithTag: 1,
                wordCount: nil
              ).location == NSNotFound else { return nil }
        return candidate
    }

    private func spellingCompletion(for word: String, context: String) -> String? {
        guard word.count >= 2, word.allSatisfy(\.isLetter) else { return nil }
        let range = NSRange(location: 0, length: (word as NSString).length)
        let folded = word.lowercased()
        return spellChecker.completions(
            forPartialWordRange: range,
            in: word,
            language: spellingLanguage(for: context),
            inSpellDocumentWithTag: 1
        )?.first(where: {
            $0.count > word.count && $0.lowercased().hasPrefix(folded)
        }).map { String($0.dropFirst(word.count)) }
    }

    private func spellingLanguage(for text: String) -> String {
        let recent = String(text.suffix(200)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard recent.count >= 4 else { return spellChecker.language() }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(recent)
        guard let code = recognizer.dominantLanguage?.rawValue else { return spellChecker.language() }
        return spellChecker.availableLanguages.first(where: { $0.hasPrefix(code) }) ?? spellChecker.language()
    }

    private func phraseContinuation(after input: String) -> String? {
        var recent = Self.words(input)
        guard recent.count >= 3 else { return nil }
        recent = Array(recent.suffix(3))
        var output: [String] = []
        while output.count < 6 {
            let key = Self.phraseKey(recent)
            guard let candidates = phrases[key],
                  let best = candidates.sorted(by: {
                      $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
                  }).first,
                  best.value >= 2 else { break }
            output.append(best.key)
            recent = Array(recent.dropFirst()) + [best.key]
        }
        return output.isEmpty ? nil : output.joined(separator: " ")
    }

    nonisolated public static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    nonisolated public static func phraseKey(_ words: [String]) -> String {
        words.map { $0.lowercased() }.joined(separator: " ")
    }

    nonisolated public static func currentWord(in text: String) -> String {
        String(text.reversed().prefix(while: {
            $0.isLetter || $0.isNumber || $0 == "'" || $0 == "’" || $0 == "-"
        }).reversed())
    }

    nonisolated public static func hasTokenSuffix(_ text: String, suffix: String) -> Bool {
        guard text.lowercased().hasSuffix(suffix.lowercased()) else { return false }
        let start = text.index(text.endIndex, offsetBy: -suffix.count)
        guard start > text.startIndex else { return true }
        let preceding = text[text.index(before: start)]
        return !preceding.isLetter && !preceding.isNumber
    }

    // Adapted from Cotabby's AGPL-3.0-only TrailingDuplicationFilter.swift.
    nonisolated public static func duplicatesTrailingText(_ completion: String, trailingText: String) -> Bool {
        let foldedCompletion = foldForDuplication(completion)
        let foldedTrailing = foldForDuplication(trailingText)
        guard foldedCompletion.count >= 3, !foldedTrailing.isEmpty else { return false }
        if foldedTrailing.hasPrefix(foldedCompletion) { return true }
        if foldedCompletion.hasPrefix(foldedTrailing), foldedTrailing.count >= 3 { return true }
        let overlap = zip(foldedCompletion, foldedTrailing).prefix(while: ==).count
        return overlap >= max(3, foldedCompletion.count / 2)
    }

    nonisolated public static func foldForDuplication(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains))
    }
}
