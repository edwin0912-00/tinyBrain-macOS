import Foundation
import SQLite3
import XCTest
@testable import TinyBrainCore

final class PortableArchiveTests:XCTestCase {
    func testRoundTripPreservesDatabaseAndRebasesOnlyOwnedNotes() throws {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let restores = try directory(root.appendingPathComponent("restores"))
        let store = try BrainStore(url:source.appendingPathComponent("memory.sqlite"))

        let note = try store.createNote(title:"Local note",body:"Original local text")
        let meeting = MemoryRecord(
            title:"Release",
            body:"The team approved Friday.",
            kind:.meeting,
            sourcePath:"/external/segments.jsonl",
            sourceID:"external-meeting"
        )
        let forgotten = MemoryRecord(
            title:"Forgotten",
            body:"Must not return.",
            kind:.dictation,
            sourcePath:"/external/forgotten.txt",
            sourceID:"forgotten"
        )
        _ = try store.ingest(ImportBatch(records:[meeting,forgotten]))
        try store.forget(forgotten)
        try store.saveDictionary(DictionaryEntry(term:"tinyBrain",meaning:"fixture"))

        var brief = BriefEngine.preview(record:meeting)
        brief.isComplete = true
        brief.model = "fixture"
        brief.points = [BriefPoint(
            text:"Friday release",
            category:.decision,
            status:.agreed,
            quote:meeting.body,
            review:.confirmed
        )]
        let workspace = RecordWorkspace(
            recordID:meeting.id,
            sourceHash:MemoryRecord.digest(meeting.body),
            brief:brief,
            messages:[DiscussionMessage(role:"user",text:"What did we decide?")]
        )
        try store.saveWorkspace(workspace,for:meeting)
        try execute("CREATE TABLE future_payload (value TEXT NOT NULL); INSERT INTO future_payload VALUES ('kept')",at:store.url)
        let orphan = source.appendingPathComponent("Notes/orphan.md")
        try Data("not referenced by the database snapshot".utf8).write(to:orphan)

        let sourceRecords = try store.records()
        let sourceNote = try Data(contentsOf:URL(fileURLWithPath:note.sourcePath))
        let archive = try store.createPortableArchive(in:exports)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:archive.appendingPathComponent("manifest.json"))) as? [String:Any])
        let counts = try XCTUnwrap(manifest["counts"] as? [String:Int])
        XCTAssertEqual(manifest["formatVersion"] as? Int,1)
        XCTAssertEqual(counts["forgotten"],1)
        XCTAssertEqual(counts["recordWorkspaces"],1)
        XCTAssertEqual(counts["notes"],1)
        XCTAssertEqual(try permissions(archive),0o700)
        XCTAssertEqual(try permissions(archive.appendingPathComponent("manifest.json")),0o600)
        XCTAssertEqual(try permissions(archive.appendingPathComponent("memory.sqlite")),0o600)
        XCTAssertFalse(FileManager.default.fileExists(atPath:archive.appendingPathComponent("Notes/orphan.md").path))
        let restoredRoot = try PortableArchive.restore(from:archive,in:restores)
        let restored = try BrainStore(url:restoredRoot.appendingPathComponent("memory.sqlite"))

        let restoredRecords = try restored.records()
        let restoredNote = try XCTUnwrap(restoredRecords.first { $0.id == note.id })
        let restoredMeeting = try XCTUnwrap(restoredRecords.first { $0.id == meeting.id })
        XCTAssertEqual(restoredNote.id,note.id)
        XCTAssertEqual(restoredNote.body,note.body)
        XCTAssertTrue(restoredNote.sourcePath.hasPrefix(restoredRoot.appendingPathComponent("Notes").path + "/"))
        XCTAssertEqual(restoredNote.sourceID,restoredNote.sourcePath)
        XCTAssertEqual(try Data(contentsOf:URL(fileURLWithPath:restoredNote.sourcePath)),sourceNote)
        XCTAssertEqual(try permissions(restoredRoot),0o700)
        XCTAssertEqual(try permissions(restored.url),0o600)
        XCTAssertEqual(try permissions(URL(fileURLWithPath:restoredNote.sourcePath)),0o600)
        XCTAssertFalse(FileManager.default.fileExists(atPath:restoredRoot.appendingPathComponent("Notes/orphan.md").path))
        XCTAssertEqual(restoredMeeting.sourcePath,meeting.sourcePath)
        XCTAssertEqual(restoredMeeting.sourceID,meeting.sourceID)
        XCTAssertEqual(try restored.workspace(for:restoredMeeting),workspace)
        XCTAssertEqual(try restored.dictionary().first?.meaning,"fixture")
        XCTAssertEqual(try scalar("SELECT value FROM future_payload",at:restored.url),"kept")

        _ = try restored.ingest(ImportBatch(records:[forgotten]))
        XCTAssertFalse(try restored.records().contains { $0.id == forgotten.id })
        XCTAssertEqual(try store.records(),sourceRecords)
        XCTAssertEqual(try store.workspace(for:meeting),workspace)
        XCTAssertEqual(try Data(contentsOf:URL(fileURLWithPath:note.sourcePath)),sourceNote)
    }

    func testDuplicateArchiveAndRestoreNeverOverwrite() throws {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let restores = try directory(root.appendingPathComponent("restores"))
        let store = try BrainStore(url:source.appendingPathComponent("memory.sqlite"))
        _ = try store.createNote(title:"One",body:"Fixture")

        let firstArchive = try store.createPortableArchive(in:exports)
        let secondArchive = try store.createPortableArchive(in:exports)
        XCTAssertNotEqual(firstArchive,secondArchive)
        XCTAssertTrue(FileManager.default.fileExists(atPath:firstArchive.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:secondArchive.path))

        let firstRestore = try PortableArchive.restore(from:firstArchive,in:restores)
        let secondRestore = try PortableArchive.restore(from:firstArchive,in:restores)
        XCTAssertNotEqual(firstRestore,secondRestore)
        XCTAssertTrue(FileManager.default.fileExists(atPath:firstRestore.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:secondRestore.path))
        XCTAssertThrowsError(try PortableArchive.restore(from:firstArchive,in:firstArchive))
    }

    func testTamperedFileIsRejectedBeforeOutputCreation() throws {
        let fixture = try archiveFixture()
        let database = fixture.archive.appendingPathComponent("memory.sqlite")
        let handle = try FileHandle(forWritingTo:database)
        try handle.seekToEnd()
        try handle.write(contentsOf:Data("tamper".utf8))
        try handle.close()
        let before = try children(fixture.restores)

        XCTAssertThrowsError(try PortableArchive.restore(from:fixture.archive,in:fixture.restores))
        XCTAssertEqual(try children(fixture.restores),before)
    }

    func testUnsupportedVersionIsRejectedBeforeOutputCreation() throws {
        let fixture = try archiveFixture()
        try mutateManifest(fixture.archive) { $0["formatVersion"] = 999 }
        let before = try children(fixture.restores)

        XCTAssertThrowsError(try PortableArchive.restore(from:fixture.archive,in:fixture.restores))
        XCTAssertEqual(try children(fixture.restores),before)
    }

    func testRelativePathEscapeIsRejected() throws {
        let fixture = try archiveFixture()
        try mutateManifest(fixture.archive) { manifest in
            var notes = try XCTUnwrap(manifest["ownedNotes"] as? [[String:Any]])
            var files = try XCTUnwrap(manifest["files"] as? [[String:Any]])
            let originalPath = try XCTUnwrap(notes.first?["path"] as? String)
            notes[0]["path"] = "../escape.md"
            let index = try XCTUnwrap(files.firstIndex { $0["path"] as? String == originalPath })
            files[index]["path"] = "../escape.md"
            manifest["ownedNotes"] = notes
            manifest["files"] = files
        }

        XCTAssertThrowsError(try PortableArchive.restore(from:fixture.archive,in:fixture.restores))
        XCTAssertFalse(FileManager.default.fileExists(atPath:fixture.root.appendingPathComponent("escape.md").path))
    }

    func testArchiveSymlinkIsRejected() throws {
        let fixture = try archiveFixture()
        let noteDirectory = fixture.archive.appendingPathComponent("Notes")
        let note = try XCTUnwrap(FileManager.default.contentsOfDirectory(at:noteDirectory,includingPropertiesForKeys:nil).first)
        let outside = fixture.root.appendingPathComponent("outside.md")
        try Data("outside".utf8).write(to:outside)
        try FileManager.default.removeItem(at:note)
        try FileManager.default.createSymbolicLink(at:note,withDestinationURL:outside)

        XCTAssertThrowsError(try PortableArchive.restore(from:fixture.archive,in:fixture.restores))
    }

    func testExportRejectsSymlinkedOwnedNoteAndDestinationInsideData() throws {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let store = try BrainStore(url:source.appendingPathComponent("memory.sqlite"))
        let note = try store.createNote(title:"Owned",body:"Fixture")
        let outside = root.appendingPathComponent("outside.md")
        try Data("outside".utf8).write(to:outside)
        try FileManager.default.removeItem(at:URL(fileURLWithPath:note.sourcePath))
        try FileManager.default.createSymbolicLink(at:URL(fileURLWithPath:note.sourcePath),withDestinationURL:outside)

        XCTAssertThrowsError(try store.createPortableArchive(in:exports))
        XCTAssertThrowsError(try store.createPortableArchive(in:source.appendingPathComponent("Notes")))
    }

    func testOversizeOwnedNoteIsRejectedWithoutChangingSourceOrLeavingOutput() throws {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let store = try BrainStore(url:source.appendingPathComponent("memory.sqlite"))
        let note = try store.createNote(title:"Large",body:"Fixture")
        let noteURL = URL(fileURLWithPath:note.sourcePath)
        let handle = try FileHandle(forWritingTo:noteURL)
        let oversized = UInt64(PortableArchive.ownedNotesByteLimit + 1)
        try handle.truncate(atOffset:oversized)
        try handle.close()
        let before = try children(exports)

        XCTAssertThrowsError(try store.createPortableArchive(in:exports))
        XCTAssertEqual(try children(exports),before)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:noteURL.path)[.size] as? NSNumber)?.uint64Value,oversized)
        XCTAssertEqual(try store.records().first { $0.id == note.id }?.body,note.body)
    }

    func testOversizedSettingsFileInArchiveIsRejectedByValidate() throws {
        let fixture = try archiveFixture()
        let settingsURL = fixture.archive.appendingPathComponent("settings.json")
        let oversized = Data(repeating: 0x20, count: PortableArchive.settingsByteLimit + 100)
        try oversized.write(to: settingsURL)

        XCTAssertThrowsError(try PortableArchive.restore(from: fixture.archive, in: fixture.restores))
    }

    private func archiveFixture() throws -> (root:URL,archive:URL,restores:URL) {
        let root = try temporaryRoot()
        let source = try directory(root.appendingPathComponent("source"))
        let exports = try directory(root.appendingPathComponent("exports"))
        let restores = try directory(root.appendingPathComponent("restores"))
        let store = try BrainStore(url:source.appendingPathComponent("memory.sqlite"))
        _ = try store.createNote(title:"Fixture",body:"Portable note")
        return (root,try store.createPortableArchive(in:exports),restores)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-portable-test-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        addTeardownBlock { try? FileManager.default.removeItem(at:root) }
        return root
    }

    @discardableResult
    private func directory(_ url:URL) throws -> URL {
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
        return url
    }

    private func children(_ url:URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath:url.path))
    }

    private func permissions(_ url:URL) throws -> Int {
        ((try FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
    }

    private func mutateManifest(_ archive:URL,_ mutate:(inout [String:Any]) throws -> Void) throws {
        let url = archive.appendingPathComponent("manifest.json")
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any])
        try mutate(&manifest)
        try JSONSerialization.data(withJSONObject:manifest,options:[.prettyPrinted,.sortedKeys]).write(to:url,options:.atomic)
    }

    private func execute(_ sql:String,at url:URL) throws {
        var db:OpaquePointer?
        guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,nil) == SQLITE_OK, let db else {
            throw NSError(domain:"PortableArchiveTests",code:1)
        }
        defer { sqlite3_close(db) }
        var message:UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db,sql,nil,nil,&message)
        defer { sqlite3_free(message) }
        guard result == SQLITE_OK else {
            let detail = message.map { String(cString:$0) } ?? "SQLite error"
            throw NSError(domain:"PortableArchiveTests",code:Int(result),userInfo:[NSLocalizedDescriptionKey:detail])
        }
    }

    private func scalar(_ sql:String,at url:URL) throws -> String {
        var db:OpaquePointer?
        guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,nil) == SQLITE_OK, let db else {
            throw NSError(domain:"PortableArchiveTests",code:2)
        }
        defer { sqlite3_close(db) }
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&statement,nil) == SQLITE_OK, let statement else {
            throw NSError(domain:"PortableArchiveTests",code:3)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement,0) else {
            throw NSError(domain:"PortableArchiveTests",code:4)
        }
        return String(cString:text)
    }
}
