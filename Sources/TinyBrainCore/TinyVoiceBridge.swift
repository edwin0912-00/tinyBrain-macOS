import AppKit
import Foundation

public enum TinyVoiceBridge {
    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    // Fresh installations have no legacy symlinks. Discover files without migrating them.
    static func locations(in support: URL) -> (root: URL, glossary: URL) {
        let current = support.appendingPathComponent("tinyVoice", isDirectory: true)
        let legacy = support.appendingPathComponent("AED Whisper", isDirectory: true)
        let glossary = current.appendingPathComponent("Glossary/glossary.json")
        let oldGlossary = support.appendingPathComponent("WhisperType/glossary.json")
        let manager = FileManager.default
        var directory: ObjCBool = false
        let modern = manager.fileExists(atPath: current.path, isDirectory: &directory) && directory.boolValue
        let useCurrent = modern && (manager.fileExists(atPath: glossary.path)
            || !manager.fileExists(atPath: oldGlossary.path))
        return (modern ? current : legacy, useCurrent ? glossary : oldGlossary)
    }

    public static var defaultRoot: URL { locations(in: support).root }
    public static var defaultGlossary: URL { locations(in: support).glossary }

    public static func load(
        root: URL = defaultRoot,
        glossaryURL: URL = defaultGlossary
    ) -> ImportBatch {
        var batch = ImportBatch()
        loadDictations(at: root.appendingPathComponent("transcripts.jsonl"), into: &batch)
        loadMeetings(at: root.appendingPathComponent("Meetings", isDirectory: true), into: &batch)
        loadInsights(at: root.appendingPathComponent("Insights", isDirectory: true), into: &batch)

        if FileManager.default.fileExists(atPath: glossaryURL.path) {
            do { batch.dictionary = try glossary(at: glossaryURL) }
            catch { batch.issues.append("glossary.json: \(error.localizedDescription)") }
        }
        return batch
    }

    public static func glossary(at url: URL = defaultGlossary) throws -> [DictionaryEntry] {
        let (_, terms, aliases, keep) = try glossaryObject(from: readGlossaryData(at: url))
        var names: [String] = []
        var seen: Set<String> = []
        for name in terms + aliases.values.sorted() {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = folded(trimmed)
            if !trimmed.isEmpty, seen.insert(key).inserted { names.append(trimmed) }
        }
        var entries = names.map { name in
            DictionaryEntry(
                id: MemoryRecord.digest("tinyVoice glossary\n\(folded(name))"),
                term: name,
                aliases: aliases.compactMap { folded($0.value) == folded(name) ? $0.key : nil }.sorted(),
                source: "tinyVoice"
            )
        }
        let known = Set(names.map(folded))
        entries += keep.compactMap { word in
            let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !known.contains(folded(trimmed)) else { return nil }
            return DictionaryEntry(
                id: MemoryRecord.digest("tinyVoice keep\n\(folded(trimmed))"),
                term: trimmed,
                source: "tinyVoice keep"
            )
        }
        return entries
    }

