import Foundation
import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor
final class ScreenKnowledgeIntegrationTests: XCTestCase {
    func testAssistantContextRequiresFreshAllowedVisibleSource() {
        let now = Date()
        var observation = ScreenObservation(
            observedAt: now.addingTimeInterval(-5), bundleID: "com.apple.TextEdit",
            appName: "TextEdit", windowID: 42, windowTitle: "Synthetic note",
            text: "Visible synthetic conversation", method: .ax, generation: 1
        )
        let allowlist = TargetAllowlistConfig()
        XCTAssertTrue(BrainModel.reviewableScreenContext(observation, allowlist: allowlist, now: now)?.contains("Visible synthetic") == true)
        observation.observedAt = now.addingTimeInterval(-121)
        XCTAssertNil(BrainModel.reviewableScreenContext(observation, allowlist: allowlist, now: now))
        observation.observedAt = now.addingTimeInterval(1)
        XCTAssertNil(BrainModel.reviewableScreenContext(observation, allowlist: allowlist, now: now))
        observation.observedAt = now
        observation.bundleID = "com.example.unlisted"
        XCTAssertNil(BrainModel.reviewableScreenContext(observation, allowlist: allowlist, now: now))
        observation.bundleID = "com.apple.TextEdit"
        observation.text = "Authorization: Bearer synthetic-secret"
        XCTAssertNil(BrainModel.reviewableScreenContext(observation, allowlist: allowlist, now: now))
    }

    func testKnowledgeHitSelectionInterleavesEncryptedMatchesAndDeduplicatesIDs() {
        func hit(_ id: String, source: String, excerpt: String) -> SearchHit {
            SearchHit(
                record: MemoryRecord(
                    id: id, title: "Synthetic \(id)", body: excerpt, kind: .note,
                    sourcePath: source, sourceID: id
                ),
                excerpt: excerpt
            )
        }

        let ordinary = [
            hit("memory-1", source: "memory://one", excerpt: "ordinary result one"),
            hit("memory-2", source: "memory://two", excerpt: "ordinary result two"),
            hit("memory-3", source: "memory://three", excerpt: "ordinary result three")
        ]
        let exactEncrypted = hit(
            "encrypted-exact", source: "tinybrain://screen-observation/textedit",
            excerpt: "exact encrypted lighthouse match"
        )

        let selected = BrainModel.selectKnowledgeHits(
            ordinary: ordinary, encrypted: [exactEncrypted], limit: 3
        )
        XCTAssertEqual(selected.map { $0.record.id }, ["memory-1", "encrypted-exact", "memory-2"])
        XCTAssertEqual(selected[1].record.sourcePath, exactEncrypted.record.sourcePath)
        XCTAssertEqual(selected[1].excerpt, exactEncrypted.excerpt)

        let ordinaryDuplicate = hit("shared-id", source: "memory://shared", excerpt: "ordinary excerpt")
        let encryptedDuplicate = hit("shared-id", source: "tinybrain://screen-observation/shared", excerpt: "encrypted excerpt")
        let encryptedUnique = hit("encrypted-unique", source: "tinybrain://screen-observation/unique", excerpt: "unique encrypted excerpt")
        let deduplicated = BrainModel.selectKnowledgeHits(
            ordinary: [ordinaryDuplicate], encrypted: [encryptedDuplicate, encryptedUnique], limit: 3
        )
        XCTAssertEqual(deduplicated.map { $0.record.id }, ["shared-id", "encrypted-unique"])
        XCTAssertEqual(deduplicated[0].record.sourcePath, ordinaryDuplicate.record.sourcePath)
        XCTAssertEqual(deduplicated[0].excerpt, ordinaryDuplicate.excerpt)
        XCTAssertEqual(deduplicated[1].record.sourcePath, encryptedUnique.record.sourcePath)
        XCTAssertEqual(deduplicated[1].excerpt, encryptedUnique.excerpt)
    }

    func testSafeObservationIsSearchableOnlyFromEncryptedVaultAndCanBeForgotten() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-screen-knowledge-\(UUID().uuidString)")
        let suite = "tinybrain-screen-knowledge-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false)
        XCTAssertTrue(model.openEncryptedVault())
        let observation = ScreenObservation(
            bundleID: "com.apple.TextEdit", appName: "TextEdit", windowID: 42,
            windowTitle: "Synthetic note", text: "Marmot lighthouse context is visible.",
            method: .ocr, generation: 1
        )

        model.screenMemory.onObservation?(observation)

        let hit = try XCTUnwrap(model.encryptedKnowledgeHits("lighthouse").first)
        XCTAssertTrue(hit.record.body.contains(ScreenObservationPromoter.marker))
        XCTAssertTrue(hit.record.sourcePath.hasPrefix("tinybrain://screen-observation/"))
        XCTAssertTrue(try model.store!.records().isEmpty, "Screen data must not enter plaintext BrainStore")
        XCTAssertEqual(model.encryptedKnowledgeStats?.count, 1)

        model.forgetEncryptedKnowledge(id: hit.id)
        XCTAssertTrue(model.encryptedKnowledgeHits("lighthouse").isEmpty)
        model.screenMemory.onObservation?(observation)
        XCTAssertTrue(model.encryptedKnowledgeHits("lighthouse").isEmpty,
                      "A forgotten observation must not be automatically re-promoted")
    }

    func testDeleteByAppAlsoExcludesFutureCapture() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-screen-app-delete-\(UUID().uuidString)")
        let preferences = UserDefaults(suiteName: "tinybrain-screen-app-delete-\(UUID().uuidString)")!
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BrainModel(dataRoot: root, preferences: preferences, startsServices: false)
        XCTAssertTrue(model.openEncryptedVault())
        let observation = ScreenObservation(
            bundleID: "com.apple.TextEdit", appName: "TextEdit", windowID: 42,
            windowTitle: "Synthetic note", text: "Otter lighthouse fact is visible.",
            method: .ax, generation: 1
        )
        model.screenMemory.onObservation?(observation)
        XCTAssertEqual(model.encryptedKnowledgeHits("lighthouse").count, 1)

        model.forgetEncryptedKnowledge(bundleID: "com.apple.TextEdit")

        XCTAssertTrue(model.encryptedKnowledgeHits("lighthouse").isEmpty)
        XCTAssertTrue(model.screenMemory.excludedBundleIDs.contains("com.apple.TextEdit"))
    }
}
