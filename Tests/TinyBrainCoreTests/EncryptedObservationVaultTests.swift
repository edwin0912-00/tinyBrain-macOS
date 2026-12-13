import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import TinyBrainCore

final class EncryptedObservationVaultTests: XCTestCase {
    private var directory: URL!
    private let testKey = SymmetricKey(data: Data(repeating: 0x5a, count: 32))

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EncryptedObservationVaultTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        try super.tearDownWithError()
    }

    func testEncryptedRecordsReopenWithoutPlaintextSentinels() throws {
        let body = "VAULT_BODY_SENTINEL_9347_private-screen-fixture"
        let title = "VAULT_TITLE_SENTINEL_9347"
        let appName = "VAULT_APP_SENTINEL_9347"
        let bundleID = "com.example.VAULT_BUNDLE_SENTINEL_9347"
        let value = observation(id: "VAULT_ID_SENTINEL_9347", title: title, text: body,
                                appName: appName, bundleID: bundleID)
        let vault = try makeVault()

        XCTAssertEqual(try vault.ingest(value), .inserted)
        XCTAssertTrue(FileManager.default.fileExists(atPath: databaseURL.path + "-wal"))
        let storedFiles = try allFilesData()
        let sentinels = [body, title, appName, bundleID, value.id]
        for sentinel in sentinels {
            XCTAssertTrue(contains(sentinel, in: Data("plaintext fixture: \(sentinel)".utf8)))
            XCTAssertFalse(contains(sentinel, in: storedFiles), "Found plaintext sentinel: \(sentinel)")
        }
        XCTAssertEqual(try ftsTableCount(), 0)
        XCTAssertTrue(try vaultFilePermissions().allSatisfy { $0 == 0o600 })

        vault.close()
        let reopened = try makeVault()
        defer { reopened.close() }
        XCTAssertEqual(try reopened.recent(limit: 10), [value])

        let stats = try reopened.stats()
        XCTAssertEqual(stats.count, 1)
        XCTAssertGreaterThan(stats.bytes, 0)
        XCTAssertEqual(stats.lastObservationDate?.timeIntervalSince1970 ?? 0,
                       value.observedAt.timeIntervalSince1970, accuracy: 0.001)
    }

    func testMissingKeyFailsClosedWithoutChangingExistingDatabase() throws {
        let vault = try makeVault()
        XCTAssertEqual(try vault.ingest(observation(id: "preserved")), .inserted)
        vault.close()
        let before = try Data(contentsOf: databaseURL)

        XCTAssertThrowsError(try EncryptedObservationVault(url: databaseURL, keyProvider: {
            throw TestKeyError.unavailable
        }))

        XCTAssertEqual(try Data(contentsOf: databaseURL), before)
    }

    func testWrongKeyFailsAuthenticationBeforeIngestion() throws {
        let vault = try makeVault()
        XCTAssertEqual(try vault.ingest(observation(id: "authenticated")), .inserted)
        vault.close()
        let before = try Data(contentsOf: databaseURL)
        let wrongKey = SymmetricKey(data: Data(repeating: 0x33, count: 32))

        XCTAssertThrowsError(try EncryptedObservationVault(url: databaseURL, keyProvider: { wrongKey }))
        XCTAssertEqual(try Data(contentsOf: databaseURL), before)
    }

    func testDeduplicatesIdenticalContentWithinTheSameWindow() throws {
        let vault = try makeVault()
        defer { vault.close() }
        let first = observation(id: "first", title: "Same window", text: "Same fixture", windowID: 7)
        let repeated = observation(id: "second", title: "Same window", text: "Same fixture", windowID: 7,
                                   at: first.observedAt.addingTimeInterval(1), generation: 2)

        XCTAssertEqual(try vault.ingest(first), .inserted)
        XCTAssertEqual(try vault.ingest(repeated), .deduplicated(existingID: first.id))
        XCTAssertEqual(try vault.ingest(observation(id: "other-title", title: "Different title",
                                                    text: "Same fixture", windowID: 7)), .inserted)
        XCTAssertEqual(try vault.ingest(observation(id: "other-window", title: "Same window",
                                                    text: "Same fixture", windowID: 8)), .inserted)
        XCTAssertEqual(try vault.stats().count, 3)
    }

    func testAgeAndByteLimitsPruneOldObservations() throws {
        let ageVault = try makeVault(ttl: 0.2)
        XCTAssertEqual(try ageVault.ingest(observation(id: "expires")), .inserted)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(try ageVault.stats().count, 0)
        ageVault.close()

        let byteLimit = 1_100
        let byteVault = try makeVault(limitBytes: byteLimit)
        defer { byteVault.close() }
        let first = observation(id: "oldest", text: String(repeating: "a", count: 500))
        let second = observation(id: "newest", text: String(repeating: "b", count: 500),
                                 at: first.observedAt.addingTimeInterval(1))
        XCTAssertEqual(try byteVault.ingest(first), .inserted)
        XCTAssertLessThanOrEqual(try byteVault.stats().bytes, byteLimit)
        XCTAssertEqual(try byteVault.ingest(second), .inserted)
        XCTAssertLessThanOrEqual(try byteVault.stats().bytes, byteLimit)
        XCTAssertEqual(try byteVault.recent(limit: 10).map(\.id), [second.id])
    }

    func testForgetAndForgetAllRemoveRecords() throws {
        let vault = try makeVault()
        defer { vault.close() }
        let first = observation(id: "forget-one", text: "Forget fixture one")
        let second = observation(id: "forget-two", text: "Forget fixture two", windowID: 43)
        XCTAssertEqual(try vault.ingest(first), .inserted)
        XCTAssertEqual(try vault.ingest(second), .inserted)

        XCTAssertTrue(try vault.forget(id: first.id))
        XCTAssertFalse(try vault.forget(id: first.id))
        XCTAssertEqual(try vault.recent(limit: 10).map(\.id), [second.id])

        try vault.forgetAll()
        XCTAssertEqual(try vault.stats().count, 0)
        XCTAssertTrue(try vault.recent(limit: 10).isEmpty)
    }

    func testSeparateLongLivedVaultSearchesLocallyWithoutChangingRawDefault() throws {
        let older = observation(
            id: "older-knowledge", text: "Synthetic lighthouse project decision is not approved",
            at: Date().addingTimeInterval(-2 * 24 * 60 * 60)
        )
        let raw = try makeVault()
        XCTAssertThrowsError(try raw.ingest(older))
        raw.close()

        let key = testKey
        let knowledgeURL = directory.appendingPathComponent("knowledge.sqlite")
        let knowledge = try EncryptedObservationVault(
            url: knowledgeURL, keyProvider: { key }, ttl: 365 * 24 * 60 * 60
        )
        defer { knowledge.close() }
        XCTAssertEqual(try knowledge.ingest(older), .inserted)
        XCTAssertEqual(try knowledge.search("lighthouse").map(\.id), [older.id])
        XCTAssertTrue(try knowledge.search("unrelated").isEmpty)
        XCTAssertEqual(try knowledge.all().map(\.id), [older.id])
        XCTAssertTrue(try knowledge.forget(id: older.id))
        XCTAssertTrue(try knowledge.search("lighthouse").isEmpty)
    }

    private var databaseURL: URL { directory.appendingPathComponent("observations.sqlite") }

    private func makeVault(limitBytes: Int = 100 * 1_024 * 1_024,
                           ttl: TimeInterval = 24 * 60 * 60) throws -> EncryptedObservationVault {
        let key = testKey
        return try EncryptedObservationVault(url: databaseURL, keyProvider: { key },
                                             limitBytes: limitBytes, ttl: ttl)
    }

    private func observation(id: String, title: String = "Synthetic window", text: String = "Synthetic screen text",
                             appName: String = "Synthetic App", bundleID: String = "com.example.synthetic",
                             windowID: UInt32 = 42, at: Date = Date(), generation: UInt64 = 1) -> ScreenObservation {
        ScreenObservation(id: id, observedAt: at, bundleID: bundleID, appName: appName,
                          windowID: windowID, windowTitle: title, text: text, method: .ax,
                          generation: generation)
    }

    private func allFilesData() throws -> Data {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .reduce(into: Data()) { result, url in
                result.append(try Data(contentsOf: url))
            }
    }

    private func contains(_ value: String, in data: Data) -> Bool {
        data.range(of: Data(value.utf8)) != nil
    }

    private func ftsTableCount() throws -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db else { throw TestKeyError.database }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT count(*) FROM sqlite_master WHERE name LIKE '%fts%'", -1,
                                 &statement, nil) == SQLITE_OK,
              let statement else { throw TestKeyError.database }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw TestKeyError.database }
        return Int(sqlite3_column_int(statement, 0))
    }

    private func vaultFilePermissions() throws -> [Int] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .map { url in
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
            }
    }
}

private enum TestKeyError: Error {
    case unavailable
    case database
}