    public static func mergeGlossary(
        _ entries: [DictionaryEntry],
        at url: URL = defaultGlossary
    ) throws -> URL {
        guard !isTinyVoiceRunning() else {
            throw BrainError.input("tinyVoice зараз працює. Закрийте tinyVoice, застосуйте зміни словника, а потім запустіть застосунок знову.")
        }

        let before = try readGlossaryData(at: url)
        let after = try mergedGlossaryData(entries, originalData: before)
        guard try readGlossaryData(at: url) == before else {
            throw BrainError.input("Словник tinyVoice змінився під час підготовки. Перезавантажте його та повторіть спробу.")
        }

        let backup = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).backup-\(UUID().uuidString)")
        do { try before.write(to: backup, options: .atomic) }
        catch { throw BrainError.storage("Не вдалося створити резервну копію словника.") }
        if after != before {
            do { try after.write(to: url, options: .atomic) }
            catch { throw BrainError.storage("Не вдалося записати словник. Резервна копія: \(backup.path).") }
            guard try readGlossaryData(at: url) == after else {
                throw BrainError.storage("Не вдалося перевірити запис словника. Оригінал збережено тут: \(backup.path).")
            }
        }
        return backup
    }

    public static func isTinyVoiceRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.aed.whisper"
                || $0.localizedName?.caseInsensitiveCompare("tinyVoice") == .orderedSame
        }
    }

    static func mergedGlossaryData(
        _ entries: [DictionaryEntry],
        originalData: Data
    ) throws -> Data {
        var (object, terms, aliases, keep) = try glossaryObject(from: originalData)
        var termKeys = Set(terms.map(folded))
        var keepKeys = Set(keep.map(folded))

        for entry in entries {
            let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { throw BrainError.input("Термін словника не може бути порожнім.") }
            if entry.source == "tinyVoice keep" {
                if keepKeys.insert(folded(term)).inserted { keep.append(term) }
                continue
            }
            if termKeys.insert(folded(term)).inserted { terms.append(term) }

            for rawAlias in entry.aliases {
                let alias = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !alias.isEmpty, folded(alias) != folded(term) else { continue }
                if let current = aliases.first(where: { folded($0.key) == folded(alias) }) {
                    guard folded(current.value) == folded(term) else {
                        throw BrainError.input("Аліас «\(rawAlias)» уже вказує на «\(current.value)».")
                    }
                } else {
                    aliases[alias] = term
                }
            }
        }

        object["terms"] = terms
        object["aliases"] = aliases
        object["keep"] = keep
        guard JSONSerialization.isValidJSONObject(object) else {
            throw BrainError.input("Об’єднаний словник tinyVoice не є коректним JSON.")
        }
        do {
            return try JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            ) + Data("\n".utf8)
        } catch {
            throw BrainError.input("Не вдалося закодувати об’єднаний словник tinyVoice.")
        }
    }

    private static func loadDictations(at url: URL, into batch: inout ImportBatch) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let decoder = JSONDecoder() // Date's default strategy is seconds since 2001-01-01.
        let entries: [DictationRow] = jsonLines(at: url, decoder: decoder, issues: &batch.issues)
        batch.records += entries.map { entry in
            let sourceID = String(entry.date.timeIntervalSinceReferenceDate.bitPattern, radix: 16)
                + "-" + MemoryRecord.digest(entry.raw)
            let text = entry.corrected
            return MemoryRecord(
                title: dictationTitle(text),
                body: text,
                kind: .dictation,
                sourcePath: url.path,
                sourceID: sourceID,
                createdAt: entry.date,
                updatedAt: entry.date
            )
        }
    }

    private static func loadMeetings(at root: URL, into batch: inout ImportBatch) {
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        let fileManager = FileManager.default
        let directories: [URL]
        do {
            directories = try fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ).filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch {
            batch.issues.append("Не вдалося прочитати папку зустрічей.")
            return
        }

        var activeCount = 0
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for directory in directories {
            let manifestURL = directory.appendingPathComponent("manifest.json")
            let manifest: MeetingManifest
            do { manifest = try decoder.decode(MeetingManifest.self, from: Data(contentsOf: manifestURL)) }
            catch {
                batch.issues.append("\(directory.lastPathComponent)/manifest.json: файл пошкоджений або недоступний для читання")
                continue
            }
            guard manifest.session.endedAt != nil else { activeCount += 1; continue }

            let segmentsURL = directory.appendingPathComponent("segments.jsonl")
            let legacyURL = directory.appendingPathComponent("transcript.jsonl")
            let summaryURL = directory.appendingPathComponent("summary.md")
            let hasSegments = nonemptyFile(segmentsURL)
            var utterances: [Utterance] = []
            let sourceURL: URL

            if hasSegments {
                let segments: [MeetingSegmentRow] = jsonLines(
                    at: segmentsURL,
                    decoder: decoder,
                    issues: &batch.issues
                )
                utterances = segments.filter { !$0.isPartial }.map {
                    Utterance(
                        milliseconds: $0.startMs,
                        tieBreaker: $0.segmentID,
                        speaker: "\($0.speakerID) [\($0.lane.rawValue)]",
                        text: $0.textEdited ?? $0.text
                    )
                }
                sourceURL = segmentsURL
            } else if fileManager.fileExists(atPath: legacyURL.path) {
                let rows: [LegacyTranscriptRow] = jsonLines(
                    at: legacyURL,
                    decoder: decoder,
                    issues: &batch.issues
                )
                utterances = rows.map {
                    Utterance(
                        milliseconds: max(0, Int($0.startedAt.timeIntervalSince(manifest.session.startedAt) * 1_000)),
                        tieBreaker: String(format: "%09d", $0.chunkIndex),
                        speaker: "фрагмент \($0.chunkIndex)",
                        text: $0.text
                    )
                }
                sourceURL = legacyURL
            } else {
                sourceURL = summaryURL
            }

            let summary = try? String(contentsOf: summaryURL, encoding: .utf8)
            let sourceID = manifest.session.id
            let body = meetingBody(
                startedAt: manifest.session.startedAt,
                utterances: utterances,
                summary: summary
            )
            batch.records.append(MemoryRecord(
                id: MemoryRecord.digest(directory.standardizedFileURL.path + "\n" + sourceID),
                title: "Зустріч — \(displayDate(manifest.session.startedAt))",
                body: body,
                kind: .meeting,
                sourcePath: sourceURL.path,
                sourceID: sourceID,
                createdAt: manifest.session.startedAt,
                updatedAt: manifest.session.endedAt ?? manifest.session.startedAt
            ))
        }
        if activeCount > 0 {
            batch.issues.append("Незавершених сесій: \(activeCount). Додамо після завершення.")
        }
    }

    private static func loadInsights(at root: URL, into batch: inout ImportBatch) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in urls.filter({ $0.pathExtension.lowercased() == "md" }).sorted(by: { $0.path < $1.path }) {
            do {
                let text = try String(contentsOf: url, encoding: .utf8)
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                batch.records.append(MemoryRecord(
                    title: url.deletingPathExtension().lastPathComponent,
                    body: text,
                    kind: .note,
                    sourcePath: url.path,
                    sourceID: url.lastPathComponent,
                    createdAt: date,
                    updatedAt: date
                ))
            } catch {
                batch.issues.append("Insights/\(url.lastPathComponent): файл не є коректним UTF-8")
            }
        }
    }

    private static func glossaryObject(
        from data: Data
    ) throws -> (object: [String: Any], terms: [String], aliases: [String: String], keep: [String]) {
        let decoded: Any
        do { decoded = try JSONSerialization.jsonObject(with: data) }
        catch { throw BrainError.input("Файл словника містить пошкоджений JSON.") }
        guard let object = decoded as? [String: Any] else {
            throw BrainError.input("Очікувався об’єкт JSON.")
        }
        guard let terms = object["terms"] as? [String] else {
            throw BrainError.input("Поле terms має бути масивом рядків.")
        }
        guard let aliases = object["aliases"] as? [String: String] else {
            throw BrainError.input("Поле aliases має бути об’єктом із рядковими ключами та значеннями.")
        }
        if let keep = object["keep"], !(keep is [String]) {
            throw BrainError.input("Поле keep має бути масивом рядків.")
        }
        return (object, terms, aliases, object["keep"] as? [String] ?? [])
    }

    private static func readGlossaryData(at url: URL) throws -> Data {
        do { return try Data(contentsOf: url) }
        catch { throw BrainError.input("Не вдалося прочитати файл словника.") }
    }

    private static func jsonLines<T: Decodable>(
        at url: URL,
        decoder: JSONDecoder,
        issues: inout [String]
    ) -> [T] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            issues.append("\(url.lastPathComponent): файл недоступний для читання або не є коректним UTF-8")
            return []
        }
        var rows: [T] = []
        for (offset, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            do { rows.append(try decoder.decode(T.self, from: Data(line.utf8))) }
            catch { issues.append("\(url.lastPathComponent), рядок \(offset + 1): пошкоджений запис") }
        }
        return rows
    }

    private static func meetingBody(
        startedAt: Date,
        utterances: [Utterance],
        summary: String?
    ) -> String {
        var parts = ["Початок: \(iso8601(startedAt))"]
        let transcript = utterances.sorted {
            $0.milliseconds == $1.milliseconds ? $0.tieBreaker < $1.tieBreaker : $0.milliseconds < $1.milliseconds
        }.map { "[\(clock($0.milliseconds))] \($0.speaker): \($0.text)" }
        if !transcript.isEmpty { parts += ["", "Транскрипт:", transcript.joined(separator: "\n")] }
        if let summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts += ["", "Похідний підсумок:", summary]
        }
        return parts.joined(separator: "\n")
    }

    private static func nonemptyFile(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        return !data.allSatisfy { $0 == 0x0A || $0 == 0x0D || $0 == 0x20 || $0 == 0x09 }
    }

    private static func folded(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private static func displayDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "uk_UA")
        formatter.dateFormat = "d MMMM yyyy, HH:mm"
        return formatter.string(from: date)
    }

    private static func dictationTitle(_ text: String) -> String {
        let firstLine = text.components(separatedBy: .newlines)
            .lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return firstLine.map { String($0.prefix(80)) } ?? "Диктовка"
    }

    private static func clock(_ milliseconds: Int) -> String {
        let value = max(0, milliseconds)
        return String(format: "%02d:%02d:%02d.%03d", value / 3_600_000, value / 60_000 % 60, value / 1_000 % 60, value % 1_000)
    }
}

