import AppKit
import Foundation
import TinyBrainCore

extension BrainModel {
    var filteredKnowledge: [ExternalKnowledgeEntry] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return (externalKnowledge?.entries ?? []).filter {
            (knowledgeKind == nil || $0.kind == knowledgeKind) &&
            (text.isEmpty || $0.title.localizedCaseInsensitiveContains(text) || $0.body.localizedCaseInsensitiveContains(text))
        }
    }

    var selectedKnowledge: ExternalKnowledgeEntry? {
        externalKnowledge?.entries.first { $0.id == selectedKnowledgeID }
    }

    func refreshKnowledge() async {
        guard !isReadingKnowledge else { return }
        isReadingKnowledge = true; defer { isReadingKnowledge = false }
        let url = TinyVoiceBridge.defaultRoot.appendingPathComponent("knowledge.sqlite")
        do {
            let value = try await Task.detached(priority: .utility) { try TinyVoiceKnowledgeReader.load(databaseURL: url) }.value
            externalKnowledge = value; knowledgeUpdatedAt = Date(); knowledgeError = nil
            if !filteredKnowledge.contains(where: { $0.id == selectedKnowledgeID }) { selectedKnowledgeID = filteredKnowledge.first?.id }
        } catch {
            externalKnowledge = nil; selectedKnowledgeID = nil
            knowledgeError = error.localizedDescription
        }
    }

    func canOpenKnowledgeRelation(_ id: String) -> Bool {
        if externalKnowledge?.entries.contains(where: { $0.id == id }) == true { return true }
        return relatedMeeting(id) != nil
    }

    func openKnowledgeRelation(_ id: String) {
        if externalKnowledge?.entries.contains(where: { $0.id == id }) == true {
            knowledgeKind = nil; query = ""; selectedKnowledgeID = id
        } else if let meeting = relatedMeeting(id) {
            navigate(to: .meetings, search: "", recordID: meeting.id)
        }
    }

    private func relatedMeeting(_ id: String) -> MemoryRecord? {
        guard id.hasPrefix("meeting:") else { return nil }
        let sourceID = String(id.dropFirst("meeting:".count))
        return records.first { $0.kind == .meeting && $0.sourceID == sourceID }
    }

    func chooseArchiveDestination(window: NSWindow? = nil) {
        guard !isArchiving else { return }
        Task {
            guard let parent = await AsyncFolderPicker.pickFolder(
                message: "Оберіть локальну папку для нової резервної копії tinyBrain.",
                prompt: "Зберегти копію",
                canCreateDirectories: true,
                window: window
            ) else { return }
            await createArchive(in: parent)
        }
    }

    @discardableResult
    func chooseArchiveDestinationAsync(window: NSWindow? = nil) async -> URL? {
        guard !isArchiving else { return nil }
        guard let parent = await AsyncFolderPicker.pickFolder(
            message: "Оберіть локальну папку для нової резервної копії tinyBrain.",
            prompt: "Зберегти копію",
            canCreateDirectories: true,
            window: window
        ) else { return nil }
        await createArchive(in: parent)
        return lastArchiveURL
    }

    func createArchive(in parent: URL) async {
        guard !isArchiving, let store else { return }
        isArchiving = true
        archiveStatus = "Створюю узгоджену копію бази та власних нотаток…"
        defer { isArchiving = false }
        do {
            let result = try await Task.detached(priority: .utility) {
                try store.createPortableArchive(in: parent)
            }.value
            lastArchiveURL = result
            archiveStatus = "Резервну копію створено. Джерела та активна база не змінені."
        } catch {
            archiveStatus = "Архів не створено: \(error.localizedDescription)"
        }
    }

    func chooseArchiveToRestore(window: NSWindow? = nil) {
        guard !isArchiving else { return }
        Task {
            guard let archive = await AsyncFolderPicker.pickFolder(
                message: "Оберіть папку архіву tinyBrain з manifest.json.",
                prompt: "Обрати архів",
                canCreateDirectories: false,
                window: window
            ) else { return }
            guard let parent = await AsyncFolderPicker.pickFolder(
                message: "Оберіть папку для НОВОЇ відновленої копії. Активна база залишиться без змін.",
                prompt: "Відновити сюди",
                canCreateDirectories: true,
                window: window
            ) else { return }
            await restoreArchive(from: archive, in: parent)
        }
    }

    @discardableResult
    func chooseArchiveToRestoreAsync(window: NSWindow? = nil) async -> URL? {
        guard !isArchiving else { return nil }
        guard let archive = await AsyncFolderPicker.pickFolder(
            message: "Оберіть папку архіву tinyBrain з manifest.json.",
            prompt: "Обрати архів",
            canCreateDirectories: false,
            window: window
        ) else { return nil }
        guard let parent = await AsyncFolderPicker.pickFolder(
            message: "Оберіть папку для НОВОЇ відновленої копії. Активна база залишиться без змін.",
            prompt: "Відновити сюди",
            canCreateDirectories: true,
            window: window
        ) else { return nil }
        await restoreArchive(from: archive, in: parent)
        return lastArchiveURL
    }

    func restoreArchive(from archive: URL, in parent: URL) async {
        guard !isArchiving else { return }
        isArchiving = true
        archiveStatus = "Перевіряю контрольні суми й відновлюю окрему копію…"
        defer { isArchiving = false }

        let activeURL = store?.url
        if let activeURL {
            let activeRoot = activeURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            if PortableArchive.isInside(parent, activeRoot) {
                archiveStatus = "Відновлення не виконано: Папка відновлення не може бути активною папкою даних tinyBrain."
                return
            }
        }

        do {
            let result = try await Task.detached(priority: .utility) {
                try PortableArchive.restore(from: archive, in: parent, activeStoreURL: activeURL)
            }.value
            lastArchiveURL = result
            archiveStatus = "Відновлено в нову папку. Активну базу не перемикали й не перезаписували."
        } catch {
            archiveStatus = "Відновлення не виконано: \(error.localizedDescription)"
        }
    }
}
