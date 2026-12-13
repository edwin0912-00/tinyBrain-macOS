import Foundation
import SQLite3
import XCTest
@testable import TinyBrainCore

final class ExternalKnowledgeTests: XCTestCase {
    func testSnapshotRetainsCanonicalIDsStatusesCitationsRelationsAndTimestamps() throws {
        let url = try makeFixture(populated: true)
        let before = try Data(contentsOf: url)

        let first = try TinyVoiceKnowledgeReader.load(databaseURL: url)
        let second = try TinyVoiceKnowledgeReader.load(databaseURL: url)

        XCTAssertEqual(first, second)
        XCTAssertEqual(try JSONDecoder().decode(ExternalKnowledgeSnapshot.self, from: JSONEncoder().encode(first)), first)
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual(first.schemaVersion, 4)
        XCTAssertEqual(first.sourceURL, url.standardizedFileURL)

        let person = try XCTUnwrap(first.entries.first { $0.id == "person:person-1" })
        XCTAssertEqual(person.sourceID, "person-1")
        XCTAssertEqual(person.title, "O'Brien")
        XCTAssertEqual(person.relatedIDs, ["speaker:speaker-1"])
        XCTAssertNotNil(person.createdAt)
        XCTAssertNotNil(person.updatedAt)

        let project = try XCTUnwrap(first.entries.first { $0.id == "project:project-1" })
        XCTAssertEqual(project.title, "Project \"Atlas\"")
        XCTAssertEqual(project.relatedIDs, ["meeting:meeting-1"])
        XCTAssertNotNil(project.startedAt)
        XCTAssertNotNil(project.dueAt)

        let claim = try XCTUnwrap(first.entries.first { $0.id == "claim:claim-2" })
        XCTAssertEqual(claim.body, "O'Brien said \"ship it\"")
        XCTAssertEqual(claim.status, "confirmed")
        XCTAssertEqual(claim.sourceIDs, ["chunk-1", "segment-1"])
        XCTAssertEqual(claim.relatedIDs, ["claim:claim-1", "document:document-1", "meeting:meeting-1", "person:person-1", "speaker:speaker-1"])
        let segmentCitation = try XCTUnwrap(claim.citations.first { $0.kind == .segment })
        XCTAssertEqual(segmentCitation.text, "Edited exact source text")
        XCTAssertEqual(segmentCitation.meetingID, "meeting-1")
        XCTAssertEqual(segmentCitation.speakerLabel, "speaker-1")
        XCTAssertEqual(segmentCitation.startMs, 1_250)
        let chunkCitation = try XCTUnwrap(claim.citations.first { $0.kind == .chunk })
        XCTAssertEqual(chunkCitation.text, "Exact document source text")
        XCTAssertNotNil(claim.extractedAt)
        XCTAssertNotNil(claim.updatedAt)
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: first.entries.filter { $0.kind == .claim }.map { ($0.sourceID, $0.status) }),
            ["claim-1": "superseded", "claim-2": "confirmed", "claim-3": "rejected"]
        )

        let task = try XCTUnwrap(first.entries.first { $0.id == "task:task-1" })
        XCTAssertEqual(task.status, "done")
        XCTAssertEqual(task.sourceIDs, ["segment-1"])
        XCTAssertEqual(task.relatedIDs, ["claim:claim-2", "person:person-1"])
        XCTAssertEqual(task.citations.first?.text, "Edited exact source text")
        XCTAssertNotNil(task.createdAt)
        XCTAssertNotNil(task.dueAt)

        let missingSourceTask = try XCTUnwrap(first.entries.first { $0.id == "task:task-2" })
        XCTAssertEqual(missingSourceTask.sourceIDs, ["missing-segment"])
        XCTAssertTrue(missingSourceTask.citations.isEmpty)
    }

    func testEmptyValidDatabaseIsAnEmptySnapshot() throws {
        let snapshot = try TinyVoiceKnowledgeReader.load(databaseURL: makeFixture(populated: false))
        XCTAssertTrue(snapshot.isEmpty)
        XCTAssertEqual(snapshot.schemaVersion, 4)
    }

    func testMissingDatabaseIsRefusedWithoutCreatingIt() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("missing.sqlite")

        XCTAssertThrowsError(try TinyVoiceKnowledgeReader.load(databaseURL: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testNonFileURLAndSymlinkDatabaseAreRefused() throws {
        let remoteURL = try XCTUnwrap(URL(string: "https://example.invalid/knowledge.sqlite"))
        XCTAssertThrowsError(try TinyVoiceKnowledgeReader.load(databaseURL: remoteURL)) { error in
            guard case ExternalKnowledgeError.openFailed = error else { return XCTFail("Expected openFailed, got \(error)") }
            XCTAssertTrue(error.localizedDescription.hasPrefix("Не вдалося відкрити базу знань tinyVoice"))
        }

        let target = try makeFixture(populated: false)
        let before = try Data(contentsOf: target)
        let link = try temporaryDirectory().appendingPathComponent("knowledge-link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try TinyVoiceKnowledgeReader.load(databaseURL: link)) { error in
            guard case ExternalKnowledgeError.openFailed = error else { return XCTFail("Expected openFailed, got \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: target), before)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
    }

    func testMissingAndFutureSchemaVersionsAreRejected() throws {
        let directory = try temporaryDirectory()
        let missing = directory.appendingPathComponent("missing-version.sqlite")
        try createDatabase(at: missing, sql: Self.schema.replacingOccurrences(of: Self.appliedVersions, with: ""))
        XCTAssertThrowsError(try TinyVoiceKnowledgeReader.load(databaseURL: missing)) { error in
            guard case ExternalKnowledgeError.invalidSchema = error else { return XCTFail("Expected invalidSchema, got \(error)") }
        }

        let future = directory.appendingPathComponent("future-version.sqlite")
        try createDatabase(at: future, sql: Self.schema + "INSERT INTO schema_version VALUES (5, '2026-09-05T10:00:00.000Z');")
        XCTAssertThrowsError(try TinyVoiceKnowledgeReader.load(databaseURL: future)) { error in
            guard case ExternalKnowledgeError.invalidSchema = error else { return XCTFail("Expected invalidSchema, got \(error)") }
            XCTAssertTrue(error.localizedDescription.contains("підтримується лише версія 4, отримано 5"))
        }
    }

    func testCorruptAndIncompleteDatabasesAreRefusedWithoutModification() throws {
        let directory = try temporaryDirectory()
        let corrupt = directory.appendingPathComponent("corrupt.sqlite")
        let bytes = Data("not a sqlite database".utf8)
        try bytes.write(to: corrupt)

        XCTAssertThrowsError(try TinyVoiceKnowledgeReader.load(databaseURL: corrupt))
        XCTAssertEqual(try Data(contentsOf: corrupt), bytes)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), ["corrupt.sqlite"])

        let incomplete = directory.appendingPathComponent("incomplete.sqlite")
        try createDatabase(at: incomplete, sql: "CREATE TABLE person (id TEXT PRIMARY KEY, name TEXT NOT NULL);")
        let incompleteBytes = try Data(contentsOf: incomplete)
        XCTAssertThrowsError(try TinyVoiceKnowledgeReader.load(databaseURL: incomplete))
        XCTAssertEqual(try Data(contentsOf: incomplete), incompleteBytes)
    }

    func testDeduplicationOfRelationsAndIdempotentSnapshot() throws {
        let url = try temporaryDirectory().appendingPathComponent("dedup.sqlite")
        let sql = Self.schema + """
        INSERT INTO person VALUES ('person-1', 'Alice', NULL, NULL, NULL, '2026-09-05T10:00:00.000Z', '2026-09-05T10:00:00.000Z');
        INSERT INTO person_speaker VALUES ('person-1', 'spk-1');
        INSERT INTO document VALUES ('doc-1', 'Spec', NULL, 'chk', '2026-09-05T10:00:00.000Z', 10, NULL, NULL);
        INSERT INTO document_chunk VALUES ('chunk-1', 'doc-1', 0, 0, 10, 'Snippet 1');
        INSERT INTO document_chunk VALUES ('chunk-2', 'doc-1', 1, 11, 20, 'Snippet 2');
        INSERT INTO claim VALUES ('claim-1', 'Multi chunk claim', NULL, NULL, 'person-1', '2026-09-05T10:00:00.000Z', NULL, 'proposed', NULL, NULL);
        INSERT INTO claim_chunk VALUES ('claim-1', 'chunk-1', 'doc-1');
        INSERT INTO claim_chunk VALUES ('claim-1', 'chunk-2', 'doc-1');
        """
        try createDatabase(at: url, sql: sql)

        let snapshot1 = try TinyVoiceKnowledgeReader.load(databaseURL: url)
        let snapshot2 = try TinyVoiceKnowledgeReader.load(databaseURL: url)
        XCTAssertEqual(snapshot1, snapshot2)

        let claim = try XCTUnwrap(snapshot1.entries.first { $0.id == "claim:claim-1" })
        XCTAssertEqual(claim.sourceIDs, ["chunk-1", "chunk-2"])
        XCTAssertEqual(claim.relatedIDs, ["document:doc-1", "person:person-1"])
        XCTAssertEqual(claim.citations.count, 2)
    }

    func testSourceRevocationAndDeletionReflectedInSubsequentSnapshot() throws {
        let url = try makeFixture(populated: true)
        let firstSnapshot = try TinyVoiceKnowledgeReader.load(databaseURL: url)
        XCTAssertTrue(firstSnapshot.entries.contains { $0.id == "claim:claim-3" })
        XCTAssertTrue(firstSnapshot.entries.contains { $0.id == "task:task-1" })

        // Simulate revocation / deletion in upstream tinyVoice database
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        guard let database else { return XCTFail("Could not open sqlite database for mutation") }
        defer { sqlite3_close(database) }

        var error: UnsafeMutablePointer<Int8>?
        let deleteSQL = """
        DELETE FROM claim WHERE id = 'claim-3';
        UPDATE task SET status = 'dropped' WHERE id = 'task-1';
        """
        XCTAssertEqual(sqlite3_exec(database, deleteSQL, nil, nil, &error), SQLITE_OK)

        let secondSnapshot = try TinyVoiceKnowledgeReader.load(databaseURL: url)
        XCTAssertFalse(secondSnapshot.entries.contains { $0.id == "claim:claim-3" })
        let task = try XCTUnwrap(secondSnapshot.entries.first { $0.id == "task:task-1" })
        XCTAssertEqual(task.status, "dropped")
    }

    private func makeFixture(populated: Bool) throws -> URL {
        let url = try temporaryDirectory().appendingPathComponent("knowledge.sqlite")
        var sql = Self.schema
        if populated { sql += Self.rows }
        try createDatabase(at: url, sql: sql)
        return url
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tinybrain-external-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func createDatabase(at url: URL, sql: String) throws {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        guard let database else { throw NSError(domain: "ExternalKnowledgeTests", code: 1) }
        defer { sqlite3_close(database) }
        var error: UnsafeMutablePointer<Int8>?
        let result = sqlite3_exec(database, sql, nil, nil, &error)
        if result != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "SQLite fixture error"
            sqlite3_free(error)
            XCTFail(message)
            throw NSError(domain: "ExternalKnowledgeTests", code: Int(result))
        }
    }

    private static let appliedVersions = """
    INSERT INTO schema_version VALUES (1, '2026-09-05T10:00:00.000Z');
    INSERT INTO schema_version VALUES (2, '2026-09-05T10:00:00.000Z');
    INSERT INTO schema_version VALUES (3, '2026-09-05T10:00:00.000Z');
    INSERT INTO schema_version VALUES (4, '2026-09-05T10:00:00.000Z');
    """

    private static let schema = """
    CREATE TABLE schema_version (version INTEGER NOT NULL, applied_at TEXT NOT NULL);
    """ + appliedVersions + """
    CREATE TABLE meeting (id TEXT PRIMARY KEY, started_at TEXT NOT NULL, ended_at TEXT, summary_text TEXT);
    CREATE TABLE segment (segment_id TEXT PRIMARY KEY, meeting_id TEXT NOT NULL, speaker_id TEXT NOT NULL, profile_id TEXT, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, text TEXT NOT NULL, text_edited TEXT, language TEXT, stt_confidence REAL, diarization_confidence REAL, is_partial INTEGER NOT NULL, lane TEXT NOT NULL, chunk_index INTEGER NOT NULL);
    CREATE TABLE person (id TEXT PRIMARY KEY, name TEXT NOT NULL, company TEXT, role TEXT, notes TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
    CREATE TABLE person_speaker (person_id TEXT NOT NULL, speaker_id TEXT NOT NULL, PRIMARY KEY (person_id, speaker_id));
    CREATE TABLE project (id TEXT PRIMARY KEY, name TEXT NOT NULL, objective TEXT, constraints TEXT, started_at TEXT, due_at TEXT, notes TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
    CREATE TABLE meeting_project (meeting_id TEXT PRIMARY KEY, project_id TEXT NOT NULL);
    CREATE TABLE document (id TEXT PRIMARY KEY, title TEXT NOT NULL, source_path TEXT, checksum TEXT NOT NULL, extracted_at TEXT NOT NULL, byte_count INTEGER NOT NULL, project_id TEXT, person_id TEXT);
    CREATE TABLE document_chunk (id TEXT PRIMARY KEY, document_id TEXT NOT NULL, ordinal INTEGER NOT NULL, start_offset INTEGER NOT NULL, end_offset INTEGER NOT NULL, text TEXT NOT NULL);
    CREATE TABLE claim (id TEXT PRIMARY KEY, text TEXT NOT NULL, meeting_id TEXT, speaker_id TEXT, person_id TEXT, extracted_at TEXT NOT NULL, confidence REAL, status TEXT NOT NULL, supersedes_id TEXT, last_edited_at TEXT);
    CREATE TABLE claim_segment (claim_id TEXT NOT NULL, segment_id TEXT NOT NULL, PRIMARY KEY (claim_id, segment_id));
    CREATE TABLE claim_chunk (claim_id TEXT NOT NULL, chunk_id TEXT NOT NULL, document_id TEXT, PRIMARY KEY (claim_id, chunk_id));
    CREATE TABLE task (id TEXT PRIMARY KEY, text TEXT NOT NULL, owner_person_id TEXT, status TEXT NOT NULL, due_at TEXT, source_claim_id TEXT, created_at TEXT NOT NULL);
    CREATE TABLE task_segment (task_id TEXT NOT NULL, segment_id TEXT NOT NULL, PRIMARY KEY (task_id, segment_id));
    """

    private static let rows = """
    INSERT INTO meeting VALUES ('meeting-1', '2026-09-05T10:00:00.000Z', NULL, NULL);
    INSERT INTO segment VALUES ('segment-1', 'meeting-1', 'speaker-1', NULL, 1250, 2500, 'Raw source text', 'Edited exact source text', 'en', NULL, NULL, 0, 'mic', 0);
    INSERT INTO person VALUES ('person-1', 'O''Brien', 'Acme', 'Lead', 'Keeps exact quotes', '2026-09-05T10:01:00.000Z', '2026-09-05T10:02:00.000Z');
    INSERT INTO person_speaker VALUES ('person-1', 'speaker-1');
    INSERT INTO project VALUES ('project-1', 'Project "Atlas"', 'Ship safely', 'No cloud', '2026-09-01T09:00:00.000Z', '2026-09-30T17:00:00.000Z', 'Fixture only', '2026-09-05T10:03:00.000Z', '2026-09-05T10:04:00.000Z');
    INSERT INTO meeting_project VALUES ('meeting-1', 'project-1');
    INSERT INTO document VALUES ('document-1', 'Source', NULL, 'abc', '2026-09-05T10:05:00.000Z', 1, 'project-1', 'person-1');
    INSERT INTO document_chunk VALUES ('chunk-1', 'document-1', 0, 0, 26, 'Exact document source text');
    INSERT INTO claim VALUES ('claim-1', 'Older claim', NULL, NULL, NULL, '2026-09-05T10:06:00.000Z', NULL, 'superseded', NULL, '2026-09-05T10:07:00.000Z');
    INSERT INTO claim VALUES ('claim-2', 'O''Brien said "ship it"', 'meeting-1', 'speaker-1', 'person-1', '2026-09-05T10:08:00.000Z', 0.9, 'confirmed', 'claim-1', '2026-09-05T10:09:00.000Z');
    INSERT INTO claim VALUES ('claim-3', 'Rejected claim', NULL, NULL, NULL, '2026-09-05T10:09:00.000Z', NULL, 'rejected', NULL, '2026-09-05T10:10:00.000Z');
    INSERT INTO claim_segment VALUES ('claim-1', 'segment-1');
    INSERT INTO claim_segment VALUES ('claim-2', 'segment-1');
    INSERT INTO claim_segment VALUES ('claim-3', 'segment-1');
    INSERT INTO claim_chunk VALUES ('claim-2', 'chunk-1', 'document-1');
    INSERT INTO task VALUES ('task-1', 'Publish "Atlas"', 'person-1', 'done', '2026-09-06T12:00:00.000Z', 'claim-2', '2026-09-05T10:10:00.000Z');
    INSERT INTO task VALUES ('task-2', 'Missing source remains visible', NULL, 'open', NULL, NULL, '2026-09-05T10:11:00.000Z');
    INSERT INTO task_segment VALUES ('task-1', 'segment-1');
    INSERT INTO task_segment VALUES ('task-2', 'missing-segment');
    """
}