public enum MemoryFileImporter {
    private static let maximumFiles = 500
    private static let maximumBytes = 10 * 1_024 * 1_024

    public static func load(_ urls: [URL], kind: MemoryKind = .meeting) -> ImportBatch {
        var batch = ImportBatch()
        for url in urls {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDirectory {
                loadDirectory(url, kind: kind, into: &batch)
            } else {
                loadFile(url, kind: kind, into: &batch)
            }
        }
        return batch
    }

    private static func loadDirectory(_ root: URL, kind: MemoryKind, into batch: inout ImportBatch) {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            batch.issues.append("\(root.lastPathComponent): папка недоступна для читання")
            return
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  ["txt", "text", "md"].contains(url.pathExtension.lowercased()) else { continue }
            if files.count == maximumFiles {
                batch.issues.append("\(root.lastPathComponent): імпорт зупинено після \(maximumFiles) підтримуваних файлів")
                break
            }
            files.append(url)
        }
        for file in files.sorted(by: { $0.path < $1.path }) { loadFile(file, kind: kind, into: &batch) }
    }

    private static func loadFile(_ url: URL, kind: MemoryKind, into batch: inout ImportBatch) {
        let recordStart = batch.records.count
        let issueStart = batch.issues.count
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maximumBytes else {
            batch.issues.append("\(url.lastPathComponent): розмір перевищує 10 МБ")
            return
        }
        guard let data = try? Data(contentsOf: url), data.count <= maximumBytes else {
            batch.issues.append("\(url.lastPathComponent): файл недоступний для читання або перевищує 10 МБ")
            return
        }

        switch url.pathExtension.lowercased() {
        case "txt", "text", "md":
            guard let text = String(data: data, encoding: .utf8) else {
                batch.issues.append("\(url.lastPathComponent): файл не є коректним UTF-8")
                return
            }
            batch.records.append(record(title: url.deletingPathExtension().lastPathComponent, body: text, url: url, kind: kind))
        case "srt", "vtt":
            guard let text = String(data: data, encoding: .utf8) else {
                batch.issues.append("\(url.lastPathComponent): файл не є коректним UTF-8")
                return
            }
            batch.records.append(record(title: url.deletingPathExtension().lastPathComponent, body: captionText(text), url: url, kind: kind))
        case "json":
            do {
                let value = try JSONSerialization.jsonObject(with: data)
                batch.records += records(from: value, url: url, kind: kind, label: url.lastPathComponent, issues: &batch.issues)
            } catch {
                batch.issues.append("\(url.lastPathComponent): пошкоджений JSON")
            }
        case "jsonl":
            loadJSONLines(data, url: url, kind: kind, into: &batch)
        default:
            batch.issues.append("\(url.lastPathComponent): тип файлу не підтримується")
        }
        let incoming = Array(batch.records.dropFirst(recordStart))
        let anonymous = incoming.filter { $0.sourceID.hasPrefix("file-position:") }
        if !anonymous.isEmpty {
            // Without upstream IDs, forgetting an individual positional row is unsafe when
            // the file is reordered. Keep the whole file as a single stable source instead.
            batch.records.removeSubrange(recordStart..<batch.records.count)
            batch.records += incoming.filter { !$0.sourceID.hasPrefix("file-position:") }
            batch.records.append(MemoryRecord(
                title: anonymous.count == 1 ? anonymous[0].title : url.deletingPathExtension().lastPathComponent,
                body: anonymous.map(\.body).joined(separator:"\n\n"),kind:kind,
                sourcePath:url.path,sourceID:url.standardizedFileURL.path,
                createdAt:anonymous.map(\.createdAt).min() ?? fileDate(url),updatedAt:fileDate(url)
            ))
        }
        if batch.issues.count == issueStart {
            batch.replacements[url.path] = Set(batch.records.dropFirst(recordStart).map(\.id))
        }
    }

    private static func loadJSONLines(_ data: Data, url: URL, kind: MemoryKind, into batch: inout ImportBatch) {
        guard let text = String(data: data, encoding: .utf8) else {
            batch.issues.append("\(url.lastPathComponent): файл не є коректним UTF-8")
            return
        }
        for (offset, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            do {
                let value = try JSONSerialization.jsonObject(with: Data(line.utf8))
                batch.records += records(
                    from: value,
                    url: url,
                    kind: kind,
                    label: "\(url.lastPathComponent) line \(offset + 1)",
                    issues: &batch.issues
                )
            } catch {
                batch.issues.append("\(url.lastPathComponent), рядок \(offset + 1): пошкоджений JSON")
            }
        }
    }

    private static func records(
        from value: Any,
        url: URL,
        kind: MemoryKind,
        label: String,
        issues: inout [String]
    ) -> [MemoryRecord] {
        if let values = value as? [Any] {
            return values.enumerated().flatMap {
                records(from: $0.element, url: url, kind: kind, label: "\(label) item \($0.offset + 1)", issues: &issues)
            }
        }
        guard let object = value as? [String: Any] else {
            issues.append("\(label): очікувався об’єкт JSON")
            return []
        }
        if object["meeting_id"] != nil || object["segments"] != nil {
            return exportedMeeting(object, url: url, kind: kind, label: label, issues: &issues).map { [$0] } ?? []
        }

        let knownBody = ["text", "body", "transcript"].compactMap { key -> String? in
            guard let value = object[key] else { return nil }
            if let text = value as? String { return text }
            issues.append("\(label): поле \(key) має бути рядком")
            return nil
        }.first
        guard let body = knownBody else { return [] } // Ignore JSON control metadata.
        let title = (object["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let date = parseDate(object["date"]) ?? fileDate(url)
        // Explicit IDs survive edits and reordering; ID-less records use their source position.
        let sourceID = (object["id"] as? String) ?? (object["source_id"] as? String) ?? "file-position:" + label
        return [MemoryRecord(
            title: title?.isEmpty == false ? title! : url.deletingPathExtension().lastPathComponent,
            body: body,
            kind: kind,
            sourcePath: url.path,
            sourceID: sourceID,
            createdAt: date,
            updatedAt: date
        )]
    }

    private static func exportedMeeting(
        _ object: [String: Any],
        url: URL,
        kind: MemoryKind,
        label: String,
        issues: inout [String]
    ) -> MemoryRecord? {
        guard let meetingID = object["meeting_id"] as? String,
              let startedAt = parseDate(object["started_at"]),
              let rawSegments = object["segments"] as? [Any] else {
            issues.append("\(label): пошкоджений експорт зустрічі tinyVoice")
            return nil
        }
        let decoder = JSONDecoder()
        var utterances: [Utterance] = []
        for (offset, raw) in rawSegments.enumerated() {
            do {
                let data = try JSONSerialization.data(withJSONObject: raw)
                let segment = try decoder.decode(MeetingSegmentRow.self, from: data)
                guard !segment.isPartial else { continue }
                utterances.append(Utterance(
                    milliseconds: segment.startMs,
                    tieBreaker: segment.segmentID,
                    speaker: "\(segment.speakerID) [\(segment.lane.rawValue)]",
                    text: segment.textEdited ?? segment.text
                ))
            } catch {
                issues.append("\(label), сегмент \(offset + 1): пошкоджений запис")
            }
        }
        return MemoryRecord(
            id: MemoryRecord.digest(url.standardizedFileURL.path + "\n" + meetingID),
            title: (object["title"] as? String) ?? "Зустріч — \(displayDate(startedAt))",
            body: meetingBody(startedAt: startedAt, utterances: utterances, summary: nil),
            kind: kind,
            sourcePath: url.path,
            sourceID: meetingID,
            createdAt: startedAt,
            updatedAt: startedAt
        )
    }

    private static func record(title: String, body: String, url: URL, kind: MemoryKind) -> MemoryRecord {
        let date = fileDate(url)
        return MemoryRecord(
            title: title,
            body: body,
            kind: kind,
            sourcePath: url.path,
            sourceID: url.standardizedFileURL.path,
            createdAt: date,
            updatedAt: date
        )
    }

    private static func captionText(_ input: String) -> String {
        var output: [String] = []
        var skippingBlock = false
        var beforeFirstCue = true
        for raw in input.replacingOccurrences(of: "\r", with: "").split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if skippingBlock {
                if line.isEmpty { skippingBlock = false }
                continue
            }
            if line.hasPrefix("NOTE") || line == "STYLE" || line == "REGION" {
                skippingBlock = true
                continue
            }
            if line == "WEBVTT" || line.contains("-->") || Int(line) != nil { continue }
            if beforeFirstCue, line.hasPrefix("X-TIMESTAMP-MAP=") { continue }
            if line.isEmpty {
                if !output.isEmpty, output.last != "" { output.append("") }
            } else {
                beforeFirstCue = false
                output.append(line)
            }
        }
        while output.last == "" { output.removeLast() }
        return output.joined(separator: "\n")
    }

    private static func parseDate(_ value: Any?) -> Date? {
        if let number = value as? NSNumber, !(value is Bool) {
            let seconds = number.doubleValue
            return seconds > 1_000_000_000 ? Date(timeIntervalSince1970: seconds) : Date(timeIntervalSinceReferenceDate: seconds)
        }
        guard let text = value as? String else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private static func fileDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
    }

    private static func displayDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "uk_UA")
        formatter.dateFormat = "d MMMM yyyy, HH:mm"
        return formatter.string(from: date)
    }

    private static func meetingBody(
        startedAt: Date,
        utterances: [Utterance],
        summary: String?
    ) -> String {
        var parts = ["Початок: \(ISO8601DateFormatter().string(from: startedAt))"]
        let lines = utterances.sorted {
            $0.milliseconds == $1.milliseconds ? $0.tieBreaker < $1.tieBreaker : $0.milliseconds < $1.milliseconds
        }.map { utterance in
            let value = max(0, utterance.milliseconds)
            let time = String(format: "%02d:%02d:%02d.%03d", value / 3_600_000, value / 60_000 % 60, value / 1_000 % 60, value % 1_000)
            return "[\(time)] \(utterance.speaker): \(utterance.text)"
        }
        if !lines.isEmpty { parts += ["", "Транскрипт:", lines.joined(separator: "\n")] }
        if let summary, !summary.isEmpty { parts += ["", "Похідний підсумок:", summary] }
        return parts.joined(separator: "\n")
    }
}

private struct DictationRow: Decodable {
    let date: Date
    let raw: String
    let corrected: String
}

private struct MeetingManifest: Decodable {
    let session: MeetingSessionRow
}

private struct MeetingSessionRow: Decodable {
    let id: String
    let startedAt: Date
    let endedAt: Date?
}

private enum MeetingLane: String, Decodable {
    case mic, system
}

private struct MeetingSegmentRow: Decodable {
    let segmentID: String
    let meetingID: String
    let speakerID: String
    let profileID: String?
    let startMs: Int
    let endMs: Int
    let text: String
    let textEdited: String?
    let language: String?
    let isPartial: Bool
    let lane: MeetingLane
    let chunkIndex: Int

    enum CodingKeys: String, CodingKey {
        case segmentID = "segment_id"
        case meetingID = "meeting_id"
        case speakerID = "speaker_id"
        case profileID = "profile_id"
        case startMs = "start_ms"
        case endMs = "end_ms"
        case text
        case textEdited = "text_edited"
        case language
        case isPartial = "is_partial"
        case lane
        case chunkIndex = "chunk_index"
    }
}

private struct LegacyTranscriptRow: Decodable {
    let chunkIndex: Int
    let startedAt: Date
    let endedAt: Date
    let text: String
}

private struct Utterance {
    let milliseconds: Int
    let tieBreaker: String
    let speaker: String
    let text: String
}
